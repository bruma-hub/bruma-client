//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import os
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderXPC
import NextcloudFileProviderKitMocks
import Testing

///
/// Coverage for the downgrade guard: what happens when a build meets a database written by another build.
///
/// Serialized because the tests share one defaults suite which they clear.
///
@Suite("Store version guard", .serialized)
struct StoreVersionGuardTests {
    static let suiteName = "com.nextcloud.NextcloudFileProviderKitTests.StoreVersionGuardTests"

    let defaults: UserDefaults
    let directory: URL
    let domain = NSFileProviderDomainIdentifier("guarded-\(UUID().uuidString)")

    init() throws {
        defaults = try #require(UserDefaults(suiteName: Self.suiteName))
        defaults.removePersistentDomain(forName: Self.suiteName)
        directory = TestFolder.make()
    }

    var databaseURL: URL {
        directory.appendingPathComponent(domain.rawValue).appendingPathExtension(DatabaseSchema.fileExtension)
    }

    var domainDefaults: FileProviderDomainDefaults {
        FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock(), defaults: defaults)
    }

    /// The answer "Rebuild".
    func rebuild() {
        _ = try! FilesDatabaseManager.resolve(.rebuild, databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock(), defaults: defaults)
    }

    var isRefused: Bool {
        do {
            _ = try FilesDatabaseManager(account: DatabaseTestSuites.account, databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock(), defaults: defaults)
            return false
        } catch let FilesDatabaseManager.OpenError.unusable(fault) {
            return fault.kind == .newerVersion
        } catch {
            return false
        }
    }

    func openManager() -> FilesDatabaseManager {
        try! FilesDatabaseManager(account: DatabaseTestSuites.account, databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock(), defaults: defaults)
    }

    @Test(arguments: [
        (nil, 1, StoreVersionGuard.Decision.fresh),
        (0, 1, .fresh),
        (1, 1, .current),
        (1, 2, .upgrade(from: 1)),
        (2, 1, .downgrade(from: 2)),
        (Int.max, 1, .downgrade(from: Int.max))
    ])
    func decisionTable(seen: Int?, current: Int, expected: StoreVersionGuard.Decision) {
        #expect(StoreVersionGuard.decide(seen: seen, current: current) == expected)
    }

    @Test func openingRecordsTheCurrentVersionInDefaultsAndFile() {
        #expect(domainDefaults.latestSeenDatabaseVersion == nil)
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == nil)

        _ = openManager()

        #expect(domainDefaults.latestSeenDatabaseVersion == StoreVersion.current)
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current)
    }

    @Test func aNewerVersionInTheDefaultsResetsTheStoreOnlyAfterTheAnswerAndLowersTheMarker() {
        let earlier = openManager()
        earlier.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "from-the-future", fileName: "future.txt"))
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = StoreVersion.current + 1
        #expect(isRefused)
        rebuild()

        let manager = openManager()

        #expect(manager.itemMetadata(ocId: "from-the-future") == nil)
        #expect(manager.storeIdentity != earlier.storeIdentity)
        #expect(domainDefaults.latestSeenDatabaseVersion == StoreVersion.current)
        manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "fresh", fileName: "fresh.txt"))
        #expect(manager.itemMetadata(ocId: "fresh") != nil)
    }

    @Test func aNewerVersionInTheFileAloneResetsTheStoreOnlyAfterTheAnswer() throws {
        let earlier = openManager()
        earlier.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "from-the-future", fileName: "future.txt"))
        try earlier.database.writer.write { db in
            try db.execute(sql: "PRAGMA user_version = \(StoreVersion.current + 1)")
        }
        // The defaults were lost, as after a container reset; the file still tells.
        defaults.removePersistentDomain(forName: Self.suiteName)
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current + 1)
        #expect(isRefused)
        rebuild()

        let manager = openManager()

        #expect(manager.itemMetadata(ocId: "from-the-future") == nil)
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current)
    }

    @Test func unknownMigrationsInTheFileCountAsNewer() throws {
        let earlier = openManager()
        try earlier.database.writer.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99_from_the_future')")
        }

        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == Int.max)
    }

    @Test func theCurrentVersionKeepsTheRows() {
        let earlier = openManager()
        earlier.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "kept", fileName: "kept.txt"))

        #expect(openManager().itemMetadata(ocId: "kept") != nil)
        #expect(domainDefaults.latestSeenDatabaseVersion == StoreVersion.current)
    }

    /// The released version.
    @Test func versionOneKeepsItsRowsAndKnowsNoFailuresYet() throws {
        let pool = try DatabasePool(path: databaseURL.path)
        try DatabaseSchema.migrator.migrate(pool, upTo: "v1_initial")
        try pool.write { db in
            try db.execute(sql: "INSERT INTO excludedFromSyncItem (ocId) VALUES ('kept')")
            try db.execute(sql: "INSERT INTO storeIdentity (id, identity) VALUES (1, 'released')")
            try db.execute(sql: "PRAGMA user_version = 1")
        }
        try pool.close()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = 1

        let manager = openManager()
        #expect(try manager.excludedFromSyncMarkerExists(ocId: "kept"))
        #expect(manager.storeIdentity == "released")
        #expect(try manager.openFailures().totalCount == 0)
        #expect(try !manager.openFailures().hasReadRemoteChanges)
        manager.recordScan(isFinished: true, failure: nil)
        #expect(try manager.openFailures().hasReadRemoteChanges)
    }

    /// Version 3 kept the state of folders whose contents have the permissions of the trash.
    @Test func versionThreeReadsEveryFolderAgain() throws {
        let pool = try DatabasePool(path: databaseURL.path)
        try DatabaseSchema.migrator.migrate(pool, upTo: "v3_backingStore")
        try pool.write { db in
            try ItemMetadataRecord(DatabaseTestSuites.makeFile(ocId: "folder", fileName: "Folder")).upsertRow(db)
            try db.execute(sql: "UPDATE itemMetadata SET scannedRemoteState = 'etag|RGDNVCK'")
            try db.execute(sql: "PRAGMA user_version = 3")
        }
        try pool.close()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = 3

        let manager = openManager()
        #expect(manager.itemMetadata(ocId: "folder") != nil)
        #expect(manager.scannedRemoteStateForTesting(ocId: "folder") == nil)
    }

    /// The columns before version 9.
    private static let failures = "SELECT itemIdentifier, operation, name, path, kind, date FROM openFailure"

    /// The items in the columns a store has now, because a migration can add one.
    private static func selectItems(of reader: some DatabaseReader) throws -> String {
        try "SELECT " + reader.read { try $0.makeStatement(sql: "SELECT * FROM itemMetadata").columnNames.map { "\"\($0)\"" }.joined(separator: ", ") } + " FROM itemMetadata"
    }

    /// What version 10 adds to a store which pins nothing.
    private func expectNothingAddedForPins(_ reader: some DatabaseReader) throws {
        let counts = try reader.read { db in
            try ["unlistedKeptFolder", "itemMetadata WHERE contentsOutdated"].map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") }
        }
        #expect(counts == [0, 0])
    }

    /// Version 5 had no migration of its own.
    @Test func versionFiveLosesNothing() throws {
        let later = [PendingDecisionRecord.databaseTableName, VersionQuestionRecord.databaseTableName, UnsentEditRecord.databaseTableName, FilesDatabaseManager.unlistedKeptFolderTable]
        let tables = DatabaseSchema.tableNames.filter { !later.contains($0) }
        let pool = try DatabasePool(path: databaseURL.path)
        try DatabaseSchema.migrator.migrate(pool, upTo: "v4_readFoldersAgain")
        try pool.write { db in
            try ItemMetadataRecord(DatabaseTestSuites.makeFile(ocId: "file", fileName: "File.txt")).upsertRow(db)
            try db.execute(sql: "UPDATE itemMetadata SET scannedRemoteState = 'etag|RGDNVCK', reportedRevision = 1")
            try db.execute(sql: "INSERT INTO excludedFromSyncItem (ocId) VALUES ('excluded')")
            try db.execute(sql: "INSERT INTO remoteFileChunk (remoteChunkStoreFolderName, fileName, size) VALUES ('folder', '1', 10)")
            try db.execute(sql: "INSERT INTO pendingChunkUploadCleanup (uploadIdentifier) VALUES ('upload')")
            try db.execute(sql: "INSERT INTO openFailure (itemIdentifier, operation, name, path, kind, date) VALUES ('file', 2, 'File.txt', 'File.txt', 6, 1)")
            try db.execute(sql: "INSERT INTO storeIdentity (id, identity, remoteChanges, backingStore) VALUES (1, 'five', \(StoreIdentityRecord.RemoteChanges.read.rawValue), x'01')")
            try PendingCreateUploadRecord(account: "account", itemIdentifier: "new", remotePath: "/new", checksum: "SHA256:0").insert(db)
            try db.execute(sql: "PRAGMA user_version = 5")
        }
        var queries = Dictionary(uniqueKeysWithValues: tables.map { ($0, "SELECT * FROM \($0)") })
        queries[OpenFailureRecord.databaseTableName] = Self.failures
        queries[ItemMetadataRecord.databaseTableName] = try Self.selectItems(of: pool)
        func contents(_ reader: some DatabaseReader) throws -> [String: [Row]] {
            try reader.read { db in try queries.mapValues { try Row.fetchAll(db, sql: $0) } }
        }
        let before = try contents(pool)
        try pool.close()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = 5

        let manager = openManager()

        #expect(try contents(manager.database.writer) == before)
        try expectNothingAddedForPins(manager.database.writer)
        #expect(manager.storeIdentity == "five")
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current)
        #expect(try manager.questions().isEmpty)
        #expect(try manager.openFailures().hasReadRemoteChanges)
    }

    @Test func versionSixKeepsItsQuestions() throws {
        let pool = try DatabasePool(path: databaseURL.path)
        try DatabaseSchema.migrator.migrate(pool, upTo: "v6_pendingDecisions")
        try pool.write { db in
            try ItemMetadataRecord(DatabaseTestSuites.makeFile(ocId: "file", fileName: "File.txt")).upsertRow(db)
            try db.execute(sql: "INSERT INTO openFailure (itemIdentifier, operation, name, path, kind, date) VALUES ('file', 2, 'File.txt', 'File.txt', 6, 1)")
            try db.execute(sql: """
            INSERT INTO pendingDecision (itemIdentifier, situation, operation, name, path, baseVersion, contentsDigest, reason, state, choice, revision, date)
            VALUES ('file', 1, 2, 'File.txt', 'File.txt', x'01', 'digest', 'Refused', 2, 1, 7, 1)
            """)
            try db.execute(sql: "PRAGMA user_version = 6")
        }
        let items = try Self.selectItems(of: pool)
        func rows(_ reader: some DatabaseReader) throws -> ([Row], [Row], [PendingDecisionRecord]) {
            try reader.read { try (Row.fetchAll($0, sql: items), Row.fetchAll($0, sql: Self.failures), PendingDecisionRecord.fetchAll($0)) }
        }
        let before = try rows(pool)
        try #require(before.2.count == 1)
        try pool.close()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = 6

        let manager = openManager()

        #expect(try rows(manager.database.writer) == before)
        try expectNothingAddedForPins(manager.database.writer)
        #expect(try manager.questions().map(\.revision) == [7])
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current)
        #expect(manager.hasUnsentEdit("file"))
    }

    /// Version 8 did not record what a failed change was, so nothing is taken for a move to the Trash, and a deletion may have been carried out.
    @Test func versionEightKeepsItsFailuresAndEdits() throws {
        let pool = try DatabasePool(path: databaseURL.path)
        try DatabaseSchema.migrator.migrate(pool, upTo: "v8_unsentEdits")
        try pool.write { db in
            try ItemMetadataRecord(DatabaseTestSuites.makeFile(ocId: "file", fileName: "File.txt")).upsertRow(db)
            try db.execute(sql: "INSERT INTO openFailure (itemIdentifier, operation, name, path, kind, date) VALUES ('file', 2, 'File.txt', 'File.txt', 6, 1)")
            try UnsentEditRecord(itemIdentifier: "file", offer: "offer").insert(db)
            try db.execute(sql: "PRAGMA user_version = 8")
        }
        try pool.close()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = 8

        let manager = openManager()

        let failure = try #require(try manager.database.writer.read { try OpenFailureRecord.fetchOne($0) })
        #expect(failure.itemIdentifier == "file" && !failure.putsInTrash && failure.mayBeDone)
        #expect(manager.hasUnsentEdit("file"))
        #expect(try manager.cancelledUploads().isEmpty)
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current)
    }

    /// Version 9 did not record whether a pin was listed to the end, nor which version of a file is here.
    @Test func versionNineKeepsItsPinsAndListsThemAgain() throws {
        let pool = try DatabasePool(path: databaseURL.path)
        try DatabaseSchema.migrator.migrate(pool, upTo: "v9_cancellations")
        let account = DatabaseTestSuites.account
        try pool.write { db in
            var folder = DatabaseTestSuites.makeFile(ocId: "folder", fileName: "Folder")
            folder.directory = true
            folder.visitedDirectory = true
            folder.keepDownloaded = true
            try ItemMetadataRecord(folder).upsertRow(db)
            for ocId in ["here", "failed"] {
                var file = DatabaseTestSuites.makeFile(ocId: ocId, fileName: ocId + ".txt", serverUrl: account.davFilesUrl + "/Folder")
                file.downloaded = true
                file.keepDownloaded = true
                try ItemMetadataRecord(file).upsertRow(db)
            }
            try db.execute(
                sql: "INSERT INTO openFailure (itemIdentifier, operation, name, kind, date) VALUES ('failed', ?, 'failed.txt', ?, 1)",
                arguments: [SyncOperationKind.fetch.rawValue, SyncFailureKind.temporary.rawValue]
            )
            try db.execute(sql: "PRAGMA user_version = 9")
        }
        try pool.close()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = 9

        let status = try openManager().keptDownloads()

        #expect(status.isListing)
        #expect(status.missingFiles == ["failed"])
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current)
    }

    /// Every older version with its pins, which none of them had a way to leave anything out of.
    @Test(arguments: ["v1_initial", "v2_openFailures", "v3_backingStore", "v4_readFoldersAgain", "v6_pendingDecisions", "v7_versionQuestions", "v8_unsentEdits", "v9_cancellations", "v10_keptDownloads"])
    func anOlderVersionKeepsItsPinsAndLeavesNothingOut(migration: String) throws {
        let pool = try DatabasePool(path: databaseURL.path)
        try DatabaseSchema.migrator.migrate(pool, upTo: migration)
        let version = try #require(Int(migration.dropFirst().prefix { $0.isNumber }))
        try pool.write { db in
            var folder = DatabaseTestSuites.makeFile(ocId: "folder", fileName: "Folder")
            folder.directory = true
            folder.keepDownloaded = true
            try ItemMetadataRecord(folder).upsertRow(db)
            try db.execute(sql: "PRAGMA user_version = \(version)")
        }
        try pool.close()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = version

        let manager = openManager()

        #expect(manager.itemMetadata(ocId: "folder")?.keepDownloaded == true)
        #expect(!manager.isLeftOut("folder"))
        #expect(try manager.keptDownloads().isListing)
        #expect(StoreVersionGuard.recordedVersion(at: databaseURL) == StoreVersion.current)
    }

    /// Version 7 did not record which changes had contents.
    @Test func versionSevenTakesWhatCanBeAnEditForOne() throws {
        let pool = try DatabasePool(path: databaseURL.path)
        try DatabaseSchema.migrator.migrate(pool, upTo: "v7_versionQuestions")
        try pool.write { db in
            for (ocId, status, uploaded) in [("synced", Status.normal, true), ("failed", .uploadError, true), ("waiting", .uploadAwaitingReconciliation, false)] {
                var row = DatabaseTestSuites.makeFile(ocId: ocId, fileName: ocId + ".txt")
                row.status = status.rawValue
                row.uploaded = uploaded
                try ItemMetadataRecord(row).upsertRow(db)
            }
            for (item, operation, kind) in [("synced", SyncOperationKind.modify, SyncFailureKind.temporary), ("rowless", .modify, .serverUnreachable), ("new", .create, .storageFull), ("downloaded", .fetch, .temporary)] {
                try db.execute(
                    sql: "INSERT INTO openFailure (itemIdentifier, operation, name, kind, date) VALUES (?, ?, ?, ?, 1)", arguments: [item, operation.rawValue, item, kind.rawValue]
                )
            }
            try db.execute(sql: "PRAGMA user_version = 7")
        }
        try pool.close()
        var marker = domainDefaults
        marker.latestSeenDatabaseVersion = 7

        let edits = try openManager().database.writer.read { try UnsentEditRecord.identifiers.fetchSet($0) }

        #expect(edits == ["failed", "waiting", "rowless", "new"])
    }

    /// Unreleased builds had another version 2.
    @Test func aDevelopmentStoreIsReplaced() throws {
        let earlier = openManager()
        earlier.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "old", fileName: "old.txt"))
        try earlier.database.writer.write { try $0.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v2_deliveries')") }
        #expect(isRefused)
        rebuild()

        let manager = openManager()
        #expect(manager.itemMetadata(ocId: "old") == nil)
        manager.recordScan(isFinished: true, failure: nil)
        #expect(try !manager.openFailures().hasReadRemoteChanges)
    }

    /// macOS can hold items which this file does not know, so a finished search proves nothing, whatever it compared.
    @Test(arguments: [false, true])
    func aReplacedStoreNeverSaysThatItReadTheChanges(isReplaced: Bool) throws {
        if isReplaced {
            _ = openManager()
            try FileManager.default.removeItem(at: databaseURL)
            rebuild()
        }
        let manager = openManager()
        manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "listed", fileName: "listed.txt"))
        manager.recordScan(isFinished: true, failure: nil)
        #expect(try manager.openFailures().hasReadRemoteChanges != isReplaced)
        manager.recordScan(isFinished: false, failure: .temporary)
        manager.recordScan(isFinished: true, failure: nil)
        #expect(try manager.openFailures().hasReadRemoteChanges != isReplaced)
        #expect(try manager.openFailures().totalCount == 0)

        let reopened = openManager()
        #expect(try reopened.openFailures().hasReadRemoteChanges != isReplaced)
        try reopened.eraseFailures()
        #expect(try !reopened.openFailures().hasReadRemoteChanges)
        // The same account comes back.
        let next = openManager()
        next.recordScan(isFinished: true, failure: nil)
        #expect(try next.openFailures().hasReadRemoteChanges != isReplaced)
    }

    /// The earlier search waits for the database while the later one fails.
    @Test func anEarlierSearchNeverReplacesTheResultOfALaterOne() async throws {
        let manager = openManager()
        let allReadersBusy = DispatchGroup()
        let released = DispatchSemaphore(value: 0)
        let readers = MetadataDatabase.configuration(label: "").maximumReaderCount
        for _ in 0 ..< readers {
            allReadersBusy.enter()
            Thread.detachNewThread {
                try? manager.database.writer.read { _ in
                    allReadersBusy.leave()
                    released.wait()
                }
            }
        }
        await withCheckedContinuation { continuation in allReadersBusy.notify(queue: .global()) { continuation.resume() } }

        await withCheckedContinuation { finished in
            let isOver = OSAllocatedUnfairLock(initialState: false)
            Thread.detachNewThread {
                manager.recordScan(isFinished: true, failure: nil)
                isOver.withLock { $0 = true }
                finished.resume()
            }
            // The earlier result is recorded before the later one, whether or not its write has to wait.
            let deadline = ContinuousClock.now + asyncTestTimeout
            while manager.failureState.withLock({ $0.unwrittenScan == nil }), !isOver.withLock({ $0 }), ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
            #expect(ContinuousClock.now < deadline)
            manager.recordScan(isFinished: false, failure: .temporary)
            for _ in 0 ..< readers { released.signal() }
        }

        let list = try manager.openFailures()
        #expect(!list.hasReadRemoteChanges)
        #expect(list.totalCount == 1)
    }

    @Test func theDefaultsRoundTripTheMarker() {
        var marker = domainDefaults
        #expect(marker.latestSeenDatabaseVersion == nil)

        marker.latestSeenDatabaseVersion = 3
        #expect(domainDefaults.latestSeenDatabaseVersion == 3)

        marker.latestSeenDatabaseVersion = nil
        #expect(domainDefaults.latestSeenDatabaseVersion == nil)
    }
}
