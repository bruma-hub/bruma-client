//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import os
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let packageID = UnknownItemFixture.identifier(43)
private let looseID = UnknownItemFixture.identifier(44)
private let looseFolderID = UnknownItemFixture.identifier(45)
private let localID = "local-only"

private extension UnknownItemFixture {
    static func withItems(offersTrash: Bool = false) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: offersTrash)
        fixture.server["Folder/Doc.rtfd"] = .init(number: 43, directory: true, etag: "package-1")
        fixture.server.setListsTrash()
        try await fixture.recordItems()
        return fixture
    }

    /// A file the server never had.
    func recordLocalFile(_ name: String) {
        var row = SendableItemMetadata(ocId: localID, fileName: name, account: server.account)
        row.serverUrl = server.account.davFilesUrl + "/Folder"
        row.uploaded = false
        row.downloaded = true
        manager.addItemMetadata(row)
    }

    func storedItem(_ identifier: String) throws -> Item {
        let row = try #require(manager.itemMetadata(ocId: identifier))
        return try Item(
            metadata: row, parentItemIdentifier: #require(manager.parentItemIdentifierFromMetadata(row)),
            account: server.account, remoteInterface: server.kit, dbManager: manager
        )
    }

    /// What the item answers to a request, apart from the callbacks of the extension.
    func answer(
        to fields: NSFileProviderItemFields,
        of item: Item,
        name: String? = nil,
        in parent: NSFileProviderItemIdentifier? = nil,
        identifiedAs identifier: String? = nil,
        contents: URL? = nil,
        version: Data = Data("v1".utf8),
        options: NSFileProviderModifyItemOptions = [],
        ignoring patterns: [String] = [],
        progress: Progress = Progress(),
        shownAt location: String? = nil,
        exclusionMarkerWriter: (@Sendable (String) -> Bool)? = nil
    ) async -> (item: Item?, error: (any Error)?) {
        await item.modify(
            itemTarget: ItemTemplate(identifier ?? item.itemIdentifier.rawValue, name ?? item.filename, in: parent ?? item.parentItemIdentifier, contentType: item.contentType),
            baseVersion: .init(contentVersion: version, metadataVersion: Data()),
            changedFields: fields,
            contents: contents,
            options: options,
            ignoredFiles: IgnoredFilesMatcher(ignoreList: patterns, log: FileProviderLogMock()),
            progress: progress,
            dbManager: manager,
            locateItem: location.map { path in { @Sendable _ in URL(filePath: "/CloudStorage/Test").appending(path: path) } },
            exclusionMarkerWriter: exclusionMarkerWriter
        )
    }

    /// The server also has a file outside the folder, and both sides have the folder in the Trash.
    static func withTrashedFolder() async throws -> UnknownItemFixture {
        let fixture = try await withItems(offersTrash: true)
        fixture.server["Loose.txt"] = .init(number: 44, etag: "v1", contents: Data("loose".utf8))
        fixture.server["Loose"] = .init(number: 45, directory: true, etag: "v1")
        fixture.server["Loose/In.txt"] = .init(number: 46, etag: "v1", contents: Data("inside".utf8))
        try await fixture.recordItems()
        let listing = await Enumerator.readServerUrl(
            fixture.server.account.davFilesUrl + "/Loose", account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock()
        )
        try #require(listing.error == nil)
        try #require(await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(folderID), in: .trashContainer, version: Data("folder-1".utf8)).error == nil)
        return fixture
    }

    /// A request as macOS sends it, with the answer it gets.
    func send(
        _ fields: NSFileProviderItemFields, of identifier: String, name: String, in parent: NSFileProviderItemIdentifier, contents: URL? = nil, version: String = "v1"
    ) async -> (parent: String?, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, name, in: parent, contentType: contents == nil ? .folder : .plainText),
                baseVersion: .init(contentVersion: Data(version.utf8), metadataVersion: Data()), changedFields: fields, contents: contents, request: NSFileProviderRequest()
            ) { item, _, _, error in answer((item?.parentItemIdentifier.rawValue, error)) }
        }
    }

    /// Where macOS shows every item from now on.
    func showEverything(at path: String) {
        provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test").appending(path: path) }
    }

    func withEdit<Result>(_ body: (URL) async throws -> Result) async throws -> Result {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await body(url)
    }

    /// Requests that would change something on the server.
    var writes: [String] {
        server.requests.map(\.method).filter { !["GET", "PROPFIND", "SEARCH"].contains($0) }
    }
}

