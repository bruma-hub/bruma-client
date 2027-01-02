//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import os
import Testing
@testable import TestInterface

private extension UnknownItemFixture {
    /// A server with these files, which macOS has listed. The identifiers sort in the given order.
    static func listing(_ paths: String..., offersTrash: Bool = false) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: offersTrash, locks: true)
        fixture.server["Other"] = .init(number: 10, directory: true, etag: "other-1")
        for (index, path) in paths.enumerated() {
            fixture.addFile(path, number: 11 + index)
        }
        try await fixture.listAll()
        return fixture
    }

    func addFile(_ path: String, number: Int) {
        server[path] = .init(number: number, etag: "v1", contents: Data("server".utf8))
    }

    func listAll() async throws {
        try await list("", "/Folder", "/Other")
    }

    func list(_ paths: String...) async throws {
        for path in paths {
            let listing = await Enumerator.readServerUrl(
                server.account.davFilesUrl + path, account: server.account, remoteInterface: server.kit, dbManager: manager, log: FileProviderLogMock()
            )
            try #require(listing.error == nil)
        }
    }

    func moveFolder(to parent: NSFileProviderItemIdentifier) async -> (any Error)? {
        await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(Self.identifier(41), "Folder", in: parent, contentType: .folder),
                baseVersion: .init(contentVersion: Data("folder-1".utf8), metadataVersion: Data()),
                changedFields: .parentItemIdentifier, contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    /// The user renames a lock file.
    func rename(_ lockFile: String, to name: String) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(lockFile, name, in: .init(Self.identifier(41)), contentType: .plainText),
                baseVersion: .init(), changedFields: .filename, contents: url, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    /// The server's capabilities are read again for the next request.
    func forgetCapabilities() async throws {
        let account = server.account.ncKitAccount
        let known = try #require(await RetrievedCapabilitiesActor.shared.getCapabilities(for: account))
        await RetrievedCapabilitiesActor.shared.setCapabilities(forAccount: account, capabilities: known.capabilities, retrievedAt: .distantPast)
    }

    func refuse(_ method: String) {
        server.answer { $0.method == method ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
    }

    func document() async -> Item? {
        await Self.waitForAnswer { answer in
            _ = provider.item(for: .init(Self.identifier(11)), request: NSFileProviderRequest()) { item, _ in answer(item as? Item) }
        }
    }

    func save(_ name: String, version: String) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(Self.identifier(11), name, in: .init(Self.identifier(41)), contentType: .data),
                baseVersion: .init(contentVersion: Data(version.utf8), metadataVersion: Data()),
                changedFields: .contents, contents: url, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    func renameFolder(to name: String) async -> (any Error)? {
        await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(Self.identifier(41), name, in: .rootContainer, contentType: .folder),
                baseVersion: .init(), changedFields: .filename, contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    /// The lock file as builds before the identifier was stored left it.
    func forgetLockedDocument(of lockFile: String, recordedPath: String) throws {
        var metadata = try #require(manager.itemMetadata(ocId: lockFile))
        metadata.fileId = metadata.ocId
        metadata.path = recordedPath
        manager.addItemMetadata(metadata)
    }

    /// An application opens a document in the folder and writes its lock file.
    ///
    /// - Parameter opening: How often it did. macOS gives every new file another identifier.
    func createLockFile(_ name: String, opening: Int = 1) async -> (identifier: String?, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate("template-\(opening)-" + name, name, in: .init(Self.identifier(41)), contentType: .data),
                fields: [.contents, .filename],
                contents: nil,
                request: NSFileProviderRequest()
            ) { item, _, _, error in answer((item?.itemIdentifier.rawValue, error)) }
        }
    }

    /// Somebody else locked the file, as the last listing said and macOS knows.
    func holdForeignLock(until end: Date) async throws -> String {
        // The next search then finds nothing new on the server.
        _ = try await search(since: Date(), notifier: MockChangeNotificationInterface {})
        let identifier = Self.identifier(42)
        var metadata = try #require(manager.itemMetadata(ocId: identifier))
        metadata.downloaded = true
        metadata.permissions = "RGDNVW"
        metadata.lock = true
        metadata.lockOwner = "colleague"
        metadata.lockOwnerType = NKLockType.user.rawValue
        metadata.lockTimeOut = end
        manager.addItemMetadata(metadata)
        #expect(manager.markReported([metadata]))
        return identifier
    }

    /// A search for changes, as macOS starts it after a signal.
    func search(since anchor: Date, notifier: MockChangeNotificationInterface) async throws -> [any NSFileProviderItemProtocol] {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: server.account, remoteInterface: server.kit, dbManager: manager,
            scanLimits: .untimed,
            changeNotificationInterface: notifier, log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: anchor, storeIdentity: manager.storeIdentity))
        await MainActor.run {}
        return observer.changedItems
    }

    func countStatementsOfWriter(in count: OSAllocatedUnfairLock<Int>) {
        manager.database.writer.writeWithoutTransaction { db in
            db.trace { _ in count.withLock { $0 += 1 } }
        }
    }

    func files(sent method: String) -> [String] {
        server.requests(method: method).compactMap { $0.path.components(separatedBy: "/files/\(server.account.id)/").last }
    }
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Suite("Lock files")
    struct LockFileTests {
        @Test(arguments: [
            (lockFile: "~$cument.docx", document: "Document.docx", decoy: "Other/Old document.docx"),
            (lockFile: "~$cument.docx", document: "Document.docx", decoy: "Folder/Old document.docx"),
            (lockFile: "~$budget.xlsx", document: "budget.xlsx", decoy: "Folder/Yearly budget.xlsx"),
            (lockFile: ".~lock.Notes.odt#", document: "Notes.odt", decoy: "Other/My Notes.odt"),
            (lockFile: ".~lock.Notes.odt#", document: "Notes.odt", decoy: "Folder/My Notes.odt"),
            (lockFile: "Plan.dwl", document: "Plan.DWG", decoy: "Folder/Old Plan.dwg"),
            (lockFile: "~Book~0kjyv(.idlk", document: "Book.indd", decoy: "Other/Book.icml")
        ])
        func aLockFileLocksTheDocumentBesideIt(lockFile: String, document: String, decoy: String) async throws {
            let fixture = try await UnknownItemFixture.listing(decoy, "Folder/" + document)
            defer { fixture.finish() }

            let created = await fixture.createLockFile(lockFile)

            #expect(created.error == nil)
            #expect(fixture.files(sent: "LOCK") == ["Folder/" + document])
            fixture.server.forgetRequests()
            #expect(await fixture.delete(try #require(created.identifier)) == nil)
            let requests = fixture.server.requests.map { "\($0.method) \($0.path.components(separatedBy: "/files/\(fixture.server.account.id)/").last ?? "")" }
            #expect(requests == ["PROPFIND Folder/" + document, "UNLOCK Folder/" + document])
        }

        @Test(arguments: [
            (lockFile: "~$Report.docx", documents: ["Folder/Report.docx", "Folder/MyReport.docx"]),
            (lockFile: "~$expenses.ods", documents: ["Folder/expenses.ods", "Folder/myexpenses.ods"]),
            (lockFile: "~$Monthly.docx", documents: ["Folder/Monthly.docx", "Folder/MyMonthly.docx"]),
            (lockFile: "~$budget.xlsx", documents: ["Folder/budget.xlsx", "Folder/2-budget.xlsx"]),
            (lockFile: "~Book~0kjyv(.idlk", documents: ["Folder/Book.indd", "Folder/Book.icml"]),
            (lockFile: "~$cument.docx", documents: ["Other/Document.docx"]),
            (lockFile: "Plan.dwl", documents: ["Other/Plan.dwg"])
        ])
        func withoutExactlyOneDocumentNothingIsLocked(lockFile: String, documents: [String]) async throws {
            let fixture = try await UnknownItemFixture.listing(documents[0], documents.last!)
            defer { fixture.finish() }

            #expect((await fixture.createLockFile(lockFile).error as? NSFileProviderError)?.code == .excludedFromSync)

            #expect(fixture.files(sent: "LOCK").isEmpty)
        }

        enum Move: CaseIterable {
            case none, rename, toAnotherFolder, ofItsFolder

            var documentPath: String {
                switch self {
                    case .none: "Folder/MyReport.docx"
                    case .rename: "Folder/Final.docx"
                    case .toAnotherFolder: "Other/MyReport.docx"
                    case .ofItsFolder: "Renamed/MyReport.docx"
                }
            }
        }

        /// Another document that fits the name of the lock file is there by then.
        @Test(arguments: Move.allCases)
        func theLockedDocumentIsUnlockedWhereItIsNow(move: Move) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/MyReport.docx")
            defer { fixture.finish() }
            let lockFile = try #require(await fixture.createLockFile("~$Report.docx").identifier)
            fixture.addFile("Folder/Report.docx", number: 5)
            try await fixture.listAll()
            // The server refuses to rename a locked file for this Mac, but not its folder.
            switch move {
                case .none: break
                case .ofItsFolder: #expect(await fixture.renameFolder(to: "Renamed") == nil)
                case .rename, .toAnotherFolder:
                    fixture.server.move("Folder/MyReport.docx", to: move.documentPath)
                    try await fixture.listAll()
            }

            #expect(await fixture.delete(lockFile) == nil)

            #expect(fixture.files(sent: "UNLOCK") == [move.documentPath])
            #expect(fixture.server[move.documentPath]?.lockToken == nil)
            #expect(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(11))?.lock == false)
        }

        @Test func theDocumentIsUnlockedAfterARestart() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/MyReport.docx")
            let lockFile = try #require(await fixture.createLockFile("~$Report.docx").identifier)
            let restarted = try UnknownItemFixture(restarting: fixture)
            defer { restarted.finish() }
            restarted.addFile("Folder/Report.docx", number: 5)
            try await restarted.listAll()

            #expect(await restarted.delete(lockFile) == nil)

            #expect(restarted.files(sent: "UNLOCK") == ["Folder/MyReport.docx"])
        }

        /// A row can name any document, and the path in it can name the folder as it was before.
        @Test(arguments: [(recorded: "Notes.docx", unlocked: ["Folder/Notes.docx"]), (recorded: "Gone.docx", unlocked: [])])
        func aLockFileOfAnEarlierBuildReleasesOnlyWhatItRecorded(recorded: String, unlocked: [String]) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Report.docx", "Folder/Notes.docx")
            defer { fixture.finish() }
            let lockFile = try #require(await fixture.createLockFile("~$Report.docx").identifier)
            // The earlier build locked the document it recorded.
            fixture.server["Folder/Notes.docx"]?.lockToken = "files_lock/token"
            try fixture.forgetLockedDocument(of: lockFile, recordedPath: fixture.server.account.davFilesUrl + "/Old name/" + recorded)

            #expect(await fixture.delete(lockFile) == nil)

            #expect(fixture.files(sent: "UNLOCK") == unlocked)
        }

        /// The server drops the lock with the file. If it is in the server's trash, the lock stays with it and is back after a restore.
        @Test func nothingIsUnlockedForADocumentThatWasDeleted() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/MyReport.docx")
            defer { fixture.finish() }
            let lockFile = try #require(await fixture.createLockFile("~$Report.docx").identifier)
            fixture.server["Folder/MyReport.docx"] = nil
            fixture.addFile("Folder/Report.docx", number: 5)
            try await fixture.listAll()

            #expect(await fixture.delete(lockFile) == nil)

            #expect(fixture.files(sent: "UNLOCK").isEmpty)
        }

        enum Refusal: CaseIterable {
            case offline, serverError, missing, unreadableCapabilities
        }

        @Test(arguments: Refusal.allCases)
        func aFailedUnlockIsRepeated(refusal: Refusal) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            let lockFile = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            if refusal == .unreadableCapabilities {
                try await fixture.forgetCapabilities()
            }
            fixture.server.answer { request in
                switch refusal {
                    case .unreadableCapabilities: request.path.hasSuffix("/cloud/capabilities") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil
                    case .missing: request.method == "UNLOCK" ? DAVServerMock.davError(404, "NotFound") : nil
                    case .serverError: request.method == "UNLOCK" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil
                    case .offline: .offline
                }
            }

            for _ in 1 ... 2 {
                let error = await fixture.delete(lockFile)
                #expect(error != nil)
                #expect((error as? NSFileProviderError)?.code != .noSuchItem)
                #expect(try fixture.manager.openFailures().totalCount == 1)
            }
            fixture.server.answer(with: nil)
            #expect(await fixture.delete(lockFile) == nil)

            #expect(fixture.server["Folder/Document.docx"]?.lockToken == nil)
            #expect(try fixture.manager.openFailures().totalCount == 0)
            #expect(fixture.manager.itemMetadata(ocId: lockFile)?.deleted == true)
        }

        /// - Parameter isLocked: Whether the server accepted the second LOCK. If not, the document was closed before macOS asked again, and nothing removed the row.
        @Test(arguments: [true, false])
        func aRepeatedDeletionKeepsTheLockOfADocumentThatIsOpenAgain(isLocked: Bool) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            let first = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            fixture.refuse("UNLOCK")
            #expect(await fixture.delete(first) != nil)
            fixture.refuse(isLocked ? "UNLOCK" : "LOCK")
            let second = await fixture.createLockFile("~$cument.docx", opening: 2)
            #expect((second.error == nil) == isLocked)
            fixture.server.answer(with: nil)

            #expect(await fixture.delete(first) == nil)

            #expect(fixture.files(sent: "UNLOCK").count == (isLocked ? 1 : 2))
            #expect((fixture.server["Folder/Document.docx"]?.lockToken != nil) == isLocked)
            #expect((fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(11))?.lockToken != nil) == isLocked)
            #expect(try fixture.manager.openFailures().totalCount == (isLocked ? 0 : 1), "The creation that failed is another failure.")
            if isLocked {
                #expect(await fixture.delete(try #require(second.identifier)) == nil)
                #expect(fixture.files(sent: "UNLOCK").count == 2)
                #expect(fixture.server["Folder/Document.docx"]?.lockToken == nil)
            }
        }

        /// The person owns the file and has it open. The lock of this Mac ends, and a colleague locks it before it is closed.
        @Test(arguments: [2, 0])
        func closingADocumentLeavesTheLockOfAColleague(lockOwnerType: Int) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            let lockFile = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            fixture.server["Folder/Document.docx"]?.lockToken = "theirs"
            fixture.server["Folder/Document.docx"]?.lockOwner = "colleague"
            fixture.server["Folder/Document.docx"]?.lockOwnerType = lockOwnerType

            #expect(await fixture.delete(lockFile) == nil)

            #expect(fixture.files(sent: "UNLOCK").isEmpty)
            #expect(fixture.server["Folder/Document.docx"]?.lockToken == "theirs")
            #expect(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(11))?.lockOwner == "colleague")
        }

        @Test func aServerWithoutLockTypesKeepsTheLockForTheSecondProgram() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            fixture.server["Folder/Document.docx"]?.lockOwnerType = 0
            let word = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            let libreOffice = try #require(await fixture.createLockFile(".~lock.Document.docx#").identifier)
            #expect(fixture.files(sent: "LOCK").count == 2)

            #expect(await fixture.delete(word) == nil)
            #expect(fixture.files(sent: "UNLOCK").isEmpty)
            #expect(await fixture.delete(libreOffice) == nil)
            #expect(fixture.files(sent: "UNLOCK") == ["Folder/Document.docx"])
        }

        enum FolderRename: CaseIterable {
            case none, here, foundInAListing
        }

        @Test(arguments: FolderRename.allCases)
        func aDocumentOpenInTwoProgramsIsUnlockedAfterTheSecondClosesIt(folderRename: FolderRename) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            let word = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            let libreOffice = try #require(await fixture.createLockFile(".~lock.Document.docx#").identifier)
            switch folderRename {
                case .none: break
                case .here: #expect(await fixture.renameFolder(to: "Renamed") == nil)
                case .foundInAListing:
                    for path in ["", "/Document.docx", "/Report.txt"] {
                        fixture.server.move("Folder" + path, to: "Renamed" + path)
                    }
                    try await fixture.list("")
            }
            let folder = folderRename == .none ? "Folder" : "Renamed"
            try #require(fixture.manager.itemMetadata(ocId: word)?.serverUrl.hasSuffix(folder) == true)

            #expect(await fixture.delete(word) == nil)
            #expect(fixture.files(sent: "UNLOCK").isEmpty)
            #expect(await fixture.delete(libreOffice) == nil)
            #expect(fixture.files(sent: "UNLOCK") == [folder + "/Document.docx"])
        }

        enum FolderChange: CaseIterable {
            case renamedHere, movedHere, foundInAListing
        }

        /// The server keeps a lock by file ID, so the token of this Mac still allows writing.
        @Test(arguments: FolderChange.allCases)
        func anOpenDocumentStaysWritableWhenItsFolderChanges(change: FolderChange) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            #expect(await fixture.createLockFile("~$cument.docx").error == nil)
            let version = try #require(await fixture.document()).itemVersion.contentVersion
            var folder = "Renamed"
            switch change {
                case .renamedHere: #expect(await fixture.renameFolder(to: "Renamed") == nil)
                case .movedHere:
                    folder = "Other/Folder"
                    #expect(await fixture.moveFolder(to: .init(UnknownItemFixture.identifier(10))) == nil)
                case .foundInAListing:
                    for path in ["", "/Document.docx", "/Report.txt"] {
                        fixture.server.move("Folder" + path, to: "Renamed" + path)
                    }
                    try await fixture.list("")
            }
            try await fixture.list("/" + folder)

            let document = try #require(await fixture.document())
            #expect(document.capabilities.contains(.allowsWriting))
            #expect(document.fileSystemFlags.contains(.userWritable))
            #expect(document.itemVersion.contentVersion == version)
            #expect(try await fixture.save("Document.docx", version: String(decoding: version, as: UTF8.self)) == nil)
            #expect(fixture.server[folder + "/Document.docx"]?.contents == fixture.edit)
        }

        @Test func aDocumentLockedBySomebodyElseStaysLockedWhenItsFolderIsRenamed() async throws {
            let fixture = try await UnknownItemFixture.listing()
            defer { fixture.finish() }
            let identifier = try await fixture.holdForeignLock(until: Date().addingTimeInterval(600))

            #expect(await fixture.renameFolder(to: "Renamed") == nil)

            let row = try #require(fixture.manager.itemMetadata(ocId: identifier))
            #expect(row.lockOwner == "colleague")
            #expect(row.lockToken == nil)
        }

        /// macOS would drop the lock file of a creation that failed, and nothing would release the lock.
        @Test func aLockTheServerAcceptedIsNoFailure() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            try fixture.manager.setItemMetadataWriteFailureForTesting(true, ocId: UnknownItemFixture.identifier(11))

            let created = await fixture.createLockFile("~$cument.docx")

            #expect(created.error == nil)
            try fixture.manager.setItemMetadataWriteFailureForTesting(false)
            #expect(await fixture.delete(try #require(created.identifier)) == nil)
            #expect(fixture.server["Folder/Document.docx"]?.lockToken == nil)
        }

        /// It is a new file for the server then, and macOS never deletes the lock file.
        @Test(arguments: [nil, "UNLOCK", "PUT"])
        func aLockFileThatGetsAnOrdinaryNameReleasesItsDocument(refused: String?) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            let lockFile = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            if let refused {
                fixture.refuse(refused)
                #expect(try await fixture.rename(lockFile, to: "Copy.txt") != nil)
                try #require(fixture.manager.itemMetadata(ocId: lockFile)?.deleted == false)
                fixture.server.answer(with: nil)
            }

            #expect(try await fixture.rename(lockFile, to: "Copy.txt") == nil)

            #expect(fixture.server["Folder/Document.docx"]?.lockToken == nil)
            #expect(fixture.server["Folder/Copy.txt"]?.contents == fixture.edit)
            #expect(fixture.manager.itemMetadata(ocId: lockFile)?.deleted == true)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// Its only copy is on this Mac until the upload succeeded.
        @Test func aLockFileThatGetsAnOrdinaryNameIsNeverReportedAsDeleted() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            let lockFile = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            try fixture.manager.recordDeletionsForTesting(ocId: lockFile)
            fixture.refuse("PUT")

            #expect(try await fixture.rename(lockFile, to: "Copy.txt") != nil)

            #expect(try fixture.manager.recordedDeletionsForTesting() == 0)
            #expect(fixture.server["Folder/Document.docx"]?.lockToken == nil)
            fixture.server.answer(with: nil)
            #expect(try await fixture.rename(lockFile, to: "Copy.txt") == nil)
            #expect(fixture.server["Folder/Copy.txt"]?.contents == fixture.edit)
            #expect(try fixture.manager.recordedDeletionsForTesting() == 1)
        }

        /// Without its row the later deletion of the lock file would release nothing.
        @Test func nothingIsLockedForALockFileThatCannotBeStored() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            try fixture.manager.setItemMetadataWriteFailureForTesting(true, ocId: "template-1-~$cument.docx")

            let created = await fixture.createLockFile("~$cument.docx")

            #expect((created.error as? CocoaError)?.code == .fileWriteUnknown)
            #expect(fixture.files(sent: "LOCK").isEmpty)
            try fixture.manager.setItemMetadataWriteFailureForTesting(false)
            #expect(await fixture.createLockFile("~$cument.docx").error == nil)
            #expect(fixture.files(sent: "LOCK") == ["Folder/Document.docx"])
        }

        @Test func aLockFileIsCreatedAgainWhenTheServerDidNotSayWhetherItLocks() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
            try await fixture.forgetCapabilities()
            fixture.server.answer { $0.path.hasSuffix("/cloud/capabilities") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

            let failed = await fixture.createLockFile("~$cument.docx")

            #expect(failed.error != nil)
            #expect((failed.error as? NSFileProviderError)?.code != .excludedFromSync)
            fixture.server.answer(with: nil)
            #expect(await fixture.createLockFile("~$cument.docx").error == nil)
            #expect(fixture.files(sent: "LOCK") == ["Folder/Document.docx"])
        }

        /// The server gives a file two locks when two LOCKs meet, and an UNLOCK removes only one. An UNLOCK that arrives after the next LOCK releases that one.
        @Test(arguments: [false, true])
        func lockRequestsForADocumentAreSentOneAfterAnother(isOpenedAgain: Bool) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Plan.dwg")
            defer { fixture.finish() }
            let first = isOpenedAgain ? await fixture.createLockFile("Plan.dwl").identifier : nil
            let open = OSAllocatedUnfairLock(initialState: (now: 0, most: 0))
            fixture.server.run { request in
                guard ["LOCK", "UNLOCK"].contains(request.method) else { return }
                open.withLock {
                    $0.now += 1
                    $0.most = max($0.most, $0.now)
                }
                try? await Task.sleep(for: .milliseconds(200))
                open.withLock { $0.now -= 1 }
            }

            async let one = first == nil ? fixture.createLockFile("Plan.dwl").error : fixture.delete(first!)
            async let other = fixture.createLockFile("Plan.dwl2", opening: 2).error

            #expect(await [one, other].compactMap(\.self).isEmpty)
            #expect(open.withLock { $0.most } == 1)
            #expect(fixture.server["Folder/Plan.dwg"]?.lockToken != nil)
        }

        /// macOS can delete both at the same time.
        @Test func theTwoLockFilesOfADrawingUnlockItOnce() async throws {
            for _ in 1 ... 10 {
                let fixture = try await UnknownItemFixture.listing("Folder/Plan.dwg")
                defer { fixture.finish() }
                let one = try #require(await fixture.createLockFile("Plan.dwl").identifier)
                let other = try #require(await fixture.createLockFile("Plan.dwl2").identifier)
                // Both deletions wait for the same answer and go on together.
                try await fixture.forgetCapabilities()

                async let first = fixture.delete(one)
                async let second = fixture.delete(other)
                let errors = await [first, second].compactMap(\.self)

                #expect(errors.isEmpty)
                #expect(fixture.files(sent: "UNLOCK") == ["Folder/Plan.dwg"])
            }
        }

        enum LockMeanwhile: CaseIterable {
            case none, ofColleague, ofAnotherMac
        }

        /// The lock of this Mac ended while the server could not be reached. The server lets the owner of a file release every lock.
        @Test(arguments: LockMeanwhile.allCases, [false, true])
        func aRepeatedDeletionReleasesOnlyTheLockOfThisMac(lock: LockMeanwhile, capabilitiesFailedFirst: Bool) async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            let lockFile = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            if capabilitiesFailedFirst {
                try await fixture.forgetCapabilities()
            }
            fixture.server.answer { _ in .offline }
            #expect(await fixture.delete(lockFile) != nil)
            fixture.server.answer(with: nil)
            switch lock {
                case .none: fixture.server["Folder/Document.docx"]?.lockToken = nil
                case .ofColleague:
                    fixture.server["Folder/Document.docx"]?.lockToken = "theirs"
                    fixture.server["Folder/Document.docx"]?.lockOwner = "colleague"
                case .ofAnotherMac:
                    fixture.server["Folder/Document.docx"]?.lockToken = "other"
                    fixture.server["Folder/Document.docx"]?.lockTime += 600
            }
            let unlocks = fixture.files(sent: "UNLOCK").count

            #expect(await fixture.delete(lockFile) == nil)

            #expect(fixture.files(sent: "UNLOCK").count == unlocks)
            #expect((fixture.server["Folder/Document.docx"]?.lockToken != nil) == (lock != .none))
            #expect(try fixture.manager.openFailures().totalCount == 0)
            let stored = try #require(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(11)))
            #expect(stored.lockToken == nil)
            #expect(stored.lock == (lock != .none))
            #expect((stored.lockOwner ?? "") == (lock == .none ? "" : lock == .ofColleague ? "colleague" : "user"))
        }

        /// The server cannot unlock what is in its trash.
        @Test func aDocumentInTheTrashIsUnlockedAfterItsRestore() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx", offersTrash: true)
            defer { fixture.finish() }
            fixture.server.setListsTrash()
            let lockFile = try #require(await fixture.createLockFile("~$cument.docx").identifier)
            #expect(await fixture.moveFolder(to: .trashContainer) == nil)
            try #require(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(11))?.isTrashed == true)

            #expect(await fixture.delete(lockFile) != nil)
            #expect(fixture.files(sent: "UNLOCK").isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 1)

            #expect(await fixture.moveFolder(to: .rootContainer) == nil)
            try await fixture.listAll()
            #expect(await fixture.delete(lockFile) == nil)
            #expect(fixture.files(sent: "UNLOCK") == ["Folder/Document.docx"])
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// The server says nothing when a lock ends by itself.
        @Test func aLockThatEndedAllowsWritingAgain() async throws {
            let fixture = try await UnknownItemFixture.listing()
            defer { fixture.finish() }
            let identifier = try await fixture.holdForeignLock(until: Date().addingTimeInterval(-1))

            let changes = try await fixture.search(since: Date(), notifier: MockChangeNotificationInterface {})

            let file = try #require(changes.first { $0.itemIdentifier.rawValue == identifier })
            #expect(file.capabilities?.contains(.allowsWriting) == true)
            let released = fixture.manager.itemMetadata(ocId: identifier)
            _ = try await fixture.search(since: Date(), notifier: MockChangeNotificationInterface {})
            #expect(fixture.manager.itemMetadata(ocId: identifier) == released)
        }

        @Test func macOSIsAskedToSearchWhenTheNextLockEnds() async throws {
            let fixture = try await UnknownItemFixture.listing()
            defer { fixture.finish() }
            let end = Date().addingTimeInterval(1)
            // The first search takes place before the end, however long it takes.
            fixture.manager.lockEndSignal.now = { end.addingTimeInterval(-1) }
            let identifier = try await fixture.holdForeignLock(until: end)
            let (signals, signal) = AsyncStream<Date>.makeStream()
            let notifier = MockChangeNotificationInterface { signal.yield(Date()) }

            let changes = try await fixture.search(since: Date(), notifier: notifier)

            #expect(!changes.contains { $0.itemIdentifier.rawValue == identifier })
            #expect(try #require(await nextTestValue(from: signals)) >= end)
            fixture.manager.lockEndSignal.now = { Date() }
            #expect(try await fixture.search(since: end, notifier: notifier).contains { $0.itemIdentifier.rawValue == identifier })
        }

        @Test func anExtensionThatEndedAsksForNoSearch() async throws {
            let fixture = try await UnknownItemFixture.listing()
            _ = try await fixture.holdForeignLock(until: Date().addingTimeInterval(1))
            let signals = OSAllocatedUnfairLock(initialState: 0)
            let notifier = MockChangeNotificationInterface { signals.withLock { $0 += 1 } }
            _ = try await fixture.search(since: Date(), notifier: notifier)

            fixture.finish()
            // A search that was still running plans nothing either.
            fixture.manager.lockEndSignal.plan(at: Date().addingTimeInterval(1), notifier: notifier)

            try await Task.sleep(for: .seconds(1.5))
            #expect(signals.withLock { $0 } == 0)
        }

        @Test func aSearchWithoutEndedLocksWritesNothing() async throws {
            let fixture = try await UnknownItemFixture.listing()
            defer { fixture.finish() }
            let end = Date().addingTimeInterval(60)
            _ = try await fixture.holdForeignLock(until: end)
            let writes = OSAllocatedUnfairLock(initialState: 0)
            fixture.countStatementsOfWriter(in: writes)

            #expect(fixture.manager.clearEndedLocks() == end)

            #expect(writes.withLock { $0 } == 0)
        }

        /// The token of this Mac still allows writing, and the program that has the document open releases the lock.
        @Test func aLockOfThisMacDoesNotEndByItself() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Notes.odt")
            defer { fixture.finish() }
            _ = await fixture.createLockFile(".~lock.Notes.odt#")
            let identifier = UnknownItemFixture.identifier(11)
            var locked = try #require(fixture.manager.itemMetadata(ocId: identifier))
            try #require(locked.lock && locked.lockToken != nil)
            locked.lockTimeOut = Date().addingTimeInterval(-1)
            fixture.manager.addItemMetadata(locked)

            _ = try await fixture.search(since: Date(), notifier: MockChangeNotificationInterface {})

            #expect(fixture.manager.itemMetadata(ocId: identifier)?.lockToken != nil)
        }

        /// Lock files are on this Mac only. What the server has is an ordinary file.
        @Test func aSyncedFileNamedLikeALockFileIsAnOrdinaryFile() async throws {
            let fixture = try await UnknownItemFixture.listing("Folder/Document.docx")
            defer { fixture.finish() }
            let name = "~$cument.docx"
            #expect(try await fixture.modify(fields: [.filename], name: name).error == nil)

            let download = await fixture.fetch()
            #expect(download.error == nil)
            #expect(download.contents == Data("server".utf8))

            #expect(try await fixture.modify(name: name).error == nil)
            #expect(fixture.server["Folder/" + name]?.contents == fixture.edit)

            let version = try #require(fixture.server["Folder/" + name]?.etag)
            #expect(await fixture.delete(baseVersion: Data(version.utf8)) == nil)
            #expect(fixture.server["Folder/" + name] == nil)
            #expect(fixture.files(sent: "UNLOCK").isEmpty)
        }
    }
}
