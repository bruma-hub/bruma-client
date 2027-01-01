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

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let subfolderID = UnknownItemFixture.identifier(44)
private let deepFileID = UnknownItemFixture.identifier(45)
private let otherFolderID = UnknownItemFixture.identifier(46)
private let reportPath = "Folder/Report.txt"
private let theirs = Data("another version".utf8)

private extension UnknownItemFixture {
    /// macOS has the folder and the contents of its file, and the server lists its trash.
    static func withTrash() async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: true)
        fixture.server.setListsTrash()
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        return fixture
    }

    func moveToTrash(_ identifier: String = reportID, version: String = "v1") async -> (version: String?, error: (any Error)?) {
        let isFolder = identifier == folderID
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, isFolder ? "Folder" : "Report.txt", in: .trashContainer, contentType: isFolder ? .folder : .plainText),
                baseVersion: .init(contentVersion: Data(version.utf8), metadataVersion: Data()),
                changedFields: [.parentItemIdentifier], contents: nil, request: NSFileProviderRequest()
            ) { item, _, _, error in
                answer((item.flatMap { $0.itemVersion.map { String(decoding: $0.contentVersion, as: UTF8.self) } }, error))
            }
        }
    }

    func restore(_ identifier: String = folderID) async -> (any Error)? {
        let isFolder = identifier == folderID
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, isFolder ? "Folder" : "Report.txt", in: isFolder ? .rootContainer : .init(folderID), contentType: isFolder ? .folder : .plainText),
                baseVersion: .init(), changedFields: [.parentItemIdentifier], contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    func download(_ identifier: String = reportID) async -> (contents: Data?, version: String?, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.fetchContents(for: .init(identifier), version: nil, request: NSFileProviderRequest()) { url, item, error in
                let contents = url.flatMap { try? Data(contentsOf: $0) }
                if let url { try? FileManager.default.removeItem(at: url) }
                answer((contents, item.flatMap { $0.itemVersion.map { String(decoding: $0.contentVersion, as: UTF8.self) } }, error))
            }
        }
    }

    /// Reads the file once the change which asked for it has ended, as a download is refused until then.
    @discardableResult func read(_ identifier: NSFileProviderItemIdentifier) async -> (any Error)? {
        #expect(await (try? waitForCondition { !manager.transfers.hasActiveItemModification(ocId: identifier.rawValue) }) == true)
        return await download(identifier.rawValue).error
    }

    func list(_ path: String) async throws {
        let listing = await Enumerator.readServerUrl(
            server.account.davFilesUrl + path, account: server.account, remoteInterface: server.kit, dbManager: manager, log: FileProviderLogMock()
        )
        try #require(listing.error == nil)
    }

    /// macOS asks what was deleted from the server's trash.
    func trashChanges() async throws -> Set<String> {
        let enumerator = try provider.enumerator(for: .trashContainer, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity))
        let changes = try await observer.identifiers()
        await MainActor.run {}
        return Set(changes)
    }

    /// macOS asks what changed on the server.
    func changes() async throws -> Set<String> {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity))
        let changes = try await observer.identifiers()
        await MainActor.run {}
        return Set(changes)
    }

    /// The parent macOS gets in each of the ways it can learn about the item.
    func reportedParents(of identifier: String, name: String, contentType: UTType) async throws -> [String: NSFileProviderItemIdentifier?] {
        let lookedUp = await Self.waitForAnswer { answer in
            _ = provider.item(for: .init(identifier), request: NSFileProviderRequest()) { item, _ in answer(item?.parentItemIdentifier) }
        }
        let stored = try #require(manager.itemMetadata(ocId: identifier))
        let parent = try #require(manager.parentItemIdentifierFromMetadata(stored))
        let opened = await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, name, in: parent, contentType: contentType),
                baseVersion: .init(), changedFields: [.lastUsedDate], contents: nil, request: NSFileProviderRequest()
            ) { item, _, _, _ in answer(item?.parentItemIdentifier) }
        }
        let listed = try await [stored].toFileProviderItems(account: server.account, remoteInterface: server.kit, dbManager: manager, log: FileProviderLogMock())
        return ["looked up": lookedUp, "opened": opened, "listed": listed.first?.parentItemIdentifier]
    }

    /// macOS takes the item out of the Trash, with contents if the engine asked for them or they were edited.
    func putBack(
        _ identifier: String, _ name: String, in parent: NSFileProviderItemIdentifier, contentType: UTType = .plainText, version: String = "v1", contents: Data? = nil,
        modifiedAt: Date? = nil
    ) async -> (identifier: String?, name: String?, parent: String?, error: (any Error)?) {
        await change(
            identifier, to: name, in: parent, contentType: contentType, fields: contents == nil ? .parentItemIdentifier : [.contents, .parentItemIdentifier],
            version: Data(version.utf8), contents: contents, modifiedAt: modifiedAt
        )
    }

    /// The server deleted what the user has in the Trash of this Mac.
    static func withEmptiedTrash(_ trashed: String) async throws -> UnknownItemFixture {
        let fixture = try await withTrashAndSubfolder()
        try #require(await fixture.moveToTrash(trashed, version: trashed == folderID ? "folder-1" : "v1").error == nil)
        fixture.server.emptyTrash()
        return fixture
    }

    func waitForContentsReads() async throws {
        #expect(try await waitForCondition { !provider.contentsReads.withLock { $0.values.contains { $0 != .finished } } })
    }

    var createdOnServer: [String] {
        server.requests.filter { ["PUT", "MKCOL"].contains($0.method) }.map { ($0.path as NSString).lastPathComponent }
    }

    /// Where the user has the folder, whatever the server and the database say.
    func placeFolderOnThisMac(at path: String) {
        provider.locateItem = { identifier in
            guard identifier.rawValue == folderID else { throw NSFileProviderError(.noSuchItem) }
            return URL(filePath: "/CloudStorage/Test").appending(path: path)
        }
    }

    func change(
        _ identifier: String, to name: String, in parent: NSFileProviderItemIdentifier, contentType: UTType, fields: NSFileProviderItemFields,
        version: Data = Data(), contents: Data? = nil, modifiedAt: Date? = nil, options: NSFileProviderModifyItemOptions = []
    ) async -> (identifier: String?, name: String?, parent: String?, error: (any Error)?) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        if let contents, (try? contents.write(to: url)) == nil {
            return (nil, nil, nil, CocoaError(.fileWriteUnknown))
        }
        if let modifiedAt {
            try? FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, name, in: parent, contentType: contentType),
                baseVersion: .init(contentVersion: version, metadataVersion: Data()), changedFields: fields,
                contents: contents == nil ? nil : url, options: options, request: NSFileProviderRequest()
            ) { item, _, _, error in answer((item?.itemIdentifier.rawValue, item?.filename, item?.parentItemIdentifier.rawValue, error)) }
        }
    }

    /// Move the file or its folder to the Trash, where macOS shows it from then on.
    func trashEditedFile(with trashed: String) async throws -> (version: String, parent: NSFileProviderItemIdentifier) {
        try #require(await moveToTrash(trashed, version: trashed == folderID ? "folder-1" : "v1").error == nil)
        provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/.Trash/Item") }
        return try (#require(await download().version), trashed == folderID ? .init(folderID) : .trashContainer)
    }

    func editReport(version: String, in parent: NSFileProviderItemIdentifier, fields: NSFileProviderItemFields = .contents) async -> (any Error)? {
        await change(reportID, to: "Report.txt", in: parent, contentType: .plainText, fields: fields, version: Data(version.utf8), contents: edit).error
    }

    /// An upload recorded for an edit which the server refuses in its trash.
    func leaveReportWaitingForUpload(awaitingListing: Bool = false) throws {
        let row = try #require(manager.itemMetadata(ocId: reportID))
        let attempt = try #require(try manager.uploads.beginContentUpload(ocId: reportID, destinationURL: row.remotePath(), baseVersion: Data("v1".utf8)))
        manager.uploads.recordUploadFailure(attempt, errorDescription: "", staleLockToken: nil, awaitingReconciliation: awaitingListing)
        try #require(manager.itemMetadata(ocId: reportID)?.hasPendingUpload == true)
    }

    /// The folder holds a file, and a folder with another file.
    static func withTrashAndSubfolder() async throws -> UnknownItemFixture {
        let fixture = try await withTrash()
        fixture.server["Folder/Sub"] = .init(number: 44, directory: true, etag: "sub-1")
        fixture.server["Folder/Sub/Deep.txt"] = .init(number: 45, etag: "d")
        try await fixture.recordItems()
        try fixture.materialize(subfolderID)
        _ = try await fixture.changes()
        try #require(fixture.manager.itemMetadata(ocId: deepFileID) != nil)
        return fixture
    }

    /// The item is put back into a folder, and neither the server nor this Mac has its contents.
    func loseOnPuttingBack(_ identifier: String, _ name: String, in parent: NSFileProviderItemIdentifier, version: String = "v1") async throws {
        provider.requestContents = { _ in throw CocoaError(.ubiquitousFileUnavailable) }
        provider.readContents = { [self] identifier in await read(identifier) }
        for _ in 1 ... 2 {
            try #require(await putBack(identifier, name, in: parent, version: version).error != nil)
            try await waitForContentsReads()
        }
        try #require(try failureKinds(of: identifier) == [.neverDownloaded])
    }

    func failureKinds(of identifier: String) throws -> [SyncFailureKind] {
        try manager.openFailures().failures.filter { $0.itemIdentifier == identifier }.map(\.kind)
    }

    /// An item macOS has no contents of, in the Trash or in the folder there.
    func createWithoutContents(
        _ name: String, in parent: NSFileProviderItemIdentifier, contentType: UTType? = .plainText, options: NSFileProviderCreateItemOptions
    ) async throws -> (answer: (identifier: String?, error: (any Error)?), writes: [DAVServerMock.Request]) {
        provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.part"], log: FileProviderLogMock())
        try #require(await moveToTrash(folderID, version: "folder-1").error == nil)
        let requests = server.requests.count
        let answer = try await create(name, in: parent, contentType: contentType, withoutContents: true, options: options)
        return (answer, server.requests.dropFirst(requests).filter { ["PUT", "MKCOL", "DELETE", "MOVE"].contains($0.method) })
    }

    func create(
        _ name: String, in parent: NSFileProviderItemIdentifier, contentType: UTType? = .plainText, withoutContents: Bool = false, options: NSFileProviderCreateItemOptions = []
    ) async throws -> (identifier: String?, error: (any Error)?) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: contentType.map { ItemTemplate("__fp/fs/docID(1)", name, in: parent, contentType: $0) } ?? UntypedItemTemplate(name, in: parent), fields: [.contents, .filename],
                contents: contentType == .folder || withoutContents ? nil : url, options: options, request: NSFileProviderRequest()
            ) { item, _, _, error in answer((item?.itemIdentifier.rawValue, error)) }
        }
    }
}

