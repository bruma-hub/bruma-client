//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import NextcloudKit
import TestInterface
import Testing

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let subfolderID = UnknownItemFixture.identifier(44)
private let deepFileID = UnknownItemFixture.identifier(45)
private let writes: Set = ["PUT", "MKCOL", "MOVE", "DELETE", "POST"]

private func isNeverDownloaded(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .cannotSynchronize
        && ((error as NSError?)?.userInfo[NSUnderlyingErrorKey] as? CocoaError)?.code == .fileReadNoSuchFile
}

private func isRetried(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .serverUnreachable
}

/// A listing of the collection at `path` with one child for each set of properties.
private func listing(of path: String, children: [(name: String, properties: String)]) -> DAVServerMock.Reply {
    let root = path.hasSuffix("/") ? String(path.dropLast()) : path
    let responses = ([(name: "", properties: "<oc:id>41</oc:id><oc:fileid>41</oc:fileid>")] + children).map { child in
        """
        <d:response><d:href>\(root)/\(child.name)</d:href><d:propstat><d:prop>\(child.properties)\
        <d:resourcetype>\(child.name.isEmpty ? "<d:collection/>" : "")</d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
    }
    let body = #"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">\#(responses.joined())</d:multistatus>"#
    return DAVServerMock.Reply(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(body.utf8))
}

private extension UnknownItemFixture {
    /// A folder with a file and a subfolder, of which this Mac has listed only what `listed` names.
    static func withTrashedFolder(listed: [String] = [""], trashFails: Bool = false) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: true)
        fixture.server.setListsTrash()
        // The trash lists the size of a folder, and an empty one could be created again.
        fixture.server["Folder"] = .init(number: 41, directory: true, etag: "folder-1", contents: Data("size".utf8))
        fixture.server["Folder/Sub"] = .init(number: 44, directory: true, etag: "sub-1")
        fixture.server["Folder/Sub/Deep.txt"] = .init(number: 45, etag: "d", contents: Data("deep".utf8))
        for path in listed {
            let listing = await Enumerator.readServerUrl(
                fixture.server.account.davFilesUrl + path, account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock()
            )
            try #require(listing.error == nil)
        }
        if trashFails {
            fixture.server.answer { $0.path.contains("/trashbin/") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        }
        let error = await fixture.trashFolder()
        try #require((error != nil) == trashFails)
        try #require(fixture.manager.itemMetadata(ocId: folderID)?.isTrashed == true)
        fixture.server.answer(with: nil)
        fixture.server.forgetRequests()
        return fixture
    }

    func trashFolder() async -> (any Error)? {
        await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(folderID, "Folder", in: .trashContainer, contentType: .folder),
                baseVersion: .init(contentVersion: Data("folder-1".utf8), metadataVersion: Data()),
                changedFields: [.parentItemIdentifier], contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    func restoreFolder() async -> (any Error)? {
        await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(folderID, "Folder", in: .rootContainer, contentType: .folder),
                baseVersion: .init(), changedFields: [.parentItemIdentifier], contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    func contents(of identifier: String) async -> (contents: Data?, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.fetchContents(for: .init(identifier), version: nil, request: NSFileProviderRequest()) { url, _, error in
                answer((url.flatMap { try? Data(contentsOf: $0) }, error))
                if let url { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    func downloadedFolder() async -> (files: [Data?], error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.fetchContents(for: .init(folderID), version: nil, request: NSFileProviderRequest()) { url, _, error in
                answer((["Report.txt", "Sub/Deep.txt"].map { name in url.flatMap { try? Data(contentsOf: $0.appending(path: name)) } }, error))
                if let url { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    func readFailedFoldersAgain() async throws {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: server.account, remoteInterface: server.kit, dbManager: manager, scanLimits: .untimed, log: FileProviderLogMock()
        )
        defer { enumerator.invalidate() }
        await enumerator.readFailedFoldersAgain(until: .now + .seconds(60))
    }

    func failureKinds() throws -> [SyncFailureKind] {
        try manager.openFailures().failures.filter { $0.itemIdentifier == folderID }.map(\.kind)
    }

    /// macOS opens the folder and asks for every page.
    func open(_ identifier: String = folderID, pageSize: Int = 1000) async throws -> [NSFileProviderItem] {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .init(identifier), account: server.account, remoteInterface: server.kit, dbManager: manager, pageSize: pageSize, log: FileProviderLogMock()
        )
        defer { enumerator.invalidate() }
        let observer = MockEnumerationObserver(enumerator: enumerator)
        try await observer.enumerateItems()
        if let error = observer.error { throw error }
        return observer.items
    }

    func rows(below identifier: String = folderID) throws -> [SendableItemMetadata] {
        try manager.childItems(directoryMetadata: #require(manager.itemMetadata(ocId: identifier))).sorted { $0.ocId < $1.ocId }
    }
}

extension BlockSyncTests {
    @Suite("Folders in the Trash")
    struct TrashedFolderTests {
        @Test(arguments: [1000, 1])
        func aFolderNeverDownloadedIsListed(pageSize: Int) async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }

            let items = try await fixture.open(pageSize: pageSize)

            #expect(items.map(\.itemIdentifier.rawValue).sorted() == [reportID, subfolderID])
            #expect(items.allSatisfy { $0.parentItemIdentifier.rawValue == folderID })
            #expect(try fixture.rows().map(\.ocId) == [reportID, subfolderID])
            #expect(try fixture.rows().allSatisfy { $0.isTrashed && !$0.downloaded && $0.fileProviderContentVersion?.hasPrefix("trash-") == true })
            #expect(try await fixture.open(subfolderID, pageSize: pageSize).map(\.itemIdentifier.rawValue) == [deepFileID])
            #expect(fixture.server.requests.allSatisfy { !writes.contains($0.method) })
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// The listing for changes would otherwise store the items under their file IDs.
        @Test func theChangesOfATrashedFolderAreItsNewItems() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }

            let changes = try await fixture.listFolder(changes: true)

            #expect(changes.sorted() == [reportID, subfolderID])
            #expect(try fixture.rows().map(\.ocId) == [reportID, subfolderID])
            #expect(fixture.manager.itemMetadata(ocId: "41") == nil)
        }

        @Test func aKnownItemKeepsItsRow() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(listed: ["", "/Folder"])
            defer { fixture.finish() }
            fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
            let known = try #require(fixture.manager.itemMetadata(ocId: reportID))

            #expect(try await fixture.open().map(\.itemIdentifier.rawValue).sorted() == [reportID, subfolderID])
            #expect(try await fixture.listFolder(changes: true).isEmpty)

            #expect(fixture.manager.itemMetadata(ocId: reportID) == known)
            #expect(try fixture.rows().map(\.ocId) == [reportID, subfolderID])
        }

        @Test func anEditThatWaitsStays() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(listed: ["", "/Folder"])
            defer { fixture.finish() }
            let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            let attempt = try #require(try fixture.manager.uploads.beginContentUpload(ocId: reportID, destinationURL: row.remotePath(), baseVersion: Data("v1".utf8)))
            fixture.manager.uploads.recordUploadFailure(attempt, errorDescription: "", staleLockToken: nil, awaitingReconciliation: false)
            let waiting = try #require(fixture.manager.itemMetadata(ocId: reportID))
            try #require(waiting.hasPendingUpload)

            #expect(try await fixture.open().map(\.itemIdentifier.rawValue).contains(reportID))

            #expect(fixture.manager.itemMetadata(ocId: reportID) == waiting)
            #expect(fixture.server.requests.allSatisfy { !writes.contains($0.method) })
        }

        @Test func whatIsListedCanBeDownloaded() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }
            _ = try await fixture.open()

            #expect(await fixture.contents(of: reportID).contents == Data("server".utf8))
            #expect(await fixture.contents(of: subfolderID).error == nil)

            #expect(fixture.manager.itemMetadata(ocId: deepFileID)?.downloaded == true)
            #expect(fixture.server.requests.allSatisfy { !writes.contains($0.method) })
        }

        @Test func aRestoredFolderHasTheSameItems() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }
            _ = try await fixture.open()
            _ = try await fixture.open(subfolderID)

            #expect(await fixture.restoreFolder() == nil)
            _ = try await fixture.open()
            _ = try await fixture.open(subfolderID)

            #expect(try fixture.rows().map(\.ocId) == [reportID, subfolderID, deepFileID])
            #expect(try fixture.rows().allSatisfy { !$0.isTrashed && !$0.deleted })
            #expect(await fixture.contents(of: deepFileID).contents == Data("deep".utf8))
        }

        @Test func aFolderStoredUnderItsFormerNameIsFound() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(trashFails: true)
            defer { fixture.finish() }
            try #require(fixture.manager.itemMetadata(ocId: folderID)?.fileName == "Folder")

            #expect(try await fixture.open().map(\.itemIdentifier.rawValue).sorted() == [reportID, subfolderID])

            #expect(fixture.manager.itemMetadata(ocId: folderID)?.fileName.hasPrefix("Folder.d") == true)
        }

        /// What this Mac has of it can be the last copy, and a failure would stay for good.
        @Test func aFolderTheTrashNoLongerHasKeepsWhatIsStored() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(listed: ["", "/Folder"])
            defer { fixture.finish() }
            let stored = try fixture.rows()
            fixture.server.emptyTrash()

            let items = try await fixture.open()

            #expect(items.map(\.itemIdentifier.rawValue).sorted() == stored.map(\.ocId))
            #expect(try fixture.rows() == stored)
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted == false)
            #expect(try await fixture.listFolder(changes: true).isEmpty)
            #expect(fixture.server.requests.allSatisfy { !writes.contains($0.method) })
        }

        @Test func aLostFolderThatWasNeverListedIsNotShownAsEmpty() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }
            fixture.server.emptyTrash()

            let opened = await #expect(throws: (any Error).self) { _ = try await fixture.open() }
            let changes = await #expect(throws: (any Error).self) { _ = try await fixture.listFolder(changes: true) }

            #expect(isNeverDownloaded(opened))
            #expect(isNeverDownloaded(changes))
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.visitedDirectory == false)
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted == false)
            let restored = await fixture.restoreFolder()
            #expect(isNeverDownloaded(restored))
            #expect(fixture.server.requests.allSatisfy { !["PUT", "MKCOL"].contains($0.method) })
        }

        @Test(arguments: [[""], ["", "/Folder"]])
        func aTrashThatAnswersNotFoundProvesNothing(listed: [String]) async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(listed: listed)
            defer { fixture.finish() }
            let stored = try fixture.rows()
            fixture.server.answer { $0.path.contains("/trashbin/") ? DAVServerMock.davError(404, "NotFound") : nil }

            let opened = await #expect(throws: (any Error).self) { _ = try await fixture.open() }
            let changes = await #expect(throws: (any Error).self) { _ = try await fixture.listFolder(changes: true) }

            #expect(isRetried(opened))
            #expect(isRetried(changes))
            #expect(try fixture.rows() == stored)
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted == false)
        }

        @Test func aLostFolderIsNotReadAgainAfterItsFailure() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }
            fixture.server.emptyTrash()
            await #expect(throws: (any Error).self) { _ = try await fixture.listFolder() }
            try #require(try fixture.failureKinds() == [.neverDownloaded])
            fixture.server.forgetRequests()

            try await fixture.readFailedFoldersAgain()

            #expect(fixture.server.requests.allSatisfy { !$0.path.contains("/trash/Folder") })
            #expect(try fixture.failureKinds() == [.neverDownloaded])
        }

        /// Two entries with the folder's file ID, and one without any.
        @Test(arguments: [["<oc:fileid>41</oc:fileid>", "<oc:fileid>41</oc:fileid>"], [""]], [[""], ["", "/Folder"]])
        func aTrashListingThatDoesNotSayWhereTheFolderIsRenamesNothing(entries: [String], listed: [String]) async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(listed: listed, trashFails: true)
            defer { fixture.finish() }
            let stored = try fixture.rows()
            fixture.server.answer { request in
                guard request.path.hasSuffix("/trash") || request.path.hasSuffix("/trash/") else { return nil }
                return listing(of: request.path, children: entries.enumerated().map { ("Folder.d\($0.offset)", $0.element) })
            }

            let error = await #expect(throws: (any Error).self) { _ = try await fixture.open() }

            #expect(isRetried(error))
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.fileName == "Folder")
            #expect(try fixture.rows() == stored)
        }

        @Test func aFolderOpensOnceTheTrashListingIsUsableAgain() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(trashFails: true)
            defer { fixture.finish() }
            fixture.server.answer { request in
                guard request.path.hasSuffix("/trash") || request.path.hasSuffix("/trash/") else { return nil }
                return listing(of: request.path, children: [("Folder.d0", "")])
            }
            let error = await #expect(throws: (any Error).self) { _ = try await fixture.open() }
            #expect(isRetried(error))
            fixture.server.answer(with: nil)

            #expect(try await fixture.open().map(\.itemIdentifier.rawValue).sorted() == [reportID, subfolderID])
        }

        @Test func aTrashListingThatFailsAfterAMissingFolderIsTriedAgain() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }
            fixture.server.emptyTrash()
            fixture.server.answer { $0.path.hasSuffix("/trash") || $0.path.hasSuffix("/trash/") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

            let error = await #expect(throws: (any Error).self) { _ = try await fixture.open() }

            #expect(!isNeverDownloaded(error))
            #expect(fixture.server.requests.contains { $0.path.hasSuffix("/trash") || $0.path.hasSuffix("/trash/") })
            #expect(try fixture.rows().isEmpty)
        }

        @Test func aFolderBelowOneStoredUnderItsFormerNameIsFound() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(listed: ["", "/Folder"], trashFails: true)
            defer { fixture.finish() }

            #expect(try await fixture.open(subfolderID).map(\.itemIdentifier.rawValue) == [deepFileID])

            #expect(fixture.manager.itemMetadata(ocId: folderID)?.fileName.hasPrefix("Folder.d") == true)
        }

        @Test func aFolderDownloadUnderTheFormerNameHoldsEveryFile() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(trashFails: true)
            defer { fixture.finish() }

            let download = await fixture.downloadedFolder()

            #expect(download.error == nil)
            #expect(download.files == [Data("server".utf8), Data("deep".utf8)])
        }

        @Test func theEnumeratorOfARestoredFolderReadsNothing() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }
            let enumerator = try Enumerator(
                enumeratedItemIdentifier: .init(folderID), account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock()
            )
            defer { enumerator.invalidate() }
            #expect(await fixture.restoreFolder() == nil)
            fixture.server.forgetRequests()

            let observer = RecordingObserver()
            enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
            let error = await #expect(throws: (any Error).self) { _ = try await observer.identifiers() }

            #expect((error as? NSFileProviderError)?.code == .pageExpired)
            #expect(fixture.server.requests(method: "PROPFIND").isEmpty)
        }

        @Test func aFailedWriteIsNotTakenForAStaleRead() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }
            let folder = try #require(fixture.manager.itemMetadata(ocId: folderID))
            try await fixture.manager.database.writer.write { db in
                try db.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON itemMetadata BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }

            let read = await Enumerator.readServerUrl(
                folder.remotePath(), account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock()
            )

            #expect(read.error == .metadataDatabaseWriteFailed)
        }

        @Test func anItemWithoutAnIdentifierFailsTheListing() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder()
            defer { fixture.finish() }
            fixture.server.answer { request in
                guard request.method == "PROPFIND", request.path.contains("/trash/Folder.d") else { return nil }
                return listing(of: request.path, children: [("nameless.txt", "")])
            }

            let folder = try #require(fixture.manager.itemMetadata(ocId: folderID))
            let read = await Enumerator.readServerUrl(
                folder.remotePath(), account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock()
            )

            #expect(read.error == .invalidData)
            #expect(try fixture.rows().isEmpty)
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.visitedDirectory == false)
        }

        @Test func aTrashThatCannotBeReadChangesNothing() async throws {
            let fixture = try await UnknownItemFixture.withTrashedFolder(listed: ["", "/Folder"])
            defer { fixture.finish() }
            let stored = try fixture.rows()
            fixture.server.answer { $0.path.contains("/trashbin/") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

            await #expect(throws: (any Error).self) { _ = try await fixture.open() }

            #expect(try fixture.rows() == stored)
        }
    }
}
