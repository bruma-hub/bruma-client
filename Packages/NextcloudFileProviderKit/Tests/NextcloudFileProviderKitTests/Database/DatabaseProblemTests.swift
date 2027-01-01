//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import os
import Testing
import UniformTypeIdentifiers

/// A database which cannot be used is never replaced, moved or deleted before the user answers.
@Suite("Database problems")
struct DatabaseProblemTests {
    let directory = TestFolder.make()
    let domain = NSFileProviderDomainIdentifier("problem-\(UUID().uuidString)")

    var url: URL {
        directory.appendingPathComponent(domain.rawValue).appendingPathExtension(DatabaseSchema.fileExtension)
    }

    var defaults: FileProviderDomainDefaults {
        FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults)
    }

    func open() throws -> FilesDatabaseManager {
        try FilesDatabaseManager(account: DatabaseTestSuites.account, databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults)
    }

    func resolve(_ choice: DatabaseFaultChoice) throws -> DatabaseRepair.Losses {
        try FilesDatabaseManager.resolve(choice, databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults)
    }

    func fault(sourceLocation: SourceLocation = #_sourceLocation) throws -> DatabaseFault {
        do {
            _ = try open()
        } catch let FilesDatabaseManager.OpenError.unusable(fault) {
            return fault
        }
        Issue.record("The database opened.", sourceLocation: sourceLocation)
        throw CocoaError(.featureUnsupported)
    }

    var keptFiles: [URL] {
        get throws {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.contains(DatabaseRepair.keptInfix) && !$0.lastPathComponent.hasSuffix("-wal") }
        }
    }

    /// Rows of two tables the server cannot give back, long enough to need several pages.
    func fill(_ count: Int = 400, _ change: (Database) throws -> Void = { _ in }) throws {
        let manager = try open()
        try manager.database.writer.write { db in
            for number in 0 ..< count {
                try ExcludedFromSyncItemRecord(ocId: "\(number)-" + String(repeating: "x", count: 200)).insert(db)
            }
            try ItemMetadataRecord(DatabaseTestSuites.makeFile(ocId: "pinned", fileName: "Pinned.txt")).upsertRow(db)
            try db.execute(sql: "UPDATE itemMetadata SET keepDownloaded = 1")
            try change(db)
        }
        try manager.database.writer.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
        try manager.database.writer.close()
    }

    /// Overwrite one page of the file: a table's first leaf, or the root of an index.
    func damage(firstLeafOf table: String? = nil, rootOf index: String? = nil) throws {
        let (pageSize, root) = try page(of: #require(table ?? index))
        var bytes = try Data(contentsOf: url)
        let damaged = table == nil ? root : firstChild(of: root, in: bytes, pageSize: pageSize)
        bytes.replaceSubrange((damaged - 1) * pageSize ..< damaged * pageSize, with: Data(repeating: 0xFF, count: pageSize))
        try bytes.write(to: url)
    }

    /// Make the first leaf of a table say that it has fewer rows, which SQLite reads without an error.
    func shortenFirstLeaf(of table: String) throws {
        let (pageSize, root) = try page(of: table)
        var bytes = try Data(contentsOf: url)
        let start = (firstChild(of: root, in: bytes, pageSize: pageSize) - 1) * pageSize + 3
        let count = Int(bytes[start]) << 8 + Int(bytes[start + 1]) - 3
        bytes[start] = UInt8(count >> 8)
        bytes[start + 1] = UInt8(count & 0xFF)
        try bytes.write(to: url)
    }

    private func page(of name: String) throws -> (size: Int, root: Int) {
        let queue = try DatabaseQueue(path: url.path)
        defer { try? queue.close() }
        return try queue.read { db in
            try (Int.fetchOne(db, sql: "PRAGMA page_size")!, Int.fetchOne(db, sql: "SELECT rootpage FROM sqlite_schema WHERE name = ?", arguments: [name])!)
        }
    }

    private func firstChild(of root: Int, in bytes: Data, pageSize: Int) -> Int {
        let start = (root - 1) * pageSize
        #expect(bytes[start] == 0x05, "An interior page of a table")
        let cell = start + Int(bytes[start + 12]) << 8 + Int(bytes[start + 13])
        return bytes[cell ..< cell + 4].reduce(0) { $0 << 8 + Int($1) }
    }

    func exclusions(_ manager: FilesDatabaseManager) throws -> Int {
        try manager.database.writer.read { try ExcludedFromSyncItemRecord.fetchCount($0) }
    }

    // MARK: - Told apart

    @Test func aNewAccountIsNoMissingDatabase() throws {
        _ = try open()
        #expect(defaults.databasePath == url.path)
    }

    @Test(arguments: [false, true])
    func aMissingOrEmptiedFileIsNotReplacedWithoutAnswer(isEmptied: Bool) throws {
        try fill(1)
        try FileManager.default.removeItem(at: url)
        if isEmptied { try Data().write(to: url) }

        #expect(try fault().kind == .missing)
        #expect(try fault().kind == .missing, "Not Now and a restart keep the question.")
        #expect((try? Data(contentsOf: url).count) ?? 0 == 0, "Nothing was created.")

        _ = try resolve(.rebuild)
        let manager = try open()
        #expect(manager.remoteChanges == .replaced, "Everything is imported again.")
    }

    @Test func aNewerVersionIsKeptUntouchedUntilRebuild() throws {
        try fill(1) { try $0.execute(sql: "PRAGMA user_version = \(StoreVersion.current + 1)") }
        let before = try Data(contentsOf: url)

        #expect(try fault().kind == .newerVersion)
        #expect(try Data(contentsOf: url) == before)

        _ = try resolve(.rebuild)
        #expect(try open().itemMetadata(ocId: "pinned") == nil)
        #expect(try Data(contentsOf: #require(try keptFiles.first)) == before)
    }

    @Test func aRebuildRecordsThatCancellationsMayBeLost() throws {
        try fill(1)
        #expect(!defaults.mayHaveLostCancelledDeletions)
        try FileManager.default.removeItem(at: url)

        _ = try resolve(.rebuild)

        #expect(defaults.mayHaveLostCancelledDeletions)
    }

    // MARK: - Damage

    @Test(arguments: ["sqlite_autoindex_excludedFromSyncItem_1", "itemMetadata_on_fileId"])
    func damageOnlyInAnIndexIsRepairedWithoutQuestionAndWithoutALostRow(index: String) throws {
        try fill()
        try damage(rootOf: index)

        let manager = try open()

        #expect(try exclusions(manager) == 400)
        #expect(manager.itemMetadata(ocId: "pinned")?.keepDownloaded == true)
        #expect(try keptFiles.count == 1)
        #expect(try manager.database.writer.read { try String.fetchAll($0, sql: "PRAGMA integrity_check") } == ["ok"])
    }

    @Test func anIndexWhichLacksRowsIsRepairedWithoutQuestion() throws {
        try fill(3)
        // The page as it was before a row came, which defensive mode cannot forbid.
        let (pageSize, root) = try page(of: "itemMetadata_on_fileId")
        let index = (root - 1) * pageSize ..< root * pageSize
        let earlier = try Data(contentsOf: url)[index]
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { try ItemMetadataRecord(DatabaseTestSuites.makeFile(ocId: "unindexed", fileName: "New.txt")).upsertRow($0) }
        try queue.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
        try queue.close()
        var bytes = try Data(contentsOf: url)
        bytes.replaceSubrange(index, with: earlier)
        try bytes.write(to: url)

        let manager = try open()

        #expect(manager.itemMetadata(ocId: "unindexed") != nil)
        #expect(try keptFiles.count == 1)
    }

    /// As after a process which ended: closing a connection which can write would move the journal into the file.
    @Test func aDamagedDatabaseAndItsJournalStayByteForByteWhileTheQuestionIsOpen() throws {
        try fill()
        let journalURL = URL(fileURLWithPath: url.path + "-wal")
        let (pageSize, root) = try page(of: ExcludedFromSyncItemRecord.databaseTableName)
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { try ExcludedFromSyncItemRecord(ocId: "zzz").insert($0) }
        var bytes = try Data(contentsOf: url)
        let journal = try Data(contentsOf: journalURL)
        try queue.close()
        let leaf = firstChild(of: root, in: bytes, pageSize: pageSize)
        bytes.replaceSubrange((leaf - 1) * pageSize ..< leaf * pageSize, with: Data(repeating: 0xFF, count: pageSize))
        try bytes.write(to: url)
        try journal.write(to: journalURL)
        try? FileManager.default.removeItem(atPath: url.path + "-shm")

        #expect(!journal.isEmpty)
        #expect(try fault().kind == .damaged)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try Data(contentsOf: journalURL) == journal)
    }

    @Test func aDamagedTableIsNotRepairedBeforeTheAnswer() throws {
        try fill()
        try damage(firstLeafOf: ExcludedFromSyncItemRecord.databaseTableName)
        let damaged = try Data(contentsOf: url)

        let first = try fault()
        let again = try fault()

        #expect(first.kind == .damaged)
        let lost = try #require(first.losses).exclusionMarks
        #expect(lost > 0 && lost < 400)
        #expect(again.losses?.exclusionMarks == lost)
        #expect(first.losses?.items == 0)
        #expect(try Data(contentsOf: url) == damaged)
        #expect(try keptFiles.isEmpty)

        #expect(try resolve(.repair).exclusions == lost)
        #expect(defaults.unseenDatabaseLosses?.exclusions == lost, "Kept until the app has shown it.")

        let manager = try open()
        #expect(try exclusions(manager) == 400 - lost, "Every readable row is kept.")
        #expect(manager.itemMetadata(ocId: "pinned")?.keepDownloaded == true)
        #expect(manager.remoteChanges == .replaced, "Everything is imported again.")
        #expect(try Data(contentsOf: #require(try keptFiles.first)) == damaged)
    }

    @Test func aFileThatIsNoDatabaseLosesAnUnknownNumberOfRows() throws {
        try fill(1)
        try Data(repeating: 0x5A, count: 8192).write(to: url)

        let fault = try fault()

        #expect(fault.kind == .damaged)
        #expect(fault.losses?.items == -1)
        _ = try resolve(.repair)
        #expect(try open().itemMetadata(ocId: "pinned") == nil)
    }

    /// A damaged page can read without an error and lack rows, and then only another record of the rows tells.
    @Test func anIndexWhichCannotBeCountedIsNoProofThatNoRowIsLost() throws {
        try fill()
        try shortenFirstLeaf(of: ExcludedFromSyncItemRecord.databaseTableName)
        try damage(rootOf: "sqlite_autoindex_excludedFromSyncItem_1")
        let damaged = try Data(contentsOf: url)

        let fault = try fault()

        #expect(fault.kind == .damaged)
        #expect(fault.losses?.exclusionMarks == -1)
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test func aRepairWhichWouldLoseMoreThanAnnouncedReplacesNothing() throws {
        try fill()
        try damage(firstLeafOf: ExcludedFromSyncItemRecord.databaseTableName)
        let damaged = try Data(contentsOf: url)

        #expect(throws: FilesDatabaseManager.OpenError.self) {
            try FilesDatabaseManager.resolve(.repair, announced: .init(), databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults)
        }

        #expect(try Data(contentsOf: url) == damaged)
        #expect(defaults.unseenDatabaseLosses == nil)
    }

    @Test(arguments: [false, true])
    func anInstallationWhichDidNotEndIsFinishedAtTheNextStart(wasWritten: Bool) throws {
        try fill(1)
        let repaired = url.path + ".repaired"
        if wasWritten {
            try FileManager.default.copyItem(atPath: url.path, toPath: repaired)
            let queue = try DatabaseQueue(path: repaired)
            try queue.write { try $0.execute(sql: "DELETE FROM excludedFromSyncItem") }
            try queue.close()
        }
        try Data().write(to: URL(fileURLWithPath: url.path + ".replacing"))

        #expect(try exclusions(open()) == (wasWritten ? 0 : 1))
        #expect(!FileManager.default.fileExists(atPath: url.path + ".replacing"))
    }

    @Test func anUnfinishedInstallationIsNotInstalledOverByALaterHalfWrittenFile() throws {
        try fill(1)
        try Data().write(to: URL(fileURLWithPath: url.path + ".replacing"))

        _ = try DatabaseRepair.salvage(url)

        #expect(!FileManager.default.fileExists(atPath: url.path + ".replacing"))
    }

    @Test(arguments: [false, true])
    func aFileWhichCannotBeReachedIsNotTakenForMissingOrDamaged(isDirectory: Bool) async throws {
        try fill(1)
        let path = isDirectory ? directory.path : url.path
        let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int ?? 0o755
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path) }
        let provider = provider()
        defer { provider.invalidate() }

        #expect(throws: FilesDatabaseManager.OpenError.self) { try provider.openDatabase(for: DatabaseTestSuites.account) }
        let fault = await fault(of: provider)
        #expect(fault?.kind == .cannotOpen)
        #expect(fault?.reason?.isEmpty == false)

        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
        #expect(await answer(.cannotOpen, .tryAgain, to: provider) != nil)
        #expect(try exclusions(provider.openDatabase(for: DatabaseTestSuites.account)) == 1)
    }

    @Test func aRepairThatFailsLeavesTheOriginal() throws {
        try fill()
        try damage(firstLeafOf: ExcludedFromSyncItemRecord.databaseTableName)
        let damaged = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }

        #expect(throws: (any Error).self) { try resolve(.repair) }

        #expect(try Data(contentsOf: url) == damaged)
    }

    // MARK: - While it runs

    @Test func damageFoundWhileRunningStopsWritesAndIsRememberedForTheNextStart() throws {
        let manager = try open()
        manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "kept", fileName: "Kept.txt"))
        let reports = OSAllocatedUnfairLock(initialState: 0)
        manager.database.health.whenDamaged { reports.withLock { $0 += 1 } }

        #expect(throws: DatabaseError.self) {
            try manager.database.reading { _ in throw DatabaseError(resultCode: .SQLITE_CORRUPT) }
        }

        #expect(reports.withLock { $0 } == 1)
        #expect(defaults.damagedDatabasePath == url.path)
        manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "late", fileName: "Late.txt"))
        #expect(manager.itemMetadata(ocId: "late") == nil)

        let reopened = try open()
        #expect(reopened.itemMetadata(ocId: "kept") != nil)
        #expect(try keptFiles.count == 1, "It was checked by copying every row.")
        #expect(defaults.damagedDatabasePath == nil)
    }

    @Test func aBusyOrFullDiskIsNoDamage() throws {
        let manager = try open()
        for code in [ResultCode.SQLITE_BUSY, .SQLITE_FULL, .SQLITE_IOERR] {
            #expect(throws: DatabaseError.self) {
                try manager.database.reading { _ in throw DatabaseError(resultCode: code) }
            }
        }
        #expect(!manager.database.health.isDamaged)
    }

    // MARK: - The extension

    func provider() -> FileProviderExtension {
        FileProviderExtension(domain: NSFileProviderDomain(identifier: domain, displayName: "Test"), ncKit: .shared, databaseDirectory: directory)
    }

    @Test func theExtensionTellsTheProblemAndRebuildsOnlyOnItsAnswer() async throws {
        try fill(1)
        try FileManager.default.removeItem(at: url)
        var marker = FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock())
        marker.latestSeenDatabaseVersion = StoreVersion.current
        marker.databasePath = url.path
        let provider = provider()
        defer { provider.invalidate() }

        #expect(throws: FilesDatabaseManager.OpenError.self) { try provider.openDatabase(for: DatabaseTestSuites.account) }
        #expect(await fault(of: provider)?.kind == .missing)

        #expect(await answer(.damaged, .repair, to: provider) == nil, "The problem is another one.")
        #expect(!FileManager.default.fileExists(atPath: url.path))

        #expect(await answer(.missing, .rebuild, to: provider) != nil)
        #expect(await fault(of: provider) == nil)
        _ = try provider.openDatabase(for: DatabaseTestSuites.account)
        marker.latestSeenDatabaseVersion = nil
        marker.databasePath = nil
    }

    @Test func lossesAreToldUntilTheyAreAcknowledged() async throws {
        let marker = FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock())
        marker.unseenDatabaseLosses = .init(items: 2, exclusions: -1)
        defer { marker.unseenDatabaseLosses = nil }
        let provider = provider()
        defer { provider.invalidate() }

        let told = await withCheckedContinuation { continuation in
            provider.getDatabaseLosses { continuation.resume(returning: $0) }
        }
        #expect(told?.items == 2)
        #expect(told?.exclusionMarks == -1)

        provider.acknowledgeDatabaseLosses(DatabaseLosses(items: 1, exclusionMarks: 0, unfinishedUploads: 0, failures: 0), completionHandler: nil)
        #expect(marker.unseenDatabaseLosses != nil, "Others were shown.")
        try provider.acknowledgeDatabaseLosses(#require(told), completionHandler: nil)
        #expect(marker.unseenDatabaseLosses == nil)
    }

    // MARK: - While there is a question

    /// The answer of the guard, which is given before anything could be sent.
    private func isRefused(_ error: (any Error)?) -> Bool {
        (error as? NSFileProviderError)?.code == .serverUnreachable && ErrorPolicy.isWithoutDatabase(error)
    }

    private func expectChangesRefused(by provider: FileProviderExtension, sourceLocation: SourceLocation = #_sourceLocation) async {
        let item = StubItem()
        let creation: (any Error)? = await withCheckedContinuation { continuation in
            _ = provider.createItem(basedOn: item, fields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in continuation.resume(returning: error) }
        }
        let change: (any Error)? = await withCheckedContinuation { continuation in
            _ = provider.modifyItem(item, baseVersion: NSFileProviderItemVersion(), changedFields: [.filename], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in continuation.resume(returning: error) }
        }
        let deletion: (any Error)? = await withCheckedContinuation { continuation in
            _ = provider.deleteItem(identifier: item.itemIdentifier, baseVersion: NSFileProviderItemVersion(), request: NSFileProviderRequest()) { continuation.resume(returning: $0) }
        }
        for error in [creation, change, deletion] {
            #expect(isRefused(error), sourceLocation: sourceLocation)
        }
    }

    @Test func noRequestChangesTheServerWhileTheQuestionIsOpen() async throws {
        try fill(1)
        try Data().write(to: url)
        // In the extension's own defaults, where `fill()` recorded nothing.
        var marker = FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock())
        marker.latestSeenDatabaseVersion = StoreVersion.current
        marker.databasePath = url.path
        let provider = provider()
        defer { provider.invalidate() }
        #expect(throws: FilesDatabaseManager.OpenError.self) { try provider.openDatabase(for: DatabaseTestSuites.account) }

        await expectChangesRefused(by: provider)
    }

    @Test func aDamagedDatabaseRefusesRequestsAtOnceAndLeavesNoFailure() async throws {
        let manager = try open()
        let provider = provider()
        defer { provider.invalidate() }
        provider.ncAccount = DatabaseTestSuites.account
        provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())
        provider.dbManager = manager

        manager.database.health.note(DatabaseError(resultCode: .SQLITE_CORRUPT))

        #expect(provider.usableDatabase == nil)
        await expectChangesRefused(by: provider)
        #expect(manager.database.health.isDamaged)
        provider.failureLog.record(ErrorPolicy.withoutDatabase, of: SyncOperation(kind: .modify, item: .init("a")))
        #expect(try manager.openFailures().totalCount == 0)
    }

    @Test func anAccountWhichIsNotSetUpStillAsksToSignIn() {
        let provider = provider()
        defer { provider.invalidate() }
        #expect(provider.unavailableError.code == .notAuthenticated)
    }

    private final class StubItem: NSObject, NSFileProviderItem {
        var itemIdentifier: NSFileProviderItemIdentifier { .init("stub") }
        var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
        var filename: String { "stub.txt" }
        var contentType: UTType { .plainText }
    }

    private func fault(of provider: FileProviderExtension) async -> DatabaseFault? {
        await withCheckedContinuation { continuation in
            provider.getDatabaseFault { continuation.resume(returning: $0) }
        }
    }

    private func answer(_ kind: DatabaseFaultKind, _ choice: DatabaseFaultChoice, to provider: FileProviderExtension) async -> DatabaseLosses? {
        await withCheckedContinuation { continuation in
            provider.answerDatabaseFault(kind, choice: choice) { losses, _ in continuation.resume(returning: losses) }
        }
    }
}