private func isRepeated(_ error: (any Error)?) -> Bool {
    (error as? CocoaError)?.code == .fileWriteUnknown
}

@available(macOS 26.0, *)
private func isConflict(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .localVersionConflictingWithServer
}

private func isExcluded(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .excludedFromSync
}

/// Combinations of changed fields and places which no other suite covers. The article "Modifying an item" lists them all.
@Suite("Item modification")
struct ItemModificationTests {
    // MARK: - What stays on this Mac

    @Test(arguments: [packageID, localID])
    func whatStaysOnThisMacWaitsForAnUnknownFolder(identifier: String) async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        fixture.recordLocalFile("Clone.part")

        let answer = try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(identifier), in: .init("unknown"), ignoring: ["*.part"])

        #expect(answer.item == nil)
        #expect(isRepeated(answer.error))
        #expect(try fixture.manager.excludedFromSyncMarkerExists(ocId: identifier) == false)
    }

    @Test func aPackageWhoseExclusionCannotBeRecordedIsRepeated() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }

        let answer = try await fixture.answer(to: .contents, of: fixture.storedItem(packageID)) { _ in false }

        #expect(answer.item == nil)
        #expect(isRepeated(answer.error))
    }

    @Test(arguments: [NSFileProviderItemIdentifier.init(folderID), .rootContainer])
    func aLocalFileThatGetsAnIgnoredNameIsExcluded(parent: NSFileProviderItemIdentifier) async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        fixture.recordLocalFile("Clone.txt")

        let answer = try await fixture.answer(to: [.filename, .parentItemIdentifier], of: fixture.storedItem(localID), name: "Clone.part", in: parent, ignoring: ["*.part"])

        #expect(isExcluded(answer.error))
        #expect(answer.item?.filename == "Clone.part")
        #expect(fixture.writes.isEmpty)
    }

    @Test func aLocalFileWithoutContentsIsRepeated() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        fixture.recordLocalFile("Clone.txt")

        let answer = try await fixture.answer(to: .filename, of: fixture.storedItem(localID), name: "Copy.txt")

        #expect(isRepeated(answer.error))
        #expect(fixture.writes.isEmpty)
    }

    // MARK: - Requests that change nothing

    @Test func aRequestForAnotherItemIsRepeated() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }

        let answer = try await fixture.answer(to: .filename, of: fixture.storedItem(reportID), name: "Mine.txt", identifiedAs: folderID)

        #expect(isRepeated(answer.error))
        #expect(fixture.writes.isEmpty)
    }

    @Test func contentsOfAFolderAreNotSent() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        let requests = fixture.server.requests(method: "PROPFIND").count

        let answer = try await fixture.withEdit { try await fixture.answer(to: .contents, of: fixture.storedItem(folderID), contents: $0) }

        #expect(answer.error == nil)
        #expect(answer.item?.itemIdentifier.rawValue == folderID)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.server.requests(method: "PROPFIND").count == requests)
    }

    @Test(arguments: [reportID, folderID])
    func aDateOfAnItemInTheTrashIsDone(identifier: String) async throws {
        let fixture = try await UnknownItemFixture.withItems(offersTrash: true)
        defer { fixture.finish() }
        let version = Data((identifier == folderID ? "folder-1" : "v1").utf8)
        #expect(try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(identifier), in: .trashContainer, version: version).error == nil)
        let writes = fixture.writes

        let answer = try await fixture.answer(to: [.lastUsedDate, .contentModificationDate], of: fixture.storedItem(identifier))

        #expect(answer.error == nil)
        #expect(answer.item?.parentItemIdentifier == .trashContainer)
        #expect(fixture.writes == writes)
    }

    /// The server renames nothing in its trash, and may no longer have the item there. Repeated, the change would be a failure until the item is restored.
    @Test(arguments: [reportID, folderID], [false, true])
    func aNewNameDirectlyInTheTrashIsTakenBack(identifier: String, isEmptied: Bool) async throws {
        let fixture = try await UnknownItemFixture.withItems(offersTrash: true)
        defer { fixture.finish() }
        let isFolder = identifier == folderID
        let name = isFolder ? "Folder" : "Report.txt"
        #expect(try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(identifier), in: .trashContainer, version: Data((isFolder ? "folder-1" : "v1").utf8)).error == nil)
        if isEmptied {
            fixture.server.emptyTrash()
        }

        let answer = try await fixture.answer(to: .filename, of: fixture.storedItem(identifier), name: "Other", shownAt: ".Trash/Other")

        #expect(answer.error == nil)
        #expect(answer.item?.filename == name)
        #expect(answer.item?.parentItemIdentifier == .trashContainer)
        #expect(fixture.server.requests(method: "MOVE").isEmpty)
        guard !isEmptied else { return }
        let restored = try await fixture.answer(to: [.filename, .parentItemIdentifier], of: fixture.storedItem(identifier), name: "Other", in: .rootContainer)
        #expect(restored.error == nil)
        #expect(restored.item?.filename == "Other")
        #expect(fixture.server[isFolder ? "Other/Report.txt" : "Other"]?.contents == Data("server".utf8))
    }

    /// macOS can restore the item before it gets the answer, which would then take the user's name back.
    @Test(arguments: [nil, "Other"])
    func aNewNameIsRepeatedUnlessMacOSShowsTheItemInTheTrash(location: String?) async throws {
        let fixture = try await UnknownItemFixture.withItems(offersTrash: true)
        defer { fixture.finish() }
        #expect(try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(reportID), in: .trashContainer).error == nil)

        #expect(try await isRepeated(fixture.answer(to: .filename, of: fixture.storedItem(reportID), name: "Other", shownAt: location).error))
    }

    /// Restored for the move, the item would be in the files on the server and in the Trash here.
    @Test func anItemInTheTrashIsNotRestoredForAFolderThere() async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        #expect(try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(looseID), in: .trashContainer).error == nil)

        let answer = try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(looseID), in: .init(folderID), shownAt: ".Trash/Item")

        #expect(answer.error == nil)
        #expect(answer.item?.parentItemIdentifier == .trashContainer)
        #expect(fixture.server["Loose.txt"] == nil)
        #expect(fixture.server.requests(method: "MOVE").isEmpty)
    }

    // MARK: - Contents

    /// The answer must not say that the edit is done.
    @Test(arguments: [false, true], [false, true])
    func anEditWhoseContentsAreMissingIsRepeated(namesFile: Bool, isCancelled: Bool) async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        let progress = Progress()
        if isCancelled {
            progress.cancel()
        }
        let missingFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        let answer = try await fixture.answer(to: .contents, of: fixture.storedItem(reportID), contents: namesFile ? missingFile : nil, progress: progress)

        #expect((answer.error as? CocoaError)?.code == (namesFile && isCancelled ? .userCancelled : .fileWriteUnknown))
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload == namesFile)
        #expect(fixture.writes.isEmpty)
    }

    @Test func aNewerEditOfAnAcceptedCopyIsRepeatedWhenTheDatabaseFails() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        let accepted = Data("accepted".utf8)
        fixture.server["Folder/Copy.txt"] = .init(number: 47, etag: "copy-1", contents: accepted)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try accepted.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        fixture.recordLocalFile("Copy.txt")
        var row = try #require(fixture.manager.itemMetadata(ocId: localID))
        row.status = Status.uploadConflictCopy.rawValue
        row.session = try UploadRecovery.conflictCopyVerification(digest: Item.uploadDigest(at: file, isCancelled: { false }).digest, ocId: UnknownItemFixture.identifier(47)).makeSessionIdentifier()
        fixture.manager.addItemMetadata(row)
        try await fixture.manager.database.writer.write { try $0.execute(sql: "CREATE TEMP TRIGGER refuse BEFORE UPDATE ON itemMetadata BEGIN SELECT RAISE(ABORT, 'refused'); END") }

        let answer = try await fixture.withEdit { try await fixture.answer(to: .contents, of: fixture.storedItem(localID), contents: $0, version: Data()) }

        #expect(isRepeated(answer.error), "\(String(describing: answer.error))")
        #expect(fixture.server["Folder/Copy.txt"]?.contents == accepted)
    }

    /// Without a condition the upload could replace a version nobody saw.
    @Test func anEditWithoutAUsableVersionWaitsForAListing() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
        row.etag = "W/\"v1\""
        fixture.manager.addItemMetadata(row)

        let answer = try await fixture.withEdit { try await fixture.answer(to: .contents, of: fixture.storedItem(reportID), contents: $0, version: Data(row.etag.utf8)) }

        #expect(isRepeated(answer.error))
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.requiresUploadListing == true)
        #expect(fixture.writes.isEmpty)
    }

    @available(macOS 26.0, *)
    @Test func aFirstEditIsAConflictWhenMacOSAsksForOne() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }

        let answer = try await fixture.withEdit {
            try await fixture.answer(to: .contents, of: fixture.storedItem(reportID), contents: $0, version: NSFileProviderItemVersion.beforeFirstSyncComponent, options: .failOnConflict)
        }

        #expect(isConflict(answer.error))
        #expect(fixture.writes.isEmpty)
    }

    // MARK: - Contents with another name or folder

    /// macOS knows only the errors of the policy.
    @Test(arguments: [false, true])
    func anUnconfirmedEditThatCannotBeReadBeforeItMovesIsRepeated(isCancelled: Bool) async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
        row.status = Status.uploadAwaitingReconciliation.rawValue
        row.session = UploadRecovery.editVerification(digest: "digest", destination: "", baseETag: nil).makeSessionIdentifier()
        fixture.manager.addItemMetadata(row)
        let progress = Progress()
        if isCancelled {
            progress.cancel()
        }

        let missingFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let answer = try await fixture.answer(to: [.contents, .filename], of: fixture.storedItem(reportID), name: "Mine.txt", contents: missingFile, progress: progress)

        #expect((answer.error as? CocoaError)?.code == (isCancelled ? .userCancelled : .fileWriteUnknown), "\(String(describing: answer.error))")
        #expect(fixture.writes.isEmpty)
    }

    @available(macOS 26.0, *)
    @Test(arguments: [false, true])
    func anEditOfAnotherVersionMovesNothing(asksForConflict: Bool) async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
        row.etag = "v2"
        row.status = Status.uploadError.rawValue
        fixture.manager.addItemMetadata(row)

        let answer = try await fixture.withEdit { try await fixture.answer(to: [.contents, .filename], of: fixture.storedItem(reportID), name: "Mine.txt", contents: $0, options: asksForConflict ? .failOnConflict : []) }

        #expect(asksForConflict ? isConflict(answer.error) : isRepeated(answer.error))
        #expect(fixture.writes.isEmpty)
    }

    @Test func anEditOfAnItemDeletedMeanwhileIsRepeatedBeforeItMoves() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }
        let item = try fixture.storedItem(reportID)
        #expect(fixture.manager.deleteItemMetadata(ocId: reportID))

        let answer = try await fixture.withEdit { await fixture.answer(to: [.contents, .filename], of: item, name: "Mine.txt", contents: $0) }

        #expect(isRepeated(answer.error))
        #expect(fixture.writes.isEmpty)
    }

    @Test func anEditOfAnUnknownVersionMovesOnlyTheVersionTheServerHas() async throws {
        let fixture = try await UnknownItemFixture.withItems()
        defer { fixture.finish() }

        let answer = try await fixture.withEdit {
            try await fixture.answer(
                to: [.contents, .filename, .parentItemIdentifier], of: fixture.storedItem(reportID), name: "Mine.txt", in: .rootContainer,
                contents: $0, version: NSFileProviderItemVersion.beforeFirstSyncComponent
            )
        }

        #expect(answer.error == nil)
        #expect(answer.item?.filename == "Mine.txt")
        #expect(answer.item?.parentItemIdentifier == .rootContainer)
        #expect(fixture.server.requests(method: "MOVE").first?.headers["If-Match"] == "\"v1\"")
        #expect(fixture.server["Mine.txt"]?.contents == fixture.edit)
        #expect(fixture.file == nil)
    }

    // MARK: - To the Trash

    enum MovedItem: CaseIterable {
        case file, editedFile, renamedFile, folder

        var fields: NSFileProviderItemFields {
            switch self {
                case .file, .folder: .parentItemIdentifier
                case .editedFile: [.parentItemIdentifier, .contents]
                case .renamedFile: [.parentItemIdentifier, .filename]
            }
        }
    }

    /// The server takes nothing into a folder of its trash, so the item gets its own place there.
    @Test(arguments: MovedItem.allCases)
    func anItemMovedIntoATrashedFolderGoesToTheTrashItself(moved: MovedItem) async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        let identifier = moved == .folder ? looseFolderID : looseID
        let name = moved == .renamedFile ? "Other.txt" : nil

        let answer = try await fixture.withEdit {
            try await fixture.answer(to: moved.fields, of: fixture.storedItem(identifier), name: name, in: .init(folderID), contents: moved == .editedFile ? $0 : nil, shownAt: ".Trash/Folder")
        }

        #expect(answer.error == nil)
        #expect(answer.item?.parentItemIdentifier == .trashContainer)
        #expect(fixture.server["Loose.txt"] == nil || moved == .folder)
        #expect(fixture.server["Loose/In.txt"] == nil || moved != .folder)
        #expect(fixture.server.requests(method: "MOVE").allSatisfy { $0.headers["Destination"]?.contains("/trashbin/") == false })

        #expect(try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(identifier), in: .rootContainer).error == nil)
        if moved == .folder {
            #expect(fixture.server["Loose/In.txt"]?.contents == Data("inside".utf8))
        } else {
            #expect(fixture.server[name ?? "Loose.txt"]?.contents == (moved == .editedFile ? fixture.edit : Data("loose".utf8)))
        }
    }

    @Test func anEditMovedIntoATrashedFolderIsNotTrashedUnlessItIsUploaded() async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }

        let answer = try await fixture.withEdit {
            try await fixture.answer(to: [.parentItemIdentifier, .contents], of: fixture.storedItem(looseID), in: .init(folderID), contents: $0, shownAt: ".Trash/Folder")
        }

        #expect((answer.error as? NSFileProviderError)?.code == .insufficientQuota)
        #expect(fixture.server["Loose.txt"]?.contents == Data("loose".utf8))
    }

    enum LostAnswer: CaseIterable {
        case trashIsNotListed, trashLacksTheItem, itemIsNotListed

        func reply(to request: DAVServerMock.Request) -> DAVServerMock.Reply? {
            guard request.method == "PROPFIND", let trash = request.path.range(of: "/trash", options: .backwards), request.path.contains("/trashbin/") else { return nil }
            let listsItem = request.path[trash.upperBound...].count > 1
            switch self {
                case .trashIsNotListed where !listsItem, .itemIsNotListed where listsItem:
                    return DAVServerMock.davError(503, "ServiceUnavailable")
                case .trashLacksTheItem where !listsItem:
                    let root = "<d:response><d:href>\(request.path)/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                    return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Data("<?xml version=\"1.0\"?><d:multistatus xmlns:d=\"DAV:\">\(root)</d:multistatus>".utf8))
                default:
                    return nil
            }
        }
    }

    /// The edit is on the server and the item in its trash, but macOS was told of a failure and repeats the request.
    @Test(arguments: LostAnswer.allCases, [NSFileProviderItemIdentifier.trashContainer, .init(folderID)])
    func anEditWhoseDeletionWasNotConfirmedIsDoneWithTheNextAttempt(lost: LostAnswer, parent: NSFileProviderItemIdentifier) async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        fixture.showEverything(at: ".Trash/Item")
        fixture.server.answer { lost.reply(to: $0) }

        try await fixture.withEdit { (url: URL) async throws in
            #expect(await fixture.send([.contents, .parentItemIdentifier], of: looseID, name: "Loose.txt", in: parent, contents: url).error != nil)
            fixture.server.answer(with: nil)
            let writes = fixture.writes
            let repeated = await fixture.send([.contents, .parentItemIdentifier], of: looseID, name: "Loose.txt", in: parent, contents: url)

            #expect(repeated.error == nil)
            #expect(repeated.parent == NSFileProviderItemIdentifier.trashContainer.rawValue)
            #expect(fixture.writes == writes)
        }
        for _ in 1 ... 2 where fixture.server["Loose.txt"] == nil {
            _ = try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(looseID), in: .rootContainer)
        }
        #expect(fixture.server["Loose.txt"]?.contents == fixture.edit)
    }

    /// Somebody restored the item meanwhile, saved something else, and deleted it again. The edit is only on this Mac then.
    @Test(arguments: ["other", "somebody"])
    func anEditTheTrashNoLongerHasIsKept(theirs: String) async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        fixture.showEverything(at: ".Trash/Item")
        fixture.server.answer { LostAnswer.itemIsNotListed.reply(to: $0) }

        try await fixture.withEdit { (url: URL) async throws in
            #expect(await fixture.send([.contents, .parentItemIdentifier], of: looseID, name: "Loose.txt", in: .trashContainer, contents: url).error != nil)
            fixture.server.answer(with: nil)
            let kit = fixture.server.kit, account = fixture.server.account
            let listing = await kit.listingTrashAsync(showHiddenFiles: true, account: account.ncKitAccount)
            let name = try #require(listing.items?.first { $0.trashbinFileName == "Loose.txt" }?.fileName)
            #expect(await kit.restoreFromTrash(filename: name, account: account, options: .init(), taskHandler: { _ in }).error == .success)
            // As long as the edit in one case.
            let contents = theirs == "somebody" ? Data(repeating: 0x2E, count: fixture.edit.count) : Data(theirs.utf8)
            fixture.server["Loose.txt"]?.contents = contents
            fixture.server["Loose.txt"]?.etag = "theirs"
            #expect(await kit.delete(remotePath: account.davFilesUrl + "/Loose.txt", account: account, options: .init(), taskHandler: { _ in }).error == .success)

            let repeated = await fixture.send([.contents, .parentItemIdentifier], of: looseID, name: "Loose.txt", in: .trashContainer, contents: url)

            #expect((repeated.error as? NSFileProviderError)?.code == .cannotSynchronize)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.inTrash])
            #expect(fixture.server.trashedContents.contains(contents))
        }
    }

    /// Whether the edit is on the server cannot be said, so macOS keeps it, and does not repeat it, until the item is restored.
    @Test func anEditThatCannotBeProvenInTheTrashWaitsThere() async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        fixture.showEverything(at: ".Trash/Item")
        fixture.server.answer { LostAnswer.trashIsNotListed.reply(to: $0) }

        try await fixture.withEdit { (url: URL) async throws in
            #expect(await fixture.send([.contents, .parentItemIdentifier], of: looseID, name: "Loose.txt", in: .init(folderID), contents: url).error != nil)
            let repeated = await fixture.send([.contents, .parentItemIdentifier], of: looseID, name: "Loose.txt", in: .init(folderID), contents: url)
            #expect((repeated.error as? NSFileProviderError)?.code == .cannotSynchronize)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.inTrash])
        }
    }

    /// The server takes neither the edit nor the move. macOS holds both while the item is in the Trash, wherever it is there.
    @Test(arguments: [looseID, UnknownItemFixture.identifier(46)], [NSFileProviderItemIdentifier.rootContainer, .init(folderID)])
    func anEditMadeInTheTrashWaitsWhenItsFileIsMovedThere(identifier: String, restored: NSFileProviderItemIdentifier) async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        let isNested = identifier != looseID
        let name = isNested ? "In.txt" : "Loose.txt"
        #expect(try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(isNested ? looseFolderID : looseID), in: .trashContainer).error == nil)
        fixture.showEverything(at: ".Trash/Item")
        let writes = fixture.writes

        try await fixture.withEdit { (url: URL) async throws in
            let moved = await fixture.send([.contents, .parentItemIdentifier], of: identifier, name: name, in: .init(folderID), contents: url)
            #expect((moved.error as? NSFileProviderError)?.code == .cannotSynchronize)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.inTrash])
            #expect(fixture.writes == writes)

            // Alone, or with the folder it was moved into.
            fixture.showEverything(at: "Item")
            if restored == .init(folderID) {
                #expect(try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(folderID), in: .rootContainer).error == nil)
            }
            #expect(await fixture.send([.contents, .parentItemIdentifier], of: identifier, name: name, in: restored, contents: url, version: "v1").error == nil)
        }
        #expect(fixture.server[(restored == .rootContainer ? "" : "Folder/") + name]?.contents == fixture.edit)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The upload before the deletion can take long.
    @Test(arguments: [false, true])
    func nothingIsDeletedWhenTheFolderIsTakenOutMeanwhile(isEdited: Bool) async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        let folderPath = OSAllocatedUnfairLock(initialState: ".Trash/Folder")
        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test").appending(path: folderPath.withLock { $0 }) }
        fixture.server.run { request in
            if request.method == (isEdited ? "PUT" : "PROPFIND") { folderPath.withLock { $0 = "Folder" } }
        }
        let deletions = fixture.server.requests(method: "DELETE").count

        try await fixture.withEdit { (url: URL) async throws in
            func move() async -> (any Error)? {
                await fixture.send(isEdited ? [.contents, .parentItemIdentifier] : .parentItemIdentifier, of: looseID, name: "Loose.txt", in: .init(folderID), contents: url).error
            }
            #expect(await isRepeated(move()))
            #expect(fixture.server.requests(method: "DELETE").count == deletions)
            #expect(fixture.server["Loose.txt"]?.contents == (isEdited ? fixture.edit : Data("loose".utf8)))

            #expect(try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(folderID), in: .rootContainer).error == nil)
            for _ in 1 ... 4 where await move() != nil {
                try await fixture.recordItems()
            }
        }
        #expect(fixture.server["Folder/Loose.txt"]?.contents == (isEdited ? fixture.edit : Data("loose".utf8)))
        #expect(fixture.server.requests(method: "DELETE").count == deletions)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The database has the folder in the Trash until its restore succeeded.
    @Test(arguments: [nil, "Folder"], [NSFileProviderItemFields.parentItemIdentifier, [.parentItemIdentifier, .contents]])
    func anItemMovedIntoAFolderBeingRestoredIsNotTrashed(location: String?, fields: NSFileProviderItemFields) async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        let writes = fixture.writes

        let answer = try await fixture.withEdit {
            try await fixture.answer(to: fields, of: fixture.storedItem(looseID), in: .init(folderID), contents: fields.contains(.contents) ? $0 : nil, shownAt: location)
        }

        #expect(isRepeated(answer.error))
        #expect(fixture.server["Loose.txt"]?.contents == Data("loose".utf8))
        #expect(fixture.writes == writes)
    }

    /// The server has the item in a folder again, and macOS still shows it in the Trash.
    @Test(arguments: [NSFileProviderItemIdentifier.trashContainer, .init(folderID)], [NSFileProviderItemFields.filename, .contents])
    func aChangeOfWhatTheServerRestoredReachesItsFolder(outdatedParent: NSFileProviderItemIdentifier, field: NSFileProviderItemFields) async throws {
        let fixture = try await UnknownItemFixture.withTrashedFolder()
        defer { fixture.finish() }
        let isRename = field == .filename

        let answer = try await fixture.withEdit {
            try await fixture.answer(to: field, of: fixture.storedItem(looseID), name: isRename ? "Other.txt" : nil, in: outdatedParent, contents: isRename ? nil : $0)
        }

        #expect(answer.error == nil)
        #expect(answer.item?.parentItemIdentifier == .rootContainer)
        #expect(fixture.server[isRename ? "Other.txt" : "Loose.txt"]?.contents == (isRename ? Data("loose".utf8) : fixture.edit))
    }

    /// Something answers in place of the server.
    @Test(arguments: [503, 404])
    func anItemStaysWhenTheServerDoesNotSayWhetherItHasATrash(status: Int) async throws {
        let fixture = try await UnknownItemFixture.withItems(offersTrash: true)
        defer { fixture.finish() }
        fixture.server.answer { $0.path.hasSuffix("/cloud/capabilities") ? .page(status) : nil }

        let answer = try await fixture.answer(to: .parentItemIdentifier, of: fixture.storedItem(reportID), in: .trashContainer)

        #expect((answer.error as? NSFileProviderError)?.code == .serverUnreachable)
        #expect(fixture.writes.isEmpty)
    }

    enum FailedCheck: CaseIterable {
        case fileIsGone, serverIsUnreachable, rowIsDeleted
    }

    @Test(arguments: FailedCheck.allCases)
    func anItemThatCannotBeCheckedGetsNoNewNameForTheTrash(check: FailedCheck) async throws {
        let fixture = try await UnknownItemFixture.withItems(offersTrash: true)
        defer { fixture.finish() }
        let item = try fixture.storedItem(reportID)
        switch check {
            case .fileIsGone: fixture.server["Folder/Report.txt"] = nil
            case .serverIsUnreachable: fixture.server.answer { $0.method == "PROPFIND" ? .offline : nil }
            case .rowIsDeleted: fixture.manager.deleteItemMetadata(ocId: reportID)
        }

        let answer = await fixture.answer(to: [.filename, .parentItemIdentifier], of: item, name: "Report 2.txt", in: .trashContainer)

        #expect(answer.item == nil)
        if check == .serverIsUnreachable {
            #expect((answer.error as? NSFileProviderError)?.code == .serverUnreachable)
        } else {
            #expect(isRepeated(answer.error))
        }
        #expect(fixture.writes.isEmpty)
    }
}