private final class UntypedItemTemplate: NSObject, NSFileProviderItem {
    let itemIdentifier = NSFileProviderItemIdentifier("__fp/fs/docID(1)")
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String

    init(_ filename: String, in parent: NSFileProviderItemIdentifier) {
        self.filename = filename
        parentItemIdentifier = parent
    }
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    // MARK: - Synced files

    /// With another version macOS would download the file again.
    @Test func aFileMovedToTheTrashKeepsItsVersion() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }

        let answer = await fixture.moveToTrash()

        #expect(answer.error == nil)
        #expect(answer.version == "v1")
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.isTrashed == true)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.downloaded == true)
    }

    @Test(arguments: [reportID, folderID])
    func aFileInTheTrashCanBeDownloaded(trashed: String) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let version = trashed == folderID ? "folder-1" : "v1"
        #expect(await fixture.moveToTrash(trashed, version: version).error == nil)
        let listed = fixture.manager.itemMetadata(ocId: reportID).map { $0.fileProviderContentVersion ?? $0.etag }

        let download = await fixture.download()

        #expect(download.error == nil)
        #expect(download.contents == Data("server".utf8))
        #expect(download.version == listed, "Otherwise macOS would download it again.")
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The server has no ID for a file of its own until a listing.
    @Test func aFileUploadedJustNowCanBeDownloadedFromTheTrash() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let created = try #require(try await fixture.create("New.txt", in: .init(folderID)).identifier)
        let version = try #require(fixture.server["Folder/New.txt"]?.etag)

        let answer = await fixture.moveToTrash(created, version: version)

        #expect(answer.error == nil)
        #expect(answer.version == version)
        #expect(await fixture.download(created).contents == fixture.edit)
    }

    /// macOS knows a version the database does not have.
    @Test func anotherVersionInTheTrashIsNotTakenForTheKnownOne() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server[reportPath]?.etag = "v2"
        fixture.server[reportPath]?.contents = theirs

        let answer = await fixture.moveToTrash(version: "v2")

        #expect(answer.error == nil)
        #expect(answer.version != "v1")
        #expect(answer.version?.isEmpty == false)
        let download = await fixture.download()
        #expect(download.contents == theirs)
        #expect(download.version == answer.version)
    }

    /// The database can lag behind the version of the folder macOS deletes.
    @Test func anotherVersionInATrashedFolderIsNotTakenForTheKnownOne() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server[reportPath]?.etag = "v2"
        fixture.server[reportPath]?.contents = theirs

        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        let download = await fixture.download()
        #expect(download.contents == theirs)
        #expect(download.version != "v1")
        #expect(download.version?.isEmpty == false)
    }

    enum KnownBefore: CaseIterable {
        /// The last search found nothing newer.
        case reconciled
        case listed
        /// Neither a search nor macOS has the version the folder got with the upload.
        case editedHere
    }

    /// With another version macOS drops the contents, and nobody has them once the server's trash is emptied.
    @Test(arguments: KnownBefore.allCases)
    func contentsInATrashedFolderKeepTheirVersion(known: KnownBefore) async throws {
        let fixture = try await UnknownItemFixture.withTrashAndSubfolder()
        defer { fixture.finish() }
        fixture.manager.setMaterializationStates([(ocId: deepFileID, downloaded: true, visitedDirectory: nil)])
        switch known {
            case .reconciled: break
            case .listed: fixture.manager.forgetScannedRemoteStates(ocIds: [folderID, subfolderID])
            case .editedHere:
                let listed = [folderID, reportID, subfolderID, deepFileID].compactMap(fixture.manager.itemMetadata(ocId:))
                #expect(fixture.manager.markReported(listed))
                #expect(await fixture.editReport(version: "v1", in: .init(folderID)) == nil)
                fixture.server["Folder"]?.etag = "folder-2"
        }
        func versions() -> [String] {
            [reportID, deepFileID].compactMap(fixture.manager.itemMetadata(ocId:)).map { $0.fileProviderContentVersion ?? $0.etag }
        }
        let before = versions()

        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        #expect(fixture.manager.itemMetadata(ocId: deepFileID)?.isTrashed == true)
        #expect(versions() == before)

        #expect(await fixture.restore() == nil)
        _ = try await fixture.changes()
        #expect(versions() == before)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.permissions == "RGDNVW")
        #expect(await fixture.editReport(version: before[0], in: .init(folderID)) == nil)
        #expect(fixture.file?.contents == fixture.edit)
    }

    /// Neither an error nor the number of folders says that the contents changed. The move is not repeated for them either.
    @Test(arguments: [503, 403, 404])
    func contentsThatCannotBeComparedKeepTheirVersion(status: Int) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "PROPFIND" && $0.headers["Depth"] == "1" && $0.path.hasSuffix("/Folder") ? DAVServerMock.davError(status, "Error") : nil }

        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        #expect(fixture.manager.itemMetadata(ocId: reportID)?.isTrashed == true)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.fileProviderContentVersion == "v1")
    }

    @Test func contentsInMoreFoldersThanAreListedKeepTheirVersion() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let numbers = 100 ..< 200
        for number in numbers {
            fixture.server["Folder/\(number)"] = .init(number: number, directory: true, etag: "sub-1")
            fixture.server["Folder/\(number)/File.txt"] = .init(number: number + 1000, etag: "file-1")
        }
        try await fixture.recordItems()
        for number in numbers {
            try await fixture.list("/Folder/\(number)")
            try fixture.materialize(UnknownItemFixture.identifier(number))
        }
        let readsBefore = fixture.server.requests(method: "PROPFIND").count

        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        let versions = numbers.compactMap { fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier($0 + 1000)) }.filter(\.isTrashed).map(\.fileProviderContentVersion)
        #expect(versions == Array(repeating: "file-1", count: numbers.count))
        #expect(fixture.server.requests(method: "PROPFIND").count - readsBefore < 70)
    }

    /// The folder between holds no file itself.
    @Test func aChangeDeepInATrashedFolderIsFound() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server["Folder/Sub"] = .init(number: 44, directory: true, etag: "sub-1")
        fixture.server["Folder/Sub/Inner"] = .init(number: 46, directory: true, etag: "inner-1")
        fixture.server["Folder/Sub/Inner/Deep.txt"] = .init(number: 45, etag: "d")
        for path in ["/Folder", "/Folder/Sub", "/Folder/Sub/Inner"] {
            try await fixture.list(path)
        }
        fixture.server["Folder/Sub/Inner/Deep.txt"]?.etag = "d2"
        fixture.server["Folder/Sub/Inner/Deep.txt"]?.contents = theirs

        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        #expect(fixture.manager.itemMetadata(ocId: deepFileID)?.fileProviderContentVersion?.hasPrefix("trash-") == true)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.fileProviderContentVersion == "v1")
    }

    /// The version kept without a comparison can be an old one. The ETag tells after the restore.
    @Test func anUnnoticedChangeInATrashedFolderIsFoundAfterTheRestore() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server[reportPath]?.etag = "v2"
        fixture.server[reportPath]?.contents = theirs
        fixture.server.answer { $0.method == "PROPFIND" && $0.headers["Depth"] == "1" && $0.path.hasSuffix("/Folder") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.fileProviderContentVersion == "v1")
        fixture.server.answer(with: nil)

        #expect(await fixture.restore() == nil)
        #expect(await fixture.editReport(version: "v1", in: .init(folderID)) != nil, "Before the engine knows of the change.")
        #expect(fixture.file?.contents == theirs)
        _ = try await fixture.changes()

        let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
        #expect(row.contentVersion == "v2")
        #expect(fixture.file?.contents == theirs)
    }

    /// Neither way needs a listing: the check of the deletion compares everything itself, or refuses it.
    @Test(arguments: [false, true])
    func aFolderInAnotherVersionIsComparedOnlyOnce(isRefused: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let listed = [folderID, reportID].compactMap(fixture.manager.itemMetadata(ocId:))
        #expect(fixture.manager.markReported(listed))
        fixture.server["Folder"]?.etag = "folder-2"
        if isRefused {
            fixture.server["Folder/New.txt"] = .init(number: 50, etag: "n")
        }
        let readsBefore = fixture.server.requests(method: "PROPFIND").count

        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        let listings = fixture.server.requests(method: "PROPFIND").dropFirst(readsBefore).filter { $0.headers["Depth"] == "1" && $0.path.contains("/files/") }
        #expect(listings.count == 1)
        #expect((fixture.server["Folder"] != nil) == isRefused)
        #expect(isRefused || fixture.manager.itemMetadata(ocId: reportID)?.fileProviderContentVersion == "v1")
    }

    @Test func aPageIsNotTakenForAFileInTheTrash() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        #expect(await fixture.moveToTrash().error == nil)
        fixture.server.answer { $0.method == "GET" && $0.path.contains("/trashbin/") ? .page(200) : nil }

        let download = await fixture.download()

        #expect(download.contents == nil)
        #expect(download.error != nil)
        #expect((download.error as? NSFileProviderError)?.code != .noSuchItem)
    }

    /// The first answer was lost, so the database has the name from before.
    @Test func aFileWhoseNameInTheTrashIsUnknownIsFound() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server.answer { $0.path.contains("/trashbin/") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(await fixture.moveToTrash().error != nil)
        #expect(await (fixture.download().error as? NSFileProviderError)?.code != .noSuchItem)
        fixture.server.answer(with: nil)
        #expect(await fixture.moveToTrash().error == nil)

        #expect(await fixture.download().contents == Data("server".utf8))
        fixture.server.emptyTrash()
        #expect(await (fixture.download().error as? NSFileProviderError)?.code == .noSuchItem)
    }

    /// The server deletes old items from its trash by itself, and the contents here can be the last ones. The database cannot tell: moving a folder to the Trash clears what it knows about its files.
    @Test(arguments: [reportID, folderID], [false, true])
    func nothingIsDeletedWithTheServersTrash(trashed: String, isOnThisMac: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        #expect(await fixture.moveToTrash(trashed, version: trashed == folderID ? "folder-1" : "v1").error == nil)
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: isOnThisMac, visitedDirectory: nil), (ocId: folderID, downloaded: nil, visitedDirectory: isOnThisMac)])
        fixture.server.emptyTrash()

        #expect(try await fixture.trashChanges().isEmpty)

        #expect(fixture.manager.itemMetadata(ocId: trashed)?.deleted == false)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.deleted == false)
    }

    /// The listing after the deletion failed, so the database has no file ID yet.
    @Test func aFileUploadedJustNowIsNotMissingInTheTrash() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let created = try #require(try await fixture.create("New.txt", in: .init(folderID)).identifier)
        let version = try #require(fixture.server["Folder/New.txt"]?.etag)
        fixture.server.answer { $0.path.contains("/trashbin/") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(await fixture.moveToTrash(created, version: version).error != nil)
        fixture.server.answer(with: nil)

        #expect(try await fixture.trashChanges().isEmpty)
        #expect(await fixture.download(created).contents == fixture.edit)
    }

    // MARK: - Folders

    /// This Mac had not listed the colleague's file yet when the user trashed the folder.
    @Test(arguments: [true, false])
    func aTrashedFolderIsPurgedAsEmptyOnlyIfItIs(holdsUnknownFile: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        try fixture.materialize(folderID)
        #expect(await fixture.delete() == nil)
        if holdsUnknownFile {
            fixture.server["Folder/New.txt"] = .init(number: 47, etag: "n")
        }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        let deletions = fixture.server.requests(method: "DELETE").count

        let error = await fixture.delete(folderID, options: [])

        #expect((error as? NSFileProviderError)?.code == (holdsUnknownFile ? .directoryNotEmpty : nil))
        #expect((error == nil) != holdsUnknownFile)
        #expect(fixture.server.requests(method: "DELETE").count == deletions + (holdsUnknownFile ? 0 : 1))
    }

    @Test func aTrashedFolderIsNotTakenForEmptyWithoutAListing() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        try fixture.materialize(folderID)
        #expect(await fixture.delete() == nil)
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        let deletions = fixture.server.requests(method: "DELETE").count
        fixture.server.answer { $0.method == "PROPFIND" && $0.path.contains("/trash/Folder") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

        let error = await fixture.delete(folderID, options: [])

        #expect((error as? CocoaError)?.code == .fileWriteUnknown || (error as? NSFileProviderError)?.code == .serverUnreachable)
        #expect(fixture.server.requests(method: "DELETE").count == deletions)
    }

    /// macOS moves an item to the parent it gets, and renames it when that has another item of the same name.
    @Test func whatIsInATrashedFolderStaysInItsFolder() async throws {
        let fixture = try await UnknownItemFixture.withTrashAndSubfolder()
        defer { fixture.finish() }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        for (identifier, name, contentType, parent) in [
            (folderID, "Folder", UTType.folder, NSFileProviderItemIdentifier.trashContainer),
            (reportID, "Report.txt", .plainText, .init(folderID)),
            (subfolderID, "Sub", .folder, .init(folderID)),
            (deepFileID, "Deep.txt", .plainText, .init(subfolderID))
        ] {
            let parents = try await fixture.reportedParents(of: identifier, name: name, contentType: contentType)
            #expect(parents == ["looked up": parent, "opened": parent, "listed": parent], "\(name)")
        }
    }

    /// macOS can have these directly in the Trash, with a new name when that was taken. Refused, the name would reach the server at the restore.
    @Test(arguments: [NSFileProviderItemFields.filename, [.filename, .parentItemIdentifier]], [NSFileProviderItemIdentifier.trashContainer, .init(folderID)])
    func aNewNameInsideTheTrashIsTakenBack(fields: NSFileProviderItemFields, parent: NSFileProviderItemIdentifier) async throws {
        let fixture = try await UnknownItemFixture.withTrashAndSubfolder()
        defer { fixture.finish() }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        fixture.placeFolderOnThisMac(at: ".Trash/Folder")

        let answer = await fixture.change(subfolderID, to: "Sub 2", in: parent, contentType: .folder, fields: fields)

        #expect(answer.error == nil)
        #expect(answer.name == "Sub")
        #expect(answer.parent == folderID)
        #expect(fixture.server.requests(method: "MOVE").isEmpty)
        #expect(await fixture.restore() == nil)
        #expect(fixture.server["Folder/Sub/Deep.txt"] != nil)
    }

    enum Restore: CaseIterable {
        case notSeenYet, running, refused, unread, afterRestart
    }

    /// The database has the folder in the Trash until its restore succeeded. Answered as done, the user's change would be reverted.
    @Test(arguments: Restore.allCases, [("Mine.txt", folderID), ("Report.txt", subfolderID)])
    func aChangeInAFolderTakenOutOfTheTrashIsRepeated(restore: Restore, target: (name: String, parent: String)) async throws {
        let original = try await UnknownItemFixture.withTrashAndSubfolder()
        defer { original.finish() }
        #expect(await original.moveToTrash(folderID, version: "folder-1").error == nil)
        original.placeFolderOnThisMac(at: "Folder")
        let fields: NSFileProviderItemFields = target.parent == folderID ? .filename : .parentItemIdentifier
        @Sendable func change(_ fixture: UnknownItemFixture) async -> (any Error)? {
            await fixture.change(reportID, to: target.name, in: .init(target.parent), contentType: .plainText, fields: fields).error
        }
        var fixture = original

        switch restore {
            case .notSeenYet:
                #expect(await change(fixture) != nil)
            case .running:
                let answers = OSAllocatedUnfairLock<[(any Error)?]>(initialState: [])
                fixture.server.run { request in
                    guard request.method == "MOVE", request.path.contains("/trashbin/"), answers.withLock({ $0.isEmpty }) else { return }
                    let error = await change(original)
                    answers.withLock { $0.append(error) }
                }
                #expect(await fixture.restore() == nil)
                fixture.server.run(beforeAnswer: nil)
                let answered = answers.withLock { $0 }
                #expect(try #require(answered.first) != nil)
            case .refused, .unread, .afterRestart:
                fixture.server.answer { [restore] in
                    let fails = restore == .unread ? $0.method == "PROPFIND" && $0.path.contains("/files/") : $0.method == "MOVE"
                    return fails ? DAVServerMock.davError(503, "ServiceUnavailable") : nil
                }
                #expect(await fixture.restore() != nil)
                if restore == .afterRestart {
                    fixture = try UnknownItemFixture(restarting: original)
                    fixture.placeFolderOnThisMac(at: "Folder")
                }
                #expect(await change(fixture) != nil)
                fixture.server.answer(with: nil)
        }
        defer { fixture.provider.invalidate() }

        // macOS repeats what failed.
        _ = try await fixture.changes()
        if restore != .running {
            #expect(await fixture.restore() == nil)
        }
        #expect(await change(fixture) == nil)
        #expect(fixture.server[(target.parent == folderID ? "Folder/" : "Folder/Sub/") + target.name]?.contents == Data("server".utf8))
        #expect(fixture.server[reportPath] == nil)
    }

    /// Taken back, the item would be deleted with the folder that is still in the Trash.
    @Test(arguments: [NSFileProviderItemFields.parentItemIdentifier, [.parentItemIdentifier, .contents]])
    func aMoveFromATrashedFolderIntoARestoredOneIsRepeated(fields: NSFileProviderItemFields) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server["Other"] = .init(number: 46, directory: true, etag: "other-1")
        try await fixture.recordItems()
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        #expect(await fixture.change(otherFolderID, to: "Other", in: .trashContainer, contentType: .folder, fields: .parentItemIdentifier, version: Data("other-1".utf8)).error == nil)
        fixture.provider.locateItem = { URL(filePath: "/CloudStorage/Test").appending(path: $0.rawValue == folderID ? ".Trash/Folder" : "Other") }
        func move() async -> (any Error)? {
            await fixture.change(
                reportID, to: "Report.txt", in: .init(otherFolderID), contentType: .plainText, fields: fields,
                contents: fields.contains(.contents) ? fixture.edit : nil
            ).error
        }

        #expect(await move() != nil)
        #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.temporary], "macOS repeats no other failure by itself.")

        #expect(await fixture.change(otherFolderID, to: "Other", in: .rootContainer, contentType: .folder, fields: .parentItemIdentifier).error == nil)
        #expect(fixture.server.requests(method: "MOVE").allSatisfy { !$0.path.hasSuffix("/Report.txt") })
        _ = await move()
        #expect(fixture.server.requests(method: "MOVE").last?.path.hasSuffix("/Report.txt") == true)
    }

    /// The database has the item in the first folder, so the restore of the second one signals nothing by itself.
    @Test func anEditMovedBetweenTrashedFoldersWaits() async throws {
        let fixture = try await UnknownItemFixture.withTrashAndSubfolder()
        defer { fixture.finish() }
        let (version, _) = try await fixture.trashEditedFile(with: folderID)

        #expect(await (fixture.editReport(version: version, in: .init(subfolderID), fields: [.contents, .parentItemIdentifier]) as? NSFileProviderError)?.code == .cannotSynchronize)
    }

    /// Whether the folder is still in the Trash cannot be told, so nothing may be dropped.
    @Test func aNewNameIsNotTakenBackWhenMacOSDoesNotSayWhereTheFolderIs() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        fixture.provider.locateItem = { _ in throw CocoaError(.fileReadUnknown) }

        #expect(await fixture.change(reportID, to: "Mine.txt", in: .init(folderID), contentType: .plainText, fields: .filename).error != nil)
    }

    /// Answered as done, macOS would drop the edit with the download. It repeats what failed.
    @Test func anEditInATrashedFolderIsNotTakenForUploaded() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        let version = try #require(await fixture.download().version)

        #expect(try await fixture.modify(baseVersion: Data(version.utf8)).error != nil)
        #expect(try await fixture.modify(baseVersion: Data(version.utf8)).error != nil)
        #expect(try fixture.manager.openFailures().totalCount == 1)
    }

    /// The server changes nothing in its trash. macOS keeps an edit that is refused, and drops one that is answered as done with the next download.
    @Test(arguments: [reportID, folderID], [NSFileProviderItemFields.contents, [.contents, .parentItemIdentifier], [.contents, .parentItemIdentifier, .filename]])
    func anEditInTheTrashIsRefusedBeforeItIsUploaded(trashed: String, fields: NSFileProviderItemFields) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let (version, parent) = try await fixture.trashEditedFile(with: trashed)

        for parent in Set([parent, .trashContainer]) {
            let requests = fixture.server.requests.count
            #expect(await (fixture.editReport(version: version, in: parent, fields: fields) as? NSFileProviderError)?.code == .cannotSynchronize)

            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.inTrash])
            #expect(!fixture.server.requests.dropFirst(requests).contains { ["PUT", "MOVE", "MKCOL"].contains($0.method) })
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.requiresSourceVerificationForMutation == false)
        }
    }

    @Test(arguments: [reportID, folderID], [false, true])
    func anEditInTheTrashIsUploadedAfterTheRestore(trashed: String, changedSince: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let (version, parent) = try await fixture.trashEditedFile(with: trashed)
        #expect(await fixture.editReport(version: version, in: parent) != nil)

        #expect(await fixture.restore(trashed) == nil)
        if changedSince {
            fixture.server[reportPath]?.etag = "v2"
            fixture.server[reportPath]?.contents = theirs
            fixture.server["Folder"]?.etag = "folder-2"
        }
        // macOS repeats what failed.
        var error = await fixture.editReport(version: version, in: .init(folderID))
        #expect((error != nil) == changedSince)
        if changedSince {
            _ = try await fixture.changes()
            error = await fixture.editReport(version: version, in: .init(folderID))
        }

        #expect(error == nil)
        #expect(fixture.file?.contents == (changedSince ? theirs : fixture.edit))
        #expect(fixture.server["Folder/Report (conflicted copy).txt"]?.contents == (changedSince ? fixture.edit : nil))
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The database has the folder in the Trash until its restore succeeded. macOS repeats this error at once, and the user no longer sees the file in the Trash.
    @Test func anEditInAFolderTakenOutOfTheTrashIsNotSaidToBeInTheTrash() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let (version, parent) = try await fixture.trashEditedFile(with: folderID)
        fixture.placeFolderOnThisMac(at: "Folder")

        #expect(await (fixture.editReport(version: version, in: parent) as? CocoaError)?.code == .fileWriteUnknown)
        #expect(fixture.server.requests(method: "PUT").isEmpty)
    }

    /// The server has the file in its folder again. macOS leaves it in the Trash until the edit is settled.
    @Test(arguments: [false, true])
    func anEditOfAFileRestoredElsewhereIsUploadedToItsFolder(changedSince: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        if changedSince {
            fixture.server[reportPath]?.etag = "v2"
            fixture.server[reportPath]?.contents = theirs
            fixture.server["Folder"]?.etag = "folder-2"
            #expect(await fixture.editReport(version: "v1", in: .trashContainer) != nil)
            _ = try await fixture.changes()
        }

        let answer = await fixture.change(
            reportID, to: "Report.txt", in: .trashContainer, contentType: .plainText, fields: .contents, version: Data("v1".utf8), contents: fixture.edit
        )

        #expect(answer.error == nil)
        #expect(answer.parent == folderID)
        #expect(fixture.file?.contents == (changedSince ? theirs : fixture.edit))
        #expect(fixture.server["Folder/Report (conflicted copy).txt"]?.contents == (changedSince ? fixture.edit : nil))
    }

    /// macOS sends both at once when they happened before it could sync the edit.
    @Test(arguments: [false, true])
    func anEditOfAFileThatIsThenTrashedReachesTheServerFirst(uploadFails: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server.answer { uploadFails && $0.method == "PUT" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

        let error = await fixture.editReport(version: "v1", in: .trashContainer, fields: [.contents, .parentItemIdentifier])

        #expect((error != nil) == uploadFails)
        #expect((fixture.file != nil) == uploadFails)
        if !uploadFails {
            #expect(await fixture.download().contents == fixture.edit)
        }
    }

    /// macOS waits for this before it repeats the edit. Restored elsewhere, a search finds the item, and the app asks for the failures after it.
    @Test(arguments: [false, true])
    func aRestoreHasMacOSRepeatTheEditsMadeInTheTrash(restoredElsewhere: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let signals = OSAllocatedUnfairLock(initialState: 0)
        let signalled = AsyncStream<Void>.makeStream()
        fixture.provider.repeatHeldChanges = {
            signals.withLock { $0 += 1 }
            signalled.continuation.yield()
        }
        let (version, parent) = try await fixture.trashEditedFile(with: folderID)
        #expect(await fixture.editReport(version: version, in: parent) != nil)
        await fixture.provider.repeatEditsTakenOutOfTrash()
        #expect(signals.withLock { $0 } == 0)

        if restoredElsewhere {
            fixture.manager.addItemMetadata(SendableItemMetadata(ocId: reportID, fileName: "Report.txt", account: fixture.server.account))
            fixture.provider.getOpenFailures(completionHandler: nil)
        } else {
            #expect(await fixture.restore() == nil)
        }
        // The signal follows the answer.
        _ = try await nextTestValue(from: signalled.stream)
        #expect(signals.withLock { $0 } == 1)
    }

    /// macOS leaves the file in the other folder while its edit waits, and of its restore only the folder reaches the server.
    @Test func anEditInAFolderTakenOutOfTheTrashIsRepeatedThoughTheServerHasItInTheTrash() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server["Other"] = .init(number: 46, directory: true, etag: "other-1")
        try await fixture.recordItems()
        let signalled = AsyncStream<Void>.makeStream()
        fixture.provider.repeatHeldChanges = { signalled.continuation.yield() }
        let (version, _) = try await fixture.trashEditedFile(with: reportID)
        #expect(await fixture.change(otherFolderID, to: "Other", in: .trashContainer, contentType: .folder, fields: .parentItemIdentifier, version: Data("other-1".utf8)).error == nil)
        func move() async -> (identifier: String?, name: String?, parent: String?, error: (any Error)?) {
            await fixture.change(
                reportID, to: "Report.txt", in: .init(otherFolderID), contentType: .plainText, fields: [.contents, .parentItemIdentifier], version: Data(version.utf8), contents: fixture.edit
            )
        }
        #expect(await move().error != nil)

        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/Other/Report.txt") }
        #expect(await fixture.change(otherFolderID, to: "Other", in: .rootContainer, contentType: .folder, fields: .parentItemIdentifier).error == nil)

        #expect(try await nextTestValue(from: signalled.stream) != nil)
        #expect(await move().error == nil)
        #expect(fixture.server["Other/Report.txt"]?.contents == fixture.edit)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// Each signal has macOS retry every item without permission too, and the app asks again whenever a failure changed.
    @Test func macOSIsToldOnceToRepeatAnEdit() async throws {
        let original = try await UnknownItemFixture.withTrash()
        defer { original.finish() }
        let signals = OSAllocatedUnfairLock(initialState: 0)
        original.provider.repeatHeldChanges = { signals.withLock { $0 += 1 } }
        let (version, parent) = try await original.trashEditedFile(with: folderID)
        #expect(await original.editReport(version: version, in: parent) != nil)
        original.manager.addItemMetadata(SendableItemMetadata(ocId: reportID, fileName: "Report.txt", account: original.server.account))

        await original.provider.repeatEditsTakenOutOfTrash()
        await original.provider.repeatEditsTakenOutOfTrash()
        #expect(signals.withLock { $0 } == 1)

        let restarted = try UnknownItemFixture(restarting: original)
        defer { restarted.provider.invalidate() }
        let succeeds = OSAllocatedUnfairLock(initialState: false)
        restarted.provider.repeatHeldChanges = {
            signals.withLock { $0 += 1 }
            guard succeeds.withLock({ $0 }) else { throw NSFileProviderError(.providerNotFound) }
        }
        await restarted.provider.repeatEditsTakenOutOfTrash()
        #expect(signals.withLock { $0 } == 2, "macOS can have missed the signal.")
        succeeds.withLock { $0 = true }
        await restarted.provider.repeatEditsTakenOutOfTrash()
        #expect(signals.withLock { $0 } == 3, "The last one did not reach macOS.")
        await restarted.provider.repeatEditsTakenOutOfTrash()
        #expect(signals.withLock { $0 } == 3)

        // The same item was put in the Trash, edited and restored again.
        try restarted.manager.record(.failed(.inTrash), to: SyncOperation(kind: .modify, item: .init(reportID)), at: Date(timeIntervalSinceNow: 1))
        await restarted.provider.repeatEditsTakenOutOfTrash()
        #expect(signals.withLock { $0 } == 4)
    }

    /// Answered as done, such an edit exists only on this Mac and macOS does not repeat it by itself.
    @Test(arguments: [true, false], [CocoaError(.ubiquitousFileUnavailable) as NSError, NSFileProviderError(.noSuchItem) as NSError])
    func anEditAnEarlierBuildLeftWaitingIsAskedForAgain(isDownloaded: Bool, otherwise: NSError) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        _ = try await fixture.trashEditedFile(with: folderID)
        try fixture.leaveReportWaitingForUpload()
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        fixture.provider.requestContents = { identifier in
            asked.withLock { $0.append(identifier.rawValue) }
            guard isDownloaded else { throw otherwise }
        }
        // Not there either, or the answer above would not tell.
        fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }

        await fixture.provider.requestEditsLeftWaiting()

        #expect(asked.withLock { $0 } == [reportID])
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload == isDownloaded, "Without contents on this Mac there is no edit to wait for.")
    }

    @Test func anEditMacOSRepeatsIsNotAskedFor() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(try await fixture.modify().error != nil)
        try #require(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload == true)
        fixture.provider.requestContents = { _ in Issue.record("macOS still has this edit.") }

        await fixture.provider.requestEditsLeftWaiting()
    }

    /// Nothing says which version such an edit is based on, and macOS wants to settle conflicts itself.
    @Test func anEditOfAnUnknownVersionThatIsThenTrashedOverwritesNothing() async throws {
        guard #available(macOS 26.0, *) else { return }
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }

        let error = await fixture.change(
            reportID, to: "Report.txt", in: .trashContainer, contentType: .plainText, fields: [.contents, .parentItemIdentifier],
            version: NSFileProviderItemVersion.beforeFirstSyncComponent, contents: fixture.edit, options: .failOnConflict
        ).error

        #expect((error as? NSFileProviderError)?.code == .localVersionConflictingWithServer)
        #expect(fixture.file?.contents == Data("server".utf8))
    }

    /// Such a row keeps the file locked after the restore, and the account on "syncing".
    @Test(arguments: [false, true])
    func aRefusedEditLeavesNoUploadOfAnEarlierBuildBehind(awaitingListing: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let (version, parent) = try await fixture.trashEditedFile(with: folderID)
        try fixture.leaveReportWaitingForUpload(awaitingListing: awaitingListing)

        #expect(await fixture.editReport(version: version, in: parent) != nil)

        #expect(fixture.manager.itemMetadata(ocId: reportID)?.requiresSourceVerificationForMutation == false)
        #expect(await fixture.restore() == nil)
        _ = try await fixture.changes()
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.permissions == "RGDNVW")
    }

    @Test(arguments: [reportID, folderID])
    func whatIsAlwaysKeptDownloadedStaysSoInTheTrashAndAfterARestore(trashed: String) async throws {
        let fixture = try await UnknownItemFixture.withTrashAndSubfolder()
        defer { fixture.finish() }
        let pinned = trashed == folderID ? [folderID, reportID, subfolderID, deepFileID] : [reportID]
        for identifier in pinned {
            _ = try fixture.manager.set(keepDownloaded: true, for: #require(fixture.manager.itemMetadata(ocId: identifier)))
        }
        func kept() -> [String] { pinned.filter { fixture.manager.itemMetadata(ocId: $0)?.keepDownloaded == true } }

        #expect(await fixture.moveToTrash(trashed, version: trashed == folderID ? "folder-1" : "v1").error == nil)
        #expect(kept() == pinned)

        #expect(await fixture.restore(trashed) == nil)
        _ = try await fixture.changes()
        #expect(kept() == pinned)
    }

    // MARK: - Permissions

    /// The trash allows only reading and deleting what is in a folder.
    @Test(arguments: [reportID, folderID], [false, true])
    func aRestoredItemHasThePermissionsOfTheServer(trashed: String, readFails: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server["Folder/Read only.txt"] = .init(number: 43, etag: "r", permissions: "RG")
        fixture.server["Folder/Sub"] = .init(number: 44, directory: true, etag: "sub-1")
        fixture.server["Folder/Sub/Deep.txt"] = .init(number: 45, etag: "d")
        fixture.server["Folder"]?.etag = "folder-2"
        try await fixture.recordItems()
        try fixture.materialize(UnknownItemFixture.identifier(44))
        _ = try await fixture.changes()
        let permissions = [41: "RGDNVWCK", 42: "RGDNVW", 43: "RG", 44: "RGDNVWCK", 45: "RGDNVW"]
        func known() -> [Int: String?] {
            permissions.keys.reduce(into: [:]) { $0[$1] = fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier($1))?.permissions }
        }
        try #require(known() == permissions)
        #expect(await fixture.moveToTrash(trashed, version: trashed == folderID ? "folder-2" : "v1").error == nil)

        if readFails {
            fixture.server.answer { $0.method == "PROPFIND" && $0.path.contains("/files/") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
            #expect(await fixture.restore(trashed) != nil)
            fixture.server.answer(with: nil)
        } else {
            #expect(await fixture.restore(trashed) == nil)
        }
        #expect(fixture.manager.itemMetadata(ocId: folderID)?.visitedDirectory == true, "Otherwise nobody would read it again until macOS says that it has the folder.")
        if trashed == reportID {
            // The server gives a new ETag only to the folder an item is restored to.
            fixture.server["Folder"]?.etag = "folder-3"
        }
        let changes = try await fixture.changes()

        #expect(known() == permissions)
        #expect(trashed == reportID || changes.isSuperset(of: [42, 43, 44, 45].map(UnknownItemFixture.identifier)))
        #expect(await fixture.restore(trashed) == nil, "macOS repeats what failed.")
        #expect(known() == permissions)
    }

    /// The search listed the folder before, and remembers what it listed only at its end.
    @Test(arguments: [false, true])
    func aSearchRunningWhileAFolderIsTrashedDoesNotKeepItLocked(restoredMeanwhile: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server["Other"] = .init(number: 46, directory: true, etag: "other-1")
        try await fixture.recordItems()
        try fixture.materialize(UnknownItemFixture.identifier(46))
        let trashError = OSAllocatedUnfairLock<(any Error)??>(initialState: nil)
        fixture.server.run { request in
            guard request.method == "PROPFIND", request.path.contains("/files/"), request.path.hasSuffix("/Other"), trashError.withLock({ $0 == nil }) else { return }
            let error = await fixture.moveToTrash(folderID, version: "folder-1").error
            trashError.withLock { $0 = .some(error) }
            if restoredMeanwhile {
                _ = await fixture.restore()
            }
        }
        // One listing at a time, so that the folder is done before the other one is listed.
        let search = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, domain: nil,
            scanLimits: WorkingSetScanLimits(listingBudget: .seconds(3600), resumeDelay: .zero, concurrentListings: 1), log: FileProviderLogMock()
        )
        defer { search.invalidate() }
        let observer = RecordingObserver()
        search.enumerateChanges(for: observer, from: Enumerator.syncAnchor(at: Date(), storeIdentity: fixture.manager.storeIdentity))
        _ = try await observer.identifiers()
        // That the changes were accepted is recorded after the hand-over on the main actor. Until then, asking from an anchor of the same second gets them again.
        await MainActor.run {}
        fixture.server.run(beforeAnswer: nil)
        #expect(try #require(trashError.withLock { $0 }) == nil)
        if !restoredMeanwhile {
            #expect(await fixture.restore() == nil)
        }

        _ = try await fixture.changes()

        #expect(fixture.manager.itemMetadata(ocId: reportID)?.permissions == "RGDNVW")
    }

    /// Without the app nothing else has macOS ask for the permissions.
    @Test(arguments: [reportID, folderID], [false, true])
    func aRestoreHasMacOSAskForChanges(trashed: String, readFails: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let signals = OSAllocatedUnfairLock(initialState: 0)
        fixture.provider.signalWorkingSet = { signals.withLock { $0 += 1 } }
        #expect(await fixture.moveToTrash(trashed, version: trashed == folderID ? "folder-1" : "v1").error == nil)
        #expect(signals.withLock { $0 } == 0)
        if readFails {
            fixture.server.answer { $0.method == "PROPFIND" && $0.path.contains("/files/") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        }

        #expect((await fixture.restore(trashed) != nil) == readFails)

        // The signal follows the answer on the main actor.
        await MainActor.run {}
        #expect(signals.withLock { $0 } == 1)
    }

    /// macOS bases the edit on the contents it downloaded from the trash.
    @Test(arguments: [false, true])
    func anEditAfterARestoreReplacesOnlyWhatWasInTheTrash(changedSince: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        let version = try #require(await fixture.download().version)
        #expect(await fixture.restore() == nil)
        if changedSince {
            fixture.server[reportPath]?.etag = "v2"
            fixture.server[reportPath]?.contents = theirs
        }
        _ = try await fixture.changes()

        let edit = try await fixture.modify(baseVersion: Data(version.utf8))

        #expect((edit.error == nil) == !changedSince)
        #expect(fixture.file?.contents == (changedSince ? theirs : fixture.edit))
    }

    /// macOS can have the version from before the trash, which is the server's again.
    @Test func aRefusedEditOfTheServersVersionIsNoConflict() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        #expect(await fixture.restore() == nil)
        _ = try await fixture.changes()
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(412, "PreconditionFailed") : nil }
        #expect(try await fixture.modify().error != nil)
        fixture.server.answer(with: nil)
        fixture.server["Folder"]?.etag = "folder-2"
        _ = try await fixture.changes()

        #expect(try await fixture.modify().error == nil)

        #expect(fixture.file?.contents == fixture.edit)
        #expect(fixture.server["Folder/Report (conflicted copy).txt"] == nil)
    }

    // MARK: - Items the server's trash no longer has

    @Test(arguments: [false, true])
    func aRestoredFileTheTrashNoLongerHasIsUploadedAgain(edited: Bool) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        fixture.provider.requestContents = { identifier in asked.withLock { $0.append(identifier.rawValue) } }
        if !edited {
            let refused = await fixture.putBack(reportID, "Report.txt", in: .init(folderID))
            #expect((refused.error as? CocoaError)?.code == .fileWriteUnknown, "macOS repeats this by itself.")
            #expect(asked.withLock { $0 } == [reportID])
            #expect(fixture.createdOnServer.isEmpty)
        }

        let restored = await fixture.putBack(reportID, "Report.txt", in: .init(folderID), contents: fixture.edit)

        #expect(restored.error == nil)
        #expect(restored.identifier == fixture.file?.ocId)
        #expect(restored.identifier != reportID)
        #expect(restored.parent == folderID)
        #expect(fixture.file?.contents == fixture.edit)
        #expect(await (fixture.lookUp(reportID).error as? NSFileProviderError)?.code == .noSuchItem, "Otherwise macOS puts it into the Trash again.")
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The trash lists when the file was deleted, and macOS names only what it changes.
    @Test func aFileCreatedAgainKeepsItsModificationDate() async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }

        #expect(await fixture.putBack(reportID, "Report.txt", in: .init(folderID), contents: fixture.edit, modifiedAt: Date(timeIntervalSince1970: 1_500_000_000)).error == nil)

        #expect(fixture.server.requests(method: "PUT").first?.headers["X-OC-MTime"] == "1500000000.0")
    }

    @Test func aRestoredFolderTheTrashNoLongerHasIsCreatedAgainWithEverythingInIt() async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(folderID)
        defer { fixture.finish() }
        let requested = OSAllocatedUnfairLock(initialState: Set<String>())
        fixture.provider.requestItem = { identifier, _ in _ = requested.withLock { $0.insert(identifier.rawValue) } }

        let folder = await fixture.putBack(folderID, "Folder", in: .rootContainer, contentType: .folder)
        #expect(folder.error == nil)
        let newFolder = try #require(folder.identifier)
        #expect(newFolder == fixture.server["Folder"]?.ocId)
        #expect(newFolder != folderID)
        #expect(requested.withLock { $0 } == [reportID, subfolderID])
        #expect(await fixture.lookUp(reportID).error == nil, "Reported as missing, macOS would delete it here.")

        let report = await fixture.putBack(reportID, "Report.txt", in: .init(newFolder), contents: fixture.edit)
        #expect(report.error == nil)
        #expect(report.parent == newFolder)
        let subfolder = await fixture.putBack(subfolderID, "Sub", in: .init(newFolder), contentType: .folder)
        #expect(subfolder.error == nil)
        #expect(requested.withLock { $0 } == [reportID, subfolderID, deepFileID])
        #expect(try await fixture.putBack(deepFileID, "Deep.txt", in: .init(#require(subfolder.identifier)), version: "d", contents: theirs).error == nil)

        #expect(fixture.file?.contents == fixture.edit)
        #expect(fixture.server["Folder/Sub/Deep.txt"]?.contents == theirs)
        #expect(fixture.createdOnServer == ["Folder", "Report.txt", "Sub", "Deep.txt"])
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// Somebody restored it on the server to another folder.
    @Test(arguments: [reportID, folderID])
    func anItemTheServerHasElsewhereIsNotCreatedAgain(trashed: String) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let isFolder = trashed == folderID
        let entry = try #require(fixture.server[isFolder ? "Folder" : reportPath])
        try #require(await fixture.moveToTrash(trashed, version: isFolder ? "folder-1" : "v1").error == nil)
        fixture.server.emptyTrash()
        fixture.server["Elsewhere"] = entry
        func putBack() async -> (identifier: String?, name: String?, parent: String?, error: (any Error)?) {
            await fixture.putBack(trashed, isFolder ? "Folder" : "Report.txt", in: isFolder ? .rootContainer : .init(folderID), contentType: isFolder ? .folder : .plainText)
        }

        #expect(await (putBack().error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(fixture.manager.itemMetadata(ocId: trashed)?.fileName == "Elsewhere")
        let repeated = await fixture.change(
            trashed, to: isFolder ? "Folder" : "Report.txt", in: isFolder ? .rootContainer : .init(folderID),
            contentType: isFolder ? .folder : .plainText, fields: [.filename, .parentItemIdentifier]
        )

        #expect(repeated.error == nil)
        #expect(repeated.identifier == trashed)
        #expect(fixture.createdOnServer.isEmpty)
        #expect(fixture.server["Elsewhere"] == nil)
        #expect(fixture.server[isFolder ? "Folder" : reportPath]?.ocId == trashed)
    }

    @Test func aFileCreatedAgainOverwritesNothing() async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }
        fixture.server[reportPath] = .init(number: 77, etag: "other", contents: theirs)

        let error = await fixture.putBack(reportID, "Report.txt", in: .init(folderID), contents: fixture.edit).error

        #expect((error as? NSFileProviderError)?.code == .filenameCollision, "macOS then gives one of them another name.")
        #expect(fixture.file?.contents == theirs)
        #expect(await fixture.lookUp(reportID).error == nil)
        #expect(await fixture.putBack(reportID, "Report 2.txt", in: .init(folderID), contents: fixture.edit).error == nil)
        #expect(fixture.server["Folder/Report 2.txt"]?.contents == fixture.edit)
    }

    /// The item can still be in the trash or elsewhere on the server.
    @Test(arguments: [reportID, folderID], ["trash disabled", "trash unreachable", "trash is a page", "search unreachable", "search is a page", "all a page"])
    func nothingIsCreatedAgainUnlessTheServerSaysThatItHasTheItemNowhere(trashed: String, reply: String) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(trashed)
        defer { fixture.finish() }
        fixture.provider.requestContents = { _ in Issue.record("Nothing is uploaded, so no contents are needed.") }
        fixture.server.answer { request in
            let listsTrash = request.method == "PROPFIND" && request.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasSuffix("/trash")
            return switch reply {
                case "trash disabled": request.path.contains("/trashbin/") ? DAVServerMock.davError(404, "NotFound") : nil
                case "trash unreachable": listsTrash ? DAVServerMock.davError(503, "ServiceUnavailable") : nil
                case "trash is a page": listsTrash ? .page(200) : nil
                case "search unreachable": request.method == "SEARCH" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil
                case "search is a page": request.method == "SEARCH" ? .page(200) : nil
                default: request.path.contains("/trashbin/") || request.method == "SEARCH" ? .page(404) : nil
            }
        }

        let isFolder = trashed == folderID
        for contents in isFolder ? [nil] : [nil, fixture.edit] {
            let error = await fixture.putBack(
                trashed, isFolder ? "Folder" : "Report.txt", in: isFolder ? .rootContainer : .init(folderID), contentType: isFolder ? .folder : .plainText, contents: contents
            ).error
            #expect(error != nil)
            #expect((error as? NSFileProviderError)?.code != .noSuchItem)
            #expect((error as? NSFileProviderError)?.code != .cannotSynchronize, "macOS would not repeat this.")
        }
        #expect(fixture.createdOnServer.isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: trashed)?.isTrashed == true)
        #expect(fixture.manager.itemMetadata(ocId: trashed)?.deleted == false)
    }

    /// The listing after the deletion failed, so the database has the name from before.
    @Test(arguments: [reportID, folderID])
    func anItemWithAnotherNameInTheTrashIsRestoredFromThere(trashed: String) async throws {
        let fixture = try await UnknownItemFixture.withTrashAndSubfolder()
        defer { fixture.finish() }
        let isFolder = trashed == folderID
        fixture.server.answer { $0.path.contains("/trashbin/") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        try #require(await fixture.moveToTrash(trashed, version: isFolder ? "folder-1" : "v1").error != nil)
        fixture.server.answer(with: nil)

        #expect(await fixture.restore(trashed) != nil)
        #expect(await fixture.restore(trashed) == nil)

        #expect(fixture.createdOnServer.isEmpty)
        #expect(fixture.file?.ocId == reportID)
        #expect(fixture.manager.itemMetadata(ocId: deepFileID)?.isTrashed == false)
    }

    /// The folder is still in the server's trash, but somebody deleted the file in it there.
    @Test func aFileDeletedFromATrashedFolderIsUploadedAgain() async throws {
        let fixture = try await UnknownItemFixture.withTrashAndSubfolder()
        defer { fixture.finish() }
        try #require(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        fixture.server.answer { $0.path.contains("/trashbin/") && $0.path.hasSuffix("/Report.txt") ? DAVServerMock.davError(404, "NotFound") : nil }

        let restored = await fixture.putBack(reportID, "Report.txt", in: .rootContainer, contents: fixture.edit)

        #expect(restored.error == nil)
        #expect(fixture.server["Report.txt"]?.contents == fixture.edit)
    }

    /// macOS can keep the version from before the Trash without offering it, until something reads the file.
    @Test(arguments: [reportID, folderID])
    func aFileNeverDownloadedIsReportedOnceItsContentsWereLookedFor(trashed: String) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(trashed)
        defer { fixture.finish() }
        let read = OSAllocatedUnfairLock(initialState: [String]())
        fixture.provider.requestContents = { _ in throw CocoaError(.ubiquitousFileUnavailable) }
        fixture.provider.requestItem = { _, _ in }
        fixture.provider.readContents = { identifier in
            read.withLock { $0.append(identifier.rawValue) }
            await fixture.read(identifier)
        }
        let parent = trashed == folderID ? try #require(await fixture.putBack(folderID, "Folder", in: .rootContainer, contentType: .folder).identifier) : folderID
        func putBack() async -> (any Error)? { await fixture.putBack(reportID, "Report.txt", in: .init(parent)).error }

        #expect(await (putBack() as? CocoaError)?.code == .fileWriteUnknown)
        try await fixture.waitForContentsReads()
        #expect(await (putBack() as? NSFileProviderError)?.code == .cannotSynchronize)
        #expect(await (putBack() as? NSFileProviderError)?.code == .cannotSynchronize)

        #expect(read.withLock { $0 } == [reportID])
        #expect(fixture.server.requests(method: "PUT").isEmpty)
        #expect(await fixture.lookUp(reportID).error == nil)
        #expect(await fixture.download().error != nil)
        let failures = try fixture.manager.openFailures().failures.filter { $0.operation == .modify }
        #expect(failures.map(\.kind) == [.neverDownloaded])
        #expect(failures.map(\.path) == [reportPath])
    }

    /// The contents can still be on this Mac, and the user may delete a file that is said to have none.
    @Test func aFileIsNotSaidToHaveNoContentsWhileItIsBeingRead() async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }
        let (downloaded, didDownload) = AsyncStream<Void>.makeStream()
        let (mayEnd, end) = AsyncStream<Void>.makeStream()
        fixture.provider.requestContents = { _ in throw CocoaError(.ubiquitousFileUnavailable) }
        fixture.provider.readContents = { identifier in
            #expect(await (fixture.read(identifier) as? NSFileProviderError)?.code == .noSuchItem)
            didDownload.finish()
            for await _ in mayEnd {}
        }
        func putBack() async -> (any Error)? { await fixture.putBack(reportID, "Report.txt", in: .init(folderID)).error }

        #expect(await (putBack() as? CocoaError)?.code == .fileWriteUnknown)
        // The server has said that it lacks the file, and the read goes on.
        for await _ in downloaded {}
        for _ in 1 ... 2 {
            #expect(await (putBack() as? CocoaError)?.code == .fileWriteUnknown)
        }
        #expect(try fixture.manager.openFailures().failures.filter { $0.operation == .modify }.map(\.kind) == [.temporary])

        end.finish()
        try await fixture.waitForContentsReads()
        #expect(await (putBack() as? NSFileProviderError)?.code == .cannotSynchronize)
    }

    /// The file could not be found, or the server did not answer the download.
    @Test(arguments: [false, true])
    func aFileWhoseReadSaysNothingIsReadAgain(asksServer: Bool) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        fixture.provider.contentsReadRetryDelay = .zero
        fixture.provider.requestContents = { _ in throw CocoaError(.ubiquitousFileUnavailable) }
        fixture.provider.readContents = { identifier in
            reads.withLock { $0 += 1 }
            guard asksServer else { return }
            #expect(await (try? waitForCondition { !fixture.manager.transfers.hasActiveItemModification(ocId: identifier.rawValue) }) == true)
            fixture.server.answer { _ in DAVServerMock.davError(503, "ServiceUnavailable") }
            await fixture.read(identifier)
            fixture.server.answer(with: nil)
        }

        for count in 1 ... 2 {
            #expect(await (fixture.putBack(reportID, "Report.txt", in: .init(folderID)).error as? CocoaError)?.code == .fileWriteUnknown)
            try await fixture.waitForContentsReads()
            #expect(reads.withLock { $0 } == count)
        }
    }

    /// The folder was deleted on the server, and macOS did not process that yet. Told that something is missing, it can delete the file here.
    @Test func aFilePutBackIntoADeletedFolderIsNotReportedAsMissing() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server["Other"] = .init(number: 46, directory: true, etag: "other-1")
        try await fixture.recordItems()
        try #require(await fixture.moveToTrash().error == nil)
        fixture.server.emptyTrash()
        fixture.server["Other"] = nil
        fixture.manager.deleteItemMetadata(ocId: otherFolderID)

        let error = await fixture.putBack(reportID, "Report.txt", in: .init(otherFolderID), contents: fixture.edit).error

        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(await fixture.lookUp(reportID).error == nil)
    }

    /// Created and answered as done, nobody would ask for what is in it.
    @Test func aFolderWhoseItemsCannotBeReadIsNotCreatedAgain() async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(folderID)
        defer { fixture.finish() }
        fixture.provider.requestItem = { _, _ in }
        try #require(fixture.manager.itemMetadata(ocId: folderID)?.visitedDirectory == true)
        try fixture.manager.failItemMetadataReadsForTesting(ocId: reportID)

        let error = await fixture.putBack(folderID, "Folder", in: .rootContainer, contentType: .folder).error

        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(fixture.createdOnServer.isEmpty)
    }

    /// macOS does not tell when such an item is deleted together with its folder, and then answers that it cannot open the item.
    @Test(arguments: [false, true])
    func anItemNeverDownloadedIsListedUntilTheUserDeletesIt(withFolder: Bool) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }
        fixture.provider.requestContents = { _ in throw CocoaError(.ubiquitousFileUnavailable) }
        fixture.provider.readContents = { identifier in await fixture.read(identifier) }
        for _ in 1 ... 2 {
            #expect(await fixture.putBack(reportID, "Report.txt", in: .init(folderID)).error != nil)
            try await fixture.waitForContentsReads()
        }
        func listed() throws -> [SyncFailureKind] { try fixture.manager.openFailures().failures.map(\.kind) }

        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/Folder/Report.txt") }
        await fixture.provider.forgetItemsDeletedHere()
        #expect(try listed() == [.neverDownloaded])
        fixture.provider.locateItem = { _ in throw NSFileProviderError(.serverUnreachable) }
        await fixture.provider.forgetItemsDeletedHere()
        #expect(try listed() == [.neverDownloaded])

        fixture.provider.locateItem = { _ in throw CocoaError(.fileReadUnknown) }
        await fixture.provider.forgetItemsDeletedHere()
        #expect(try listed() == [.neverDownloaded], "Its folder is still there.")

        if withFolder {
            // As after a deletion on the server, about which macOS does not ask the extension.
            fixture.manager.deleteItemMetadata(ocId: folderID)
            #expect(try listed() == [.neverDownloaded])
        } else {
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }
        }
        await fixture.provider.forgetItemsDeletedHere()
        #expect(try listed().isEmpty)
        #expect(await (fixture.lookUp(reportID).error as? NSFileProviderError)?.code == .noSuchItem, "Otherwise macOS keeps trying to put it into the folder.")
    }

    /// macOS sends nothing about the item, and shows it in the Trash again. The folder can have been put in the Trash before.
    @Test(arguments: [false, true])
    func anItemNeverDownloadedIsForgottenWithItsDeletedFolder(trashedFirst: Bool) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }
        try await fixture.loseOnPuttingBack(reportID, "Report.txt", in: .init(folderID))
        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/.Trash/Report.txt") }
        if trashedFirst {
            try #require(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
            #expect(try fixture.failureKinds(of: reportID) == [.neverDownloaded])
        }
        fixture.server.answer { $0.method == "DELETE" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(await fixture.delete(folderID, baseVersion: Data("folder-1".utf8)) != nil)
        #expect(try fixture.failureKinds(of: reportID) == [.neverDownloaded])
        fixture.server.answer(with: nil)
        let signals = OSAllocatedUnfairLock(initialState: 0)
        fixture.provider.signalWorkingSet = { signals.withLock { $0 += 1 } }
        let before = Date()

        #expect(await fixture.delete(folderID, baseVersion: Data("folder-1".utf8)) == nil)

        #expect(try fixture.failureKinds(of: reportID).isEmpty)
        #expect(signals.withLock { $0 } > 0)
        let changes = try #require(fixture.manager.pendingWorkingSetChanges(since: before))
        #expect(changes.deleted.map(\.ocId).contains(reportID), "Otherwise it stays in the Trash of this Mac.")
        #expect(await (fixture.lookUp(reportID).error as? NSFileProviderError)?.code == .noSuchItem)
    }

    @Test func anItemNeverDownloadedInAFolderBelowIsForgottenAfterARestart() async throws {
        let previous = try await UnknownItemFixture.withTrashAndSubfolder()
        try #require(await previous.change(
            deepFileID, to: "Deep.txt", in: .trashContainer, contentType: .plainText, fields: .parentItemIdentifier, version: Data("d".utf8)
        ).error == nil)
        previous.server.emptyTrash()
        try await previous.loseOnPuttingBack(deepFileID, "Deep.txt", in: .init(subfolderID), version: "d")
        let fixture = try UnknownItemFixture(restarting: previous)
        defer { fixture.finish() }

        #expect(await fixture.delete(folderID, baseVersion: Data("folder-1".utf8)) == nil)

        #expect(try fixture.failureKinds(of: deepFileID).isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: deepFileID)?.deleted == true)
    }

    /// The item is in another folder, or the database says that only this Mac has an edit of it.
    @Test(arguments: [false, true])
    func aDeletedFolderKeepsAnItemNeverDownloadedElsewhereOrWithAnEdit(hasEdit: Bool) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }
        try await fixture.loseOnPuttingBack(reportID, "Report.txt", in: hasEdit ? .init(folderID) : .rootContainer)
        if hasEdit {
            try await fixture.manager.database.writer.write { try UnsentEditRecord(itemIdentifier: reportID, offer: "offer").insert($0) }
        }

        #expect(await fixture.delete(folderID, baseVersion: Data("folder-1".utf8)) == nil)

        #expect(try fixture.failureKinds(of: reportID) == [.neverDownloaded])
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.deleted == false)
    }

    /// The user can have put something into it, which only this Mac has.
    @Test func aDeletedFolderKeepsAFolderNeverOpened() async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(reportID)
        defer { fixture.finish() }
        try await fixture.loseOnPuttingBack(reportID, "Report.txt", in: .init(folderID))
        var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
        row.directory = true
        fixture.manager.addItemMetadata(row)

        #expect(await fixture.delete(folderID, baseVersion: Data("folder-1".utf8)) == nil)

        #expect(try fixture.failureKinds(of: reportID) == [.neverDownloaded])
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.deleted == false)
    }

    /// Creating it would look as if everything was restored.
    @Test(arguments: [0, 5])
    func aFolderNeverOpenedIsCreatedAgainOnlyIfItWasEmpty(size: Int) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server["Unopened"] = .init(number: 46, directory: true, etag: "unopened-1", contents: Data(count: size))
        try await fixture.recordItems()
        try #require(fixture.manager.itemMetadata(ocId: otherFolderID)?.visitedDirectory == false)
        try #require(await fixture.change(
            otherFolderID, to: "Unopened", in: .trashContainer, contentType: .folder, fields: .parentItemIdentifier, version: Data("unopened-1".utf8)
        ).error == nil)
        fixture.server.emptyTrash()

        let error = await fixture.putBack(otherFolderID, "Unopened", in: .rootContainer, contentType: .folder).error

        #expect((error == nil) == (size == 0))
        #expect((fixture.server["Unopened"] != nil) == (size == 0))
        #expect(try fixture.manager.openFailures().failures.map(\.kind) == (size == 0 ? [] : [.neverDownloaded]))
    }

    /// macOS repeats what it got no answer to. The process can end before or after the database knows the new folder.
    @Test(arguments: [false, true])
    func aFolderIsCreatedOnceAlsoWhenTheExtensionIsKilled(recorded: Bool) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(folderID)
        fixture.provider.requestItem = { _, _ in }
        if recorded {
            #expect(await fixture.putBack(folderID, "Folder", in: .rootContainer, contentType: .folder).error == nil)
        } else {
            fixture.server.answer { $0.method == "PROPFIND" && $0.path.hasSuffix("/files/user/Folder") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
            #expect(await fixture.putBack(folderID, "Folder", in: .rootContainer, contentType: .folder).error != nil)
            fixture.server.answer(with: nil)
        }
        let created = try #require(fixture.server["Folder"]?.ocId)
        let restarted = try UnknownItemFixture(restarting: fixture)
        defer { restarted.finish() }
        let requested = OSAllocatedUnfairLock(initialState: Set<String>())
        restarted.provider.requestItem = { identifier, _ in _ = requested.withLock { $0.insert(identifier.rawValue) } }

        let repeated = await restarted.putBack(folderID, "Folder", in: .rootContainer, contentType: .folder)

        #expect(repeated.error == nil)
        #expect(repeated.identifier == created)
        #expect(requested.withLock { $0 } == [reportID, subfolderID])
    }

    /// Answered as done, nobody would ask for what is in the folder again.
    @Test func aFolderIsNotDoneBeforeMacOSWasAskedForWhatIsInIt() async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(folderID)
        defer { fixture.finish() }
        fixture.provider.requestItem = { identifier, _ in
            if identifier.rawValue == subfolderID { throw NSFileProviderError(.serverUnreachable) }
        }
        #expect(await fixture.putBack(folderID, "Folder", in: .rootContainer, contentType: .folder).error != nil)
        #expect(await fixture.lookUp(folderID).error == nil)

        // macOS does not know this one, so there is nothing to ask for.
        fixture.provider.requestItem = { identifier, _ in
            if identifier.rawValue == subfolderID { throw NSFileProviderError(.noSuchItem) }
        }
        let repeated = await fixture.putBack(folderID, "Folder", in: .rootContainer, contentType: .folder)
        #expect(repeated.error == nil)
        #expect(repeated.identifier == fixture.server["Folder"]?.ocId)
    }

    /// macOS asks for these before it knows the new folder.
    @Test(arguments: [false, true])
    func whatIsInAFolderWaitsUntilTheFolderIsCreatedAgain(edited: Bool) async throws {
        let fixture = try await UnknownItemFixture.withEmptiedTrash(folderID)
        defer { fixture.finish() }
        fixture.placeFolderOnThisMac(at: "Folder")

        let error = await fixture.putBack(reportID, "Report.txt", in: .init(folderID), contents: edited ? fixture.edit : nil).error

        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(fixture.createdOnServer.isEmpty)
    }

    @Test(arguments: [reportID, folderID])
    func whatIsAlwaysKeptDownloadedStaysSoWhenItIsCreatedAgain(trashed: String) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.provider.requestItem = { _, _ in }
        _ = try fixture.manager.set(keepDownloaded: true, for: #require(fixture.manager.itemMetadata(ocId: trashed)))
        let isFolder = trashed == folderID
        try #require(await fixture.moveToTrash(trashed, version: isFolder ? "folder-1" : "v1").error == nil)
        fixture.server.emptyTrash()

        let created = await fixture.putBack(
            trashed, isFolder ? "Folder" : "Report.txt", in: isFolder ? .rootContainer : .init(folderID),
            contentType: isFolder ? .folder : .plainText, contents: isFolder ? nil : fixture.edit
        )

        #expect(created.identifier != trashed)
        #expect(try fixture.manager.itemMetadata(ocId: #require(created.identifier))?.keepDownloaded == true)
    }

    // MARK: - Files never uploaded

    @Test(arguments: [UTType.plainText, .folder])
    func anItemNeverUploadedStaysInTheTrashOfThisMac(contentType: UTType) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server.answer { ["PUT", "MKCOL"].contains($0.method) ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(try await fixture.create("New.txt", in: .init(folderID), contentType: contentType).error != nil)
        #expect(try fixture.manager.openFailures().totalCount == 1)
        fixture.server.answer(with: nil)
        let requests = fixture.server.requests.count

        let trashed = try await fixture.create("New.txt", in: .trashContainer, contentType: contentType)

        #expect((trashed.error as? NSFileProviderError)?.code == .excludedFromSync)
        #expect(try fixture.manager.openFailures().totalCount == 0)
        // macOS then removes the item from the domain, and the file stays.
        #expect(await fixture.delete("__fp/fs/docID(1)", baseVersion: Data()) == nil)
        #expect(!fixture.server.requests.dropFirst(requests).contains { ["PUT", "MKCOL", "DELETE", "MOVE"].contains($0.method) })

        #expect(try await fixture.create("New.txt", in: .init(folderID), contentType: contentType).error == nil)
        #expect(fixture.server["Folder/New.txt"]?.contents == (contentType == .folder ? Data() : fixture.edit))
    }

    /// Excluded from sync, macOS would not offer it again when the folder is restored, and nobody would notice. The app says what to do about it.
    @Test(arguments: [UTType.plainText, .folder])
    func aFileNeverUploadedInATrashedFolderStaysAFailure(contentType: UTType) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let signals = OSAllocatedUnfairLock(initialState: 0)
        fixture.provider.repeatHeldChanges = { signals.withLock { $0 += 1 } }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        let trashed = try await fixture.create("New.txt", in: .init(folderID), contentType: contentType)

        #expect((trashed.error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(try fixture.manager.openFailures().failures.map(\.kind) == [contentType == .folder ? .temporary : .inTrash])
        #expect(fixture.server.requests(method: "PUT").isEmpty)
        await fixture.provider.repeatEditsTakenOutOfTrash()
        #expect(signals.withLock { $0 } == 0, "macOS repeats it by itself.")

        #expect(await fixture.restore() == nil)
        #expect(try await fixture.create("New.txt", in: .init(folderID), contentType: contentType).error == nil)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// Excluded from sync, macOS would first download it, and try that again without a pause because nobody has the contents. Without an item, macOS removes the empty entry.
    @Test(arguments: [NSFileProviderItemIdentifier.trashContainer, .init(folderID)], ["Clone.txt", "Clone.part", "~$Clone.docx"])
    func anOfferedFileWithoutContentsDoesNotStayInTheTrash(parent: NSFileProviderItemIdentifier, name: String) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let (answer, writes) = try await fixture.createWithoutContents(name, in: parent, options: .mayAlreadyExist)

        #expect(answer.identifier == nil)
        #expect(answer.error == nil)
        #expect(writes.isEmpty)
        #expect(try fixture.manager.openFailures().totalCount == 0)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.deleted == false)
    }

    /// The header does not provide for this, so nothing may be removed, and nothing downloaded.
    @Test(arguments: [NSFileProviderItemIdentifier.trashContainer, .init(folderID)], ["Clone.txt", "Clone.part", "~$Clone.docx"])
    func aNewFileWithoutContentsStaysInTheTrash(parent: NSFileProviderItemIdentifier, name: String) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let (answer, writes) = try await fixture.createWithoutContents(name, in: parent, options: [])

        #expect((answer.error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(writes.isEmpty)
        #expect(try fixture.manager.openFailures().totalCount == 1)
    }

    /// It can be a folder with contents.
    @Test(arguments: [NSFileProviderItemIdentifier.trashContainer, .init(folderID)], [NSFileProviderCreateItemOptions(), .mayAlreadyExist])
    func anItemOfUnknownTypeWithoutContentsStaysInTheTrash(parent: NSFileProviderItemIdentifier, options: NSFileProviderCreateItemOptions) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let (answer, writes) = try await fixture.createWithoutContents("Clone.part", in: parent, contentType: nil, options: options)

        #expect((answer.error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(writes.isEmpty)
        #expect(try fixture.manager.openFailures().totalCount == 1)
    }

    /// macOS 26 then removes what is not downloaded in it without asking for a download, and keeps the rest.
    @Test func anOfferedFolderStaysInTheTrashOfThisMac() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }

        let answer = try await fixture.create("Offered", in: .trashContainer, contentType: .folder, options: .mayAlreadyExist)

        #expect((answer.error as? NSFileProviderError)?.code == .excludedFromSync)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The server never has it, so there is nothing to trash there. The program is done with the document.
    @Test func aLockFileMovedToTheTrashReleasesItsDocument() async throws {
        let fixture = UnknownItemFixture(offersTrash: true, locks: true)
        defer { fixture.finish() }
        try await fixture.recordItems()
        let lockFile = ".~lock.Report.txt#"
        let identifier = try #require(try await fixture.create(lockFile, in: .init(folderID)).identifier)
        try #require(fixture.server.requests(method: "LOCK").count == 1)

        let trashed = await fixture.change(identifier, to: lockFile, in: .trashContainer, contentType: .plainText, fields: .parentItemIdentifier)

        #expect((trashed.error as? NSFileProviderError)?.code == .excludedFromSync)
        // macOS then removes the item from the domain, and the file stays.
        #expect(await fixture.delete(identifier, baseVersion: Data()) == nil)
        #expect(fixture.server.requests(method: "UNLOCK").count == 1)
        #expect(fixture.server.requests(method: "DELETE").isEmpty)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// Its contents can be on the server only, and a lock file is never downloaded.
    @Test func aSyncedFileRenamedLikeALockFileIsNotExcludedInTheTrash() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        #expect(await fixture.change(reportID, to: "~$Report.docx", in: .init(folderID), contentType: .plainText, fields: .filename).error == nil)

        let trashed = await fixture.change(reportID, to: "~$Report.docx", in: .trashContainer, contentType: .plainText, fields: .parentItemIdentifier, version: Data("v1".utf8))

        #expect(trashed.error == nil)
        #expect(fixture.server["Folder/~$Report.docx"] == nil)
        #expect(fixture.server.requests(method: "DELETE").count == 1)
    }

    /// Whenever the app asks for them, macOS offers these again, also from a folder in the Trash.
    @Test(arguments: [("Doc.rtfd", UTType.package), ("Notes.part", .plainText)])
    func anExcludedItemInATrashedFolderIsNoFailure(name: String, contentType: UTType) async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.part"], log: FileProviderLogMock())
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)

        let trashed = try await fixture.create(name, in: .init(folderID), contentType: contentType)

        #expect((trashed.error as? NSFileProviderError)?.code == .excludedFromSync)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The app does not list what is in the Trash, and macOS does not offer it by itself when its folder is restored.
    @Test func whatIsExcludedIsOfferedAgainWhenAFolderIsRestored() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        let requests = OSAllocatedUnfairLock(initialState: 0)
        fixture.provider.requestExcludedItems = { requests.withLock { $0 += 1 } }
        #expect(await fixture.moveToTrash(folderID, version: "folder-1").error == nil)
        #expect(requests.withLock { $0 } == 0)

        fixture.server.answer { $0.method == "MOVE" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(await fixture.restore() != nil)
        #expect(requests.withLock { $0 } == 0)

        fixture.server.answer(with: nil)
        #expect(await fixture.restore() == nil)
        // The request follows the answer on the main actor.
        await MainActor.run {}
        #expect(requests.withLock { $0 } == 1)
    }
}
