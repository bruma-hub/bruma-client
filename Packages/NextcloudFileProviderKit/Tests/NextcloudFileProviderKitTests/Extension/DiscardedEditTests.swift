//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import os
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)

private extension UnknownItemFixture {
    /// macOS shows every item in the Trash.
    static func withDiscardedItems() async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: true)
        fixture.server.setListsTrash()
        try await fixture.recordItems()
        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/.Trash/Report.txt") }
        return fixture
    }

    /// What another client deletes goes to the server's trash.
    func deleteOnServer(_ path: String) async throws {
        let (_, _, error) = await server.kit.delete(remotePath: server.account.davFilesUrl + "/" + path, account: server.account, options: .init(), taskHandler: { _ in })
        try #require(error == .success)
    }

    /// The edit of the file, in the Trash or still in its folder.
    func sendEdit(
        in parent: NSFileProviderItemIdentifier = .trashContainer, fields: NSFileProviderItemFields = [.contents, .parentItemIdentifier], hasContents: Bool = true
    ) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(reportID, "Report.txt", in: parent, contentType: .plainText),
                baseVersion: .init(contentVersion: Data("v1".utf8), metadataVersion: Data()),
                changedFields: fields, contents: hasContents ? url : nil, request: NSFileProviderRequest()
            ) { answer($3) }
        }
    }

    /// macOS moves a file directly to the Trash.
    func trash(_ identifier: String, contents: URL?, version: String) async -> (identifier: String?, version: String?, pending: NSFileProviderItemFields, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, "Report.txt", in: .trashContainer, contentType: .plainText),
                baseVersion: .init(contentVersion: Data(version.utf8), metadataVersion: Data()),
                changedFields: contents == nil ? .parentItemIdentifier : [.contents, .parentItemIdentifier], contents: contents, request: NSFileProviderRequest()
            ) { item, pending, _, error in
                answer((item?.itemIdentifier.rawValue, item?.itemVersion.map { String(decoding: $0.contentVersion, as: UTF8.self) }, pending, error))
            }
        }
    }

    func withEdit<Result>(_ body: (URL) async throws -> Result) async throws -> Result {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await body(url)
    }

    func create(_ name: String, in parent: NSFileProviderItemIdentifier, contentType: UTType = .plainText) async throws -> (identifier: String?, error: (any Error)?) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate("template", name, in: parent, contentType: contentType),
                fields: [.contents, .filename], contents: contentType == .folder ? nil : url, request: NSFileProviderRequest()
            ) { item, _, _, error in answer((item?.itemIdentifier.rawValue, error)) }
        }
    }

    /// macOS asks what changed on the server.
    func changes() async throws -> [String] {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(timeIntervalSinceNow: -60), storeIdentity: manager.storeIdentity))
        return try await observer.identifiers()
    }

    func answerUploadAgain(_ identifier: String) async throws {
        let actions: PendingActions? = await Self.waitForAnswer { answer in provider.getPendingActions { answer($0) } }
        let question = try #require(actions?.questions.first { $0.itemIdentifier == identifier })
        let result: QuestionAnswer = await Self.waitForAnswer { answer in
            provider.answerQuestion(withIdentifier: identifier, revision: question.revision, choice: .uploadAgain) { result, _ in answer(result) }
        }
        try #require(result == .accepted)
    }

    /// The edit in its folder waits for the user, who has it uploaded again.
    func allowUpload() async throws {
        #expect(try await isHeld(sendEdit(in: .init(folderID), fields: .contents)))
        try await answerUploadAgain(reportID)
    }

    var writes: [String] {
        server.requests.map(\.method).filter { !["GET", "PROPFIND", "SEARCH"].contains($0) }
    }
}

private func isExcluded(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .excludedFromSync
}

private func isHeld(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .cannotSynchronize
}

private func isRepeated(_ error: (any Error)?) -> Bool {
    (error as? CocoaError)?.code == .fileWriteUnknown
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    /// An edit whose file the server no longer has, put in the Trash by the user.
    @Suite("Discarded edits")
    struct DiscardedEditTests {
        enum DeletedOnServer: CaseIterable {
            case file, fileAndFolder
            /// The server's trash still has the folder with the file in it, but lists only the folder.
            case folderIntoTrash

            var path: String { self == .file ? "Folder/Report.txt" : "Folder" }
        }

        private func delete(_ deleted: DeletedOnServer, on fixture: UnknownItemFixture) async throws {
            try await fixture.deleteOnServer(deleted.path)
            if deleted != .folderIntoTrash {
                fixture.server.emptyTrash()
            }
        }

        /// - Parameter attempts: How often the edit was refused before it was discarded. Each leaves another state behind.
        @Test(arguments: DeletedOnServer.allCases, 0 ... 2)
        func anEditTheServerHasNowhereStaysInTheTrashOfThisMac(deleted: DeletedOnServer, attempts: Int) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            try await delete(deleted, on: fixture)
            for _ in 0 ..< attempts {
                #expect(try await isHeld(fixture.sendEdit(in: .init(folderID), fields: .contents)))
            }
            let writes = fixture.writes

            #expect(try await isExcluded(fixture.sendEdit()))
            #expect(try fixture.manager.openFailures().totalCount == 0)

            // macOS then removes the item from the domain, and the file stays.
            #expect(await fixture.delete(reportID) == nil)
            #expect(fixture.writes == writes)
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.deleted == true)
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload == false)
            #expect(try !fixture.manager.excludedFromSyncMarkerExists(ocId: reportID))
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// Somebody else's file at the same path says nothing about the discarded one.
        @Test func anEditWhosePlaceIsTakenOnTheServerIsDiscardedToo() async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            for _ in 0 ..< 2 {
                fixture.server["Folder/Report.txt"] = nil
                #expect(try await isHeld(fixture.sendEdit(in: .init(folderID), fields: .contents)))
            }
            fixture.server["Folder/Report.txt"] = .init(number: 77, etag: "other", contents: Data("other".utf8))

            #expect(try await isExcluded(fixture.sendEdit()))
            #expect(await fixture.delete(reportID) == nil)
            #expect(fixture.file?.contents == Data("other".utf8))
        }

        @Test(arguments: [false, true])
        func anEditMadeInTheTrashEndsOnceTheServersTrashIsEmptied(isEmptied: Bool) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            try #require(try await fixture.sendEdit(fields: .parentItemIdentifier, hasContents: false) == nil)
            if isEmptied {
                fixture.server.emptyTrash()
            }

            let error = try await fixture.sendEdit(fields: .contents)

            #expect(isExcluded(error) == isEmptied)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == (isEmptied ? [] : [.inTrash]))
            if isEmptied {
                #expect(await fixture.delete(reportID) == nil)
            }
        }

        /// Nobody asked to have it on the server again. A file created on this Mac has no file ID until a listing.
        @Test(arguments: [false, true])
        func anEditWhoseFileAloneIsInTheServersTrashStaysOnThisMac(isFileIDKnown: Bool) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            if !isFileIDKnown {
                var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
                row.fileId = ""
                fixture.manager.addItemMetadata(row)
            }
            try await fixture.deleteOnServer("Folder/Report.txt")

            #expect(try await isExcluded(fixture.sendEdit()))
            #expect(await fixture.delete(reportID) == nil)

            #expect(fixture.file == nil)
            #expect(fixture.server.trashedContents == [Data("server".utf8)])
            #expect(fixture.writes == ["DELETE"], "Only somebody else's.")
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// A listing recorded the server's new version, so the edit would be kept as a conflict copy.
        private func fixtureWithConflict() async throws -> UnknownItemFixture {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            fixture.server["Folder/Report.txt"]?.etag = "v2"
            #expect(try await isRepeated(fixture.sendEdit(in: .init(folderID), fields: .contents)))
            try await fixture.recordItems()
            try #require(fixture.manager.itemMetadata(ocId: reportID)?.holdsServerVersionOfRefusedEdit == true)
            return fixture
        }

        @Test func anEditInConflictWhoseFileAloneIsInTheServersTrashStaysOnThisMac() async throws {
            let fixture = try await fixtureWithConflict()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder/Report.txt")

            #expect(try await isExcluded(fixture.sendEdit()))
            #expect(await fixture.delete(reportID) == nil)

            #expect(fixture.server["Folder/Report (conflicted copy).txt"] == nil)
            #expect(fixture.server.trashedContents == [Data("server".utf8)])
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        @Test(arguments: DeletedOnServer.allCases)
        func anEditInConflictIsDiscardedToo(deleted: DeletedOnServer) async throws {
            let fixture = try await fixtureWithConflict()
            defer { fixture.finish() }
            try await delete(deleted, on: fixture)
            let writes = fixture.writes

            #expect(try await isExcluded(fixture.sendEdit()))
            #expect(await fixture.delete(reportID) == nil)
            #expect(fixture.writes == writes)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// Otherwise a later deletion of the file, restored on the server, would not reach the server.
        @Test(arguments: [false, true])
        func theExclusionEndsWithADeletionAlreadyRecorded(hasRow: Bool) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            try await delete(.file, on: fixture)
            #expect(try await isExcluded(fixture.sendEdit()))
            if hasRow {
                fixture.manager.deleteItemMetadata(ocId: reportID)
            } else {
                fixture.manager.removeItemMetadata(ocId: reportID)
            }

            #expect(await fixture.delete(reportID) == nil)

            #expect(try !fixture.manager.excludedFromSyncMarkerExists(ocId: reportID))
        }

        /// macOS retries it by itself. Told that the reason is gone, it would retry every item it holds.
        @Test func anEditOfAnUnknownFileInATrashedFolderWakesNoOther() async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            let signals = OSAllocatedUnfairLock(initialState: 0)
            fixture.provider.repeatHeldChanges = { signals.withLock { $0 += 1 } }
            try await fixture.deleteOnServer("Folder")
            var folder = try #require(fixture.manager.itemMetadata(ocId: folderID))
            folder.serverUrl = fixture.server.account.trashUrl
            fixture.manager.addItemMetadata(folder)
            fixture.manager.removeItemMetadata(ocId: reportID)

            #expect(try await isRepeated(fixture.sendEdit(in: .init(folderID), fields: .contents)))
            await fixture.provider.repeatEditsTakenOutOfTrash()

            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.temporary])
            #expect(signals.withLock { $0 } == 0)
        }

        enum Doubt: CaseIterable {
            case searchFails, searchIsAPage, serverHasItElsewhere, macOSShowsItElsewhere, macOSDoesNotSay, folderIsUnknown, copyMayBeOnServer, pathIsNotRead, onlyTheSearchMissesIt
        }

        @Test(arguments: Doubt.allCases)
        func anEditIsKeptUnlessItsFileIsKnownToBeGone(doubt: Doubt) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            if doubt == .copyMayBeOnServer {
                fixture.server["Folder/Report.txt"] = nil
                try await fixture.allowUpload()
                fixture.server.answer { $0.method == "PUT" ? .init(status: 504) : nil }
                _ = try await fixture.sendEdit(in: .init(folderID), fields: .contents)
                fixture.server.answer(with: nil)
                try #require(fixture.manager.itemMetadata(ocId: reportID)?.uploadRecovery?.conflictCopyReceipt != nil)
            }
            fixture.server.move("Folder/Report.txt", to: "Elsewhere.txt")
            fixture.server["Folder"] = nil
            if doubt == .onlyTheSearchMissesIt {
                fixture.server["Folder"] = .init(number: 41, directory: true, etag: "folder-1")
                fixture.server.move("Elsewhere.txt", to: "Folder/Report.txt")
                fixture.server["Folder/Report.txt"]?.etag = "v2"
            } else if doubt != .serverHasItElsewhere {
                fixture.server["Elsewhere.txt"] = nil
            }
            switch doubt {
                case .macOSShowsItElsewhere: fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/Report.txt") }
                case .macOSDoesNotSay: fixture.provider.locateItem = { _ in throw NSFileProviderError(.providerNotFound) }
                case .folderIsUnknown: fixture.manager.removeItemMetadata(ocId: folderID)
                default: break
            }
            fixture.server.answer { request in
                switch doubt {
                    case .searchFails where request.method == "SEARCH": DAVServerMock.davError(503, "ServiceUnavailable")
                    case .searchIsAPage where request.method == "SEARCH": .page(200)
                    case .pathIsNotRead where request.method == "PROPFIND" && request.path.hasSuffix("/Report.txt"): DAVServerMock.davError(503, "ServiceUnavailable")
                    case .onlyTheSearchMissesIt where request.method == "SEARCH": .init(status: 207, body: Data(#"<d:multistatus xmlns:d="DAV:"/>"#.utf8))
                    default: nil
                }
            }

            let error = try await fixture.sendEdit()

            #expect(error != nil)
            #expect(!isExcluded(error))
            #expect(try fixture.manager.openFailures().totalCount == 1)
            #expect(try !fixture.manager.excludedFromSyncMarkerExists(ocId: reportID))
        }

        /// The server's trash can still have the item, and then the edit waits for the restore.
        @Test(arguments: [DAVServerMock.davError(503, "ServiceUnavailable"), .page(200)])
        func anEditMadeInTheTrashIsKeptWhileTheServersTrashIsUnknown(reply: DAVServerMock.Reply) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            try #require(try await fixture.sendEdit(fields: .parentItemIdentifier, hasContents: false) == nil)
            fixture.server.emptyTrash()
            fixture.server.answer { $0.method == "PROPFIND" && $0.path.contains("/trashbin/") ? reply : nil }

            #expect(try await !isExcluded(fixture.sendEdit(fields: .contents)))
            #expect(try fixture.manager.openFailures().totalCount == 1)
        }

        /// Excluded, macOS would first download the file, and repeat that without a pause.
        @Test(arguments: DeletedOnServer.allCases, [NSFileProviderItemFields.parentItemIdentifier, [.contents, .parentItemIdentifier]])
        func aDiscardedFileWithoutContentsIsNotExcluded(deleted: DeletedOnServer, fields: NSFileProviderItemFields) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            try await delete(deleted, on: fixture)

            #expect(try await !isExcluded(fixture.sendEdit(fields: fields, hasContents: false)))
            #expect(try !fixture.manager.excludedFromSyncMarkerExists(ocId: reportID))
        }

        /// While the exclusion is not recorded, the deletion macOS asks for next could reach the server.
        @Test func aDiscardedEditIsRepeatedWhenItsExclusionCannotBeRecorded() async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            let item = Item(metadata: row, parentItemIdentifier: .init(folderID), account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager)
            fixture.server["Folder/Report.txt"] = nil
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fixture.edit.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            let (_, error) = await item.modify(
                itemTarget: ItemTemplate(reportID, "Report.txt", in: .trashContainer, contentType: .plainText), changedFields: [.contents, .parentItemIdentifier], contents: url,
                dbManager: fixture.manager, locateItem: fixture.provider.locateItem, exclusionMarkerWriter: { _ in false }
            )

            #expect(isRepeated(error))
            #expect(fixture.writes.isEmpty)
        }

        /// macOS offers an excluded file as a new one when it leaves the Trash.
        @Test(arguments: DeletedOnServer.allCases)
        func aDiscardedEditTakenOutOfTheTrashReachesTheServer(deleted: DeletedOnServer) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            try await delete(deleted, on: fixture)
            #expect(try await isExcluded(fixture.sendEdit()))
            #expect(await fixture.delete(reportID) == nil)

            if deleted != .file {
                let account = fixture.server.account
                let listing = await Enumerator.readServerUrl(account.davFilesUrl, account: account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock())
                #expect(listing.error == nil)
                // Nobody else gets the folder back without a word.
                #expect(try await isHeld(fixture.create("Report.txt", in: .init(folderID)).error))
                #expect(fixture.server["Folder"] == nil)
                try await fixture.answerUploadAgain("template")
            }
            let created = try await fixture.create("Report.txt", in: .init(folderID))

            #expect(created.error == nil)
            #expect(created.identifier != reportID)
            #expect(fixture.file?.contents == fixture.edit)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// The server's version comes back as another file than the one in the Trash of this Mac.
        @Test(arguments: 0 ... 2)
        func aFolderRestoredOnTheServerMeetsNoDiscardedEdit(attempts: Int) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            let account = fixture.server.account
            try await fixture.deleteOnServer("Folder")
            for _ in 0 ..< attempts {
                #expect(try await isHeld(fixture.sendEdit(in: .init(folderID), fields: .contents)))
            }
            #expect(try await isExcluded(fixture.sendEdit()))
            #expect(await fixture.delete(reportID) == nil)
            // Until macOS learns of the deletions, the database keeps the item as deleted.
            _ = try await fixture.changes()

            let trash = await fixture.server.kit.listingTrashAsync(showHiddenFiles: true, account: account.ncKitAccount)
            let name = try #require(trash.items?.first?.fileName)
            let restored = await fixture.server.kit.restoreFromTrash(filename: name, account: account, options: .init(), taskHandler: { _ in })
            #expect(restored.error == .success)
            try await fixture.recordItems()

            #expect(fixture.manager.itemMetadata(ocId: reportID)?.deleted == false)
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.downloaded == false, "macOS does not have the server's version.")
            // macOS gives the edit another name after this answer.
            #expect(try await (fixture.create("Report.txt", in: .init(folderID)).error as? NSFileProviderError)?.code == .filenameCollision)
            #expect(fixture.file?.contents == Data("server".utf8))
            #expect(try await fixture.create("Report 2.txt", in: .init(folderID)).error == nil)
            #expect(fixture.server["Folder/Report 2.txt"]?.contents == fixture.edit)
        }

        /// Put in the Trash with its folder, the edit waits there. Excluded, it would not be offered when the folder is restored.
        @Test(arguments: 0 ... 3, [true, false])
        func anEditInADiscardedFolderWaitsForItsRestore(attempts: Int, withFolder: Bool) async throws {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            defer { fixture.finish() }
            func moveFolder(to parent: NSFileProviderItemIdentifier) async -> (any Error)? {
                await UnknownItemFixture.waitForAnswer { answer in
                    _ = fixture.provider.modifyItem(
                        ItemTemplate(folderID, "Folder", in: parent, contentType: .folder),
                        baseVersion: .init(contentVersion: Data("folder-1".utf8), metadataVersion: Data()),
                        changedFields: .parentItemIdentifier, contents: nil, request: NSFileProviderRequest()
                    ) { answer($3) }
                }
            }
            try await fixture.deleteOnServer("Folder")
            for _ in 0 ..< attempts {
                #expect(try await isHeld(fixture.sendEdit(in: .init(folderID), fields: .contents)))
            }
            let writes = fixture.writes

            #expect(await moveFolder(to: .trashContainer) == nil)
            #expect(try await (fixture.sendEdit(in: .init(folderID), fields: .contents) as? NSFileProviderError)?.code == .cannotSynchronize)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.inTrash])
            #expect(fixture.writes == writes)

            fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/Report.txt") }
            if withFolder {
                #expect(await moveFolder(to: .rootContainer) == nil)
                #expect(try await fixture.sendEdit(in: .init(folderID), fields: .contents) == nil)
            } else {
                #expect(try await fixture.sendEdit(in: .rootContainer) == nil)
            }
            #expect(fixture.server[withFolder ? "Folder/Report.txt" : "Report.txt"]?.contents == fixture.edit)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }
    }

    /// An edit that waited until it became a pending conflict copy.
    @Suite("Waiting edits in the Trash")
    struct WaitingEditTests {
        enum Waiting: CaseIterable {
            /// The user has not answered.
            case notSent
            /// The user allowed the upload.
            case refused, interrupted
            /// The server may have the copy, and nothing can tell where.
            case unconfirmed
            /// The extension ended while the copy was sent, so nothing about the answer is recorded.
            case abandoned, abandonedButStored
            /// The server has the copy, with the edit or with an earlier one.
            case accepted, acceptedEarlierEdit

            var hasReceipt: Bool { [.unconfirmed, .accepted, .acceptedEarlierEdit].contains(self) }
        }

        private static let copyID = UnknownItemFixture.identifier(9500)

        private func fixture(_ waiting: Waiting, deleted: String = "Folder/Report.txt") async throws -> UnknownItemFixture {
            let fixture = try await UnknownItemFixture.withDiscardedItems()
            try await fixture.deleteOnServer(deleted)
            fixture.server.emptyTrash()
            #expect(try await isHeld(fixture.sendEdit(in: .init(folderID), fields: .contents)))
            guard waiting != .notSent else { return fixture }
            try await fixture.answerUploadAgain(reportID)
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
            #expect(try await fixture.sendEdit(in: .init(folderID), fields: .contents) != nil)
            fixture.server.answer(with: nil)
            let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            try #require(row.isPendingConflictCopy)
            func begin() throws -> SendableItemMetadata {
                try #require(try fixture.manager.uploads.beginContentUpload(ocId: reportID, destinationURL: row.remotePath(), baseVersion: Data("v1".utf8)))
            }
            func accept(_ contents: Data, attempted: Data?) throws {
                func digest(_ data: Data) -> String { Data(SHA256.hash(data: data)).base64EncodedString() }
                fixture.server["Folder/Report.txt"] = .init(number: 9500, etag: "copy", contents: contents)
                try fixture.manager.uploads.recordUploadFailure(
                    begin(), errorDescription: "", staleLockToken: nil,
                    recovery: .conflictCopyVerification(digest: digest(contents), ocId: Self.copyID, attemptedDigest: attempted.map(digest))
                )
            }
            switch waiting {
                case .notSent, .refused: break
                case .interrupted: _ = try begin()
                case .unconfirmed:
                    fixture.server.answer { $0.method == "PUT" ? .init(status: 504) : nil }
                    #expect(try await fixture.sendEdit(in: .init(folderID), fields: .contents) != nil)
                    fixture.server.answer(with: nil)
                case .abandoned, .abandonedButStored:
                    _ = try fixture.manager.uploads.markUploadDestinationStarted(begin(), at: row.remotePath())
                    if waiting == .abandonedButStored {
                        fixture.server["Folder/Report.txt"] = .init(number: 9500, etag: "copy", contents: fixture.edit)
                    }
                case .accepted: try accept(fixture.edit, attempted: nil)
                case .acceptedEarlierEdit: try accept(Data("earlier".utf8), attempted: fixture.edit)
            }
            try #require(fixture.manager.itemMetadata(ocId: reportID)?.isPendingConflictCopy == true)
            try #require((fixture.manager.itemMetadata(ocId: reportID)?.uploadRecovery?.conflictCopyReceipt != nil) == waiting.hasReceipt)
            return fixture
        }

        private func capabilities(of identifier: String, in fixture: UnknownItemFixture) async -> NSFileProviderItemCapabilities? {
            await UnknownItemFixture.waitForAnswer { answer in
                _ = fixture.provider.item(for: .init(identifier), request: NSFileProviderRequest()) { item, _ in answer(item?.capabilities) }
            }
        }

        /// Without the Trash, Finder could only delete the edit at once.
        @Test(arguments: Waiting.allCases)
        func aWaitingEditCanGoToTheTrash(waiting: Waiting) async throws {
            let fixture = try await fixture(waiting)
            defer { fixture.finish() }

            let capabilities = try #require(await capabilities(of: reportID, in: fixture))

            #expect(capabilities.isSuperset(of: [.allowsTrashing, .allowsDeleting]))
            // The server can have a copy under this name already.
            #expect(waiting == .notSent || capabilities.isDisjoint(with: [.allowsRenaming, .allowsReparenting]))
        }

        @Test(arguments: [Waiting.notSent, .refused, .interrupted], ["Folder/Report.txt", "Folder"])
        func aWaitingEditStaysInTheTrashAndReachesTheServerWhenTakenOut(waiting: Waiting, deleted: String) async throws {
            let isFolderGone = deleted == "Folder"
            let fixture = try await fixture(waiting, deleted: deleted)
            defer { fixture.finish() }
            let writes = fixture.writes

            #expect(try await isExcluded(fixture.sendEdit()))
            #expect(await fixture.delete(reportID) == nil)
            #expect(fixture.writes == writes)
            #expect(try fixture.manager.openFailures().totalCount == 0)

            let created = try await fixture.create("Report.txt", in: isFolderGone ? .rootContainer : .init(folderID))
            #expect(created.error == nil)
            #expect(fixture.server[isFolderGone ? "Report.txt" : "Folder/Report.txt"]?.contents == fixture.edit)
        }

        @Test(arguments: [Waiting.notSent, .refused, .interrupted])
        func aWaitingEditIsKeptWhenNothingIsProven(waiting: Waiting) async throws {
            let fixture = try await fixture(waiting, deleted: "Folder")
            defer { fixture.finish() }
            fixture.server.answer { ["SEARCH", "PUT"].contains($0.method) ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

            let error = try await fixture.sendEdit()

            #expect(error != nil)
            #expect(!isExcluded(error))
            #expect(try fixture.manager.openFailures().totalCount == 1)
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload == true)
        }

        /// macOS does not repeat this, in the Trash or taken out.
        @Test(arguments: [Waiting.unconfirmed, .abandoned, .abandonedButStored])
        func anUnconfirmedCopyStaysListed(waiting: Waiting) async throws {
            let fixture = try await fixture(waiting)
            defer { fixture.finish() }
            let writes = fixture.writes

            for parent in [NSFileProviderItemIdentifier.trashContainer, .init(folderID)] {
                #expect(try await (fixture.sendEdit(in: parent) as? NSFileProviderError)?.code == .cannotSynchronize)
                #expect(try fixture.manager.openFailures().totalCount == 1)
                #expect(try !fixture.manager.excludedFromSyncMarkerExists(ocId: reportID))
            }
            #expect(fixture.writes == writes)
        }

        /// The item was looked up before an earlier attempt recorded that the server may have the copy.
        @Test(arguments: [false, true])
        func whatAnEarlierAttemptRecordedMeanwhileCounts(isInConflict: Bool) async throws {
            let fixture = try await fixture(.unconfirmed)
            defer { fixture.finish() }
            var earlierRow = try #require(fixture.manager.itemMetadata(ocId: reportID))
            earlierRow.session = nil
            let account = fixture.server.account
            let item = Item(metadata: earlierRow, parentItemIdentifier: .init(folderID), account: account, remoteInterface: fixture.server.kit, dbManager: fixture.manager)
            let target = ItemTemplate(reportID, "Report.txt", in: .trashContainer, contentType: .plainText)

            let error = try await fixture.withEdit { url in
                if isInConflict {
                    await item.keepEditAsConflictCopy(
                        contents: url, itemTarget: target, domain: nil, progress: Progress(), dbManager: fixture.manager, appProxy: nil, locateItem: fixture.provider.locateItem
                    ).1
                } else {
                    await item.modify(
                        itemTarget: target, changedFields: [.contents, .parentItemIdentifier], contents: url, dbManager: fixture.manager, locateItem: fixture.provider.locateItem
                    ).1
                }
            }

            #expect(!isExcluded(error))
            #expect(try !fixture.manager.excludedFromSyncMarkerExists(ocId: reportID))
        }

        /// The copy is only trashed once macOS asks for that by its own identifier, with the version that was proven.
        @Test(arguments: [Waiting.accepted, .acceptedEarlierEdit])
        func anAcceptedCopyIsProvenBeforeItIsTrashed(waiting: Waiting) async throws {
            let fixture = try await fixture(waiting)
            defer { fixture.finish() }

            let uploaded = try await fixture.withEdit { await fixture.trash(reportID, contents: $0, version: "v1") }
            #expect(uploaded.error == nil)
            #expect(uploaded.identifier == Self.copyID)
            #expect(uploaded.pending == .parentItemIdentifier)
            #expect(fixture.file?.contents == fixture.edit)
            #expect(fixture.server.requests(method: "DELETE").count == 1, "Only the original was deleted, by somebody else.")

            #expect(try await fixture.trash(Self.copyID, contents: nil, version: #require(uploaded.version)).error == nil)
            #expect(fixture.file == nil)
            #expect(try fixture.manager.openFailures().totalCount == 0)

            let restoreError: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
                _ = fixture.provider.modifyItem(
                    ItemTemplate(Self.copyID, "Report.txt", in: .init(folderID), contentType: .plainText),
                    baseVersion: .init(), changedFields: .parentItemIdentifier, contents: nil, request: NSFileProviderRequest()
                ) { answer($3) }
            }
            #expect(restoreError == nil)
            #expect(fixture.file?.contents == fixture.edit)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// - Parameter number: 42 is the original, which came back with a change. 77 is another file with its name.
        @Test(arguments: [42, 77], [false, true])
        func theVersionOfSomebodyElseStays(number: Int, isListed: Bool) async throws {
            let fixture = try await fixture(.notSent)
            defer { fixture.finish() }
            fixture.server["Folder/Report.txt"] = .init(number: number, etag: "theirs", contents: Data("theirs".utf8))
            if isListed {
                try await fixture.recordItems()
            }

            let error = try await fixture.sendEdit()

            #expect(fixture.file?.contents == Data("theirs".utf8))
            #expect(isExcluded(error) == (number == 77))
            let isOnServer = fixture.server["Folder/Report (conflicted copy).txt"]?.contents == fixture.edit
            #expect(try isExcluded(error) || isOnServer || fixture.manager.openFailures().totalCount == 1)
        }
    }
}
