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

private let reportID = UnknownItemFixture.identifier(42)
private let folderID = UnknownItemFixture.identifier(41)

private extension NSFileProviderError.Code {
    /// `localVersionConflictingWithServer`, which macOS 26 names.
    static let conflictWithServer = -2015
}

private struct Answer {
    let item: Item?
    let error: (any Error)?

    var code: NSFileProviderError.Code? {
        (error as? NSFileProviderError)?.code
    }

    var isRetried: Bool {
        (error as? CocoaError)?.code == .fileWriteUnknown || code == .serverUnreachable
    }
}

private extension UnknownItemFixture {
    func modify(
        _ identifier: String = reportID,
        to name: String,
        in parent: String = folderID,
        fields: NSFileProviderItemFields,
        contents: Data? = nil,
        baseVersion: String = "v1",
        modifiedAt: Date? = nil,
        options: NSFileProviderModifyItemOptions = []
    ) async throws -> Answer {
        let url = try contents.map(Self.temporaryFile)
        defer { url.map { try? FileManager.default.removeItem(at: $0) } }
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, name, in: .init(parent), contentType: .data, modifiedAt: modifiedAt),
                baseVersion: .init(contentVersion: Data(baseVersion.utf8), metadataVersion: Data()),
                changedFields: fields,
                contents: url,
                options: options,
                request: NSFileProviderRequest()
            ) { item, _, _, error in answer(Answer(item: item as? Item, error: error)) }
        }
    }

    func createFolder(_ name: String, in parent: String = NSFileProviderItemIdentifier.rootContainer.rawValue) async throws -> Answer {
        await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate("template-" + name, name, in: .init(parent), contentType: .folder), fields: [.filename], contents: nil, request: NSFileProviderRequest()
            ) { item, _, _, error in answer(Answer(item: item as? Item, error: error)) }
        }
    }

    func createFile(_ name: String, contents: Data, in parent: String = folderID, modifiedAt: Date? = nil) async throws -> Answer {
        let url = try Self.temporaryFile(contents)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate("template-" + name, name, in: .init(parent), contentType: .data, modifiedAt: modifiedAt),
                fields: [.contents, .filename],
                contents: url,
                request: NSFileProviderRequest()
            ) { item, _, _, error in answer(Answer(item: item as? Item, error: error)) }
        }
    }

    static func temporaryFile(_ contents: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: url)
        return url
    }

    /// The deletion of a file the user removed at once, or of a folder.
    func delete(_ identifier: String = reportID, version: String) async -> Answer {
        let error = await delete(identifier, baseVersion: Data(version.utf8))
        return Answer(item: (error as? NSFileProviderError)?.userInfo[NSFileProviderErrorItemKey] as? Item, error: error)
    }

    func moveToTrash(_ identifier: String = reportID, name: String = "Report.txt", fields: NSFileProviderItemFields = [.parentItemIdentifier], version: String) async throws -> Answer {
        try await modify(identifier, to: name, in: NSFileProviderItemIdentifier.trashContainer.rawValue, fields: fields, baseVersion: version)
    }

    /// macOS lists the top-level folder and the ones given, as when the user opens them.
    func browse(_ folders: String..., startingAt first: String? = folderID) async throws {
        for identifier in [NSFileProviderItemIdentifier.rootContainer.rawValue] + [first].compactMap(\.self) + folders {
            let enumerator = try provider.enumerator(for: .init(identifier), request: NSFileProviderRequest())
            defer { enumerator.invalidate() }
            var page: NSFileProviderPage? = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
            while let current = page {
                let observer = PageObserver()
                enumerator.enumerateItems(for: observer, startingAt: current)
                page = try #require(await nextTestValue(from: observer.pages)).get()
            }
        }
        // The marks of a page follow its hand-over on the main actor.
        await MainActor.run {}
    }

    /// macOS asks for the changes since `anchor`, and accepts them.
    func receiveChanges(since anchor: Date) async throws -> [String] {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: anchor, storeIdentity: manager.storeIdentity))
        let changes = try await observer.identifiers()
        await MainActor.run {}
        return changes
    }

    @discardableResult
    func list(_ path: String) async throws -> RemoteReadResult {
        let listing = await Enumerator.readServerUrl(
            server.account.davFilesUrl + path, account: server.account, remoteInterface: server.kit, dbManager: manager, log: FileProviderLogMock()
        )
        try #require(listing.error == nil)
        return listing
    }

    func ignore(_ patterns: String...) {
        provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: patterns, log: FileProviderLogMock())
    }

    func questions() async throws -> [PendingQuestion] {
        let actions: PendingActions? = await Self.waitForAnswer { answer in provider.getPendingActions { answer($0) } }
        return try #require(actions).questions
    }

    var deletions: Int {
        server.requests(method: "DELETE").count
    }

    var downloads: Int {
        server.requests(method: "GET").count { $0.path.contains("/remote.php/") }
    }
}

private extension Item {
    var version: String {
        String(decoding: itemVersion.contentVersion, as: UTF8.self)
    }
}

private final class PageObserver: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    let (pages, continuation) = AsyncStream<Result<NSFileProviderPage?, any Error>>.makeStream()

    func didEnumerate(_: [any NSFileProviderItemProtocol]) {}
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { continuation.yield(.success(nextPage)) }
    func finishEnumeratingWithError(_ error: any Error) { continuation.yield(.failure(error)) }
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    // MARK: - Files

    enum Removal: CaseIterable {
        case delete, trash, renameAndTrash
    }

    private static func remove(_ fixture: UnknownItemFixture, _ removal: Removal, _ identifier: String = reportID, version: String) async throws -> Answer {
        switch removal {
            case .delete: await fixture.delete(identifier, version: version)
            case .trash: try await fixture.moveToTrash(identifier, version: version)
            case .renameAndTrash: try await fixture.moveToTrash(identifier, name: "Other.txt", fields: [.parentItemIdentifier, .filename], version: version)
        }
    }

    @Test(arguments: Removal.allCases, [false, true])
    func aFileChangedOnTheServerIsNotDeleted(removal: Removal, isKnown: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        if isKnown {
            try await fixture.browse()
        }
        fixture.server["Folder/Report.txt"]?.etag = "v2"
        fixture.server["Folder/Report.txt"]?.contents = Data("a colleague's text".utf8)

        let refusal = try await Self.remove(fixture, removal, version: "v1")

        #expect(refusal.code == (removal == .delete ? .deletionRejected : nil))
        #expect((refusal.error == nil) == (removal != .delete))
        let returned = try #require(refusal.item)
        #expect(returned.version == "v2")
        #expect(returned.parentItemIdentifier.rawValue == folderID)
        #expect(returned.filename == "Report.txt")
        #expect(returned.documentSize == 18)
        #expect(fixture.deletions == 0)
        #expect(fixture.server.requests(method: "MOVE").isEmpty)
        #expect(fixture.file != nil)

        // The user has now seen the colleague's version.
        #expect(await fixture.delete(version: returned.version).error == nil)
        #expect(fixture.server.requests(method: "DELETE").map { $0.headers["If-Match"] } == ["\"v2\""])
        #expect(fixture.file == nil)
    }

    @Test func anUnchangedFileIsDeleted() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()

        #expect(await fixture.delete(version: "v1").error == nil)

        #expect(fixture.server.requests(method: "DELETE").map { $0.headers["If-Match"] } == ["\"v1\""])
    }

    @Test func anUnchangedFileIsMovedToTheTrash() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()

        _ = try await fixture.moveToTrash(version: "v1")

        #expect(fixture.server.requests(method: "DELETE").map { $0.headers["If-Match"] } == ["\"v1\""])
        #expect(fixture.file == nil)
    }

    @Test func deletingAFileAlreadyGoneSucceeds() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.server["Folder/Report.txt"] = nil

        #expect(await fixture.delete(version: "v1").error == nil)
        #expect(fixture.deletions == 0)
    }

    /// The change happens after the comparison.
    @Test func aChangeRightBeforeTheDeletionIsKept() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.server.answer { $0.method == "DELETE" ? DAVServerMock.davError(412, "PreconditionFailed") : nil }

        #expect(await fixture.delete(version: "v1").isRetried)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.deleted == false)
    }

    enum NewETag: CaseIterable {
        case sameChecksum, sameUploadTime, newUploadTime, newChecksum, newChecksumSameUploadTime, nothingListed

        var isSameContents: Bool {
            self == .sameChecksum || self == .sameUploadTime
        }
    }

    /// A lock changes the ETag. Size and date are the same in every case.
    @Test(arguments: NewETag.allCases)
    func onlyChangedContentsRefuseADeletion(change: NewETag) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let listsChecksum = [.sameChecksum, .newChecksum, .newChecksumSameUploadTime].contains(change)
        let listsUploadTime = [.sameUploadTime, .newUploadTime, .newChecksumSameUploadTime].contains(change)
        fixture.server["Folder/Report.txt"]?.checksum = listsChecksum ? "SHA1:aa MD5:bb" : nil
        fixture.server["Folder/Report.txt"]?.uploadTime = listsUploadTime ? 1_700_000_100 : nil
        try await fixture.browse()
        fixture.server["Folder/Report.txt"]?.etag = "locked"
        if [.newChecksum, .newChecksumSameUploadTime].contains(change) {
            fixture.server["Folder/Report.txt"]?.checksum = "SHA1:cc"
        }
        if change == .newUploadTime {
            fixture.server["Folder/Report.txt"]?.uploadTime = 1_700_000_200
        }

        let answer = await fixture.delete(version: "v1")

        #expect(answer.code == (change.isSameContents ? nil : .deletionRejected))
        #expect(fixture.server.requests(method: "DELETE").map { $0.headers["If-Match"] } == (change.isSameContents ? ["\"locked\""] : []))
    }

    /// The database still holds the checksum and times of the version before the upload.
    @Test func aFileUploadedHereAndThenLockedIsDeleted() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        let uploaded = try #require(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8), modifiedAt: Date(timeIntervalSince1970: 1_700_000_000.5)).item)
        fixture.server["Folder/Report.txt"]?.etag = "locked"

        #expect(await fixture.delete(version: uploaded.version).error == nil)
        #expect(fixture.file == nil)
    }

    /// The edit never arrived, and a colleague's did.
    @Test func deletingAFileWithAPendingEditKeepsAColleaguesVersion() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8)).error != nil)
        fixture.server.answer(with: nil)
        fixture.server["Folder/Report.txt"]?.etag = "v2"

        let refusal = await fixture.delete(version: "v1")

        #expect(refusal.code == .deletionRejected)
        #expect(refusal.item?.version == "v2")
        #expect(fixture.file != nil)
        #expect(await fixture.delete(version: "v2").error == nil)
        #expect(fixture.file == nil)
    }

    // MARK: - Folders

    enum FolderChange {
        case newFile, changedFile, newFolder, changedFileInSubfolder, movedFile

        static let allCases: [FolderChange] = [.newFile, .changedFile, .newFolder, .changedFileInSubfolder]
    }

    private static func apply(_ change: FolderChange, to server: DAVServerMock) {
        server["Folder"]?.etag = "folder-2"
        switch change {
            case .newFile: server["Folder/New.txt"] = .init(number: 45, etag: "n")
            case .changedFile: server["Folder/Report.txt"]?.etag = "v2"
            case .newFolder: server["Folder/New"] = .init(number: 45, directory: true, etag: "n")
            case .changedFileInSubfolder:
                server["Folder/Sub"]?.etag = "sub-2"
                server["Folder/Sub/Deep.txt"]?.etag = "deep-2"
            case .movedFile: server.move("Plan.txt", to: "Folder/Plan.txt")
        }
        server[""]?.etag = "root-2"
    }

    /// Without a trash on the server, macOS does not offer the move to it.
    private static let folderRemovals = [(Removal.delete, false), (.delete, true), (.trash, true)]

    private static func removeFolder(_ fixture: UnknownItemFixture, _ removal: Removal, version: String) async throws -> Answer {
        removal == .delete
            ? await fixture.delete(folderID, version: version)
            : try await fixture.moveToTrash(folderID, name: "Folder", version: version)
    }

    /// macOS gets the folder back in the server's version, and nothing was deleted.
    private static func expectRefusal(_ answer: Answer, _ removal: Removal, version: String, in fixture: UnknownItemFixture, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(answer.code == (removal == .delete ? .deletionRejected : nil), sourceLocation: sourceLocation)
        #expect((answer.error == nil) == (removal != .delete), sourceLocation: sourceLocation)
        #expect(answer.item?.version == version, sourceLocation: sourceLocation)
        #expect(answer.item?.parentItemIdentifier == .rootContainer, sourceLocation: sourceLocation)
        #expect(fixture.deletions == 0, sourceLocation: sourceLocation)
        #expect(fixture.server["Folder"] != nil, sourceLocation: sourceLocation)
    }

    /// The mock server does not list its trash, so there the answer after the deletion says nothing.
    private static func expectDeletion(_ answer: Answer, _ removal: Removal, in fixture: UnknownItemFixture, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(answer.error == nil || removal == .trash, sourceLocation: sourceLocation)
        #expect(fixture.deletions == 1, sourceLocation: sourceLocation)
        #expect(fixture.server["Folder"] == nil, sourceLocation: sourceLocation)
    }

    /// The database knows everything the server has, and macOS still has the folder in the version before.
    private static func learnColleaguesFile(_ fixture: UnknownItemFixture, isReconciled: Bool) async throws {
        fixture.server["Folder"]?.etag = "folder-2"
        fixture.server["Folder/New.txt"] = .init(number: 45, etag: "n")
        try await fixture.recordItems()
        if isReconciled {
            fixture.manager.recordScannedRemoteStates([folderID: "folder-2|RGDNVWCK"], forgetting: [])
        }
    }

    /// Whatever the database knows.
    @Test(arguments: folderRemovals)
    func aFolderInTheVersionMacOSNamesIsDeleted(removal: Removal, offersTrash: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: offersTrash)
        defer { fixture.finish() }
        fixture.server["Folder/Never opened"] = .init(number: 43, directory: true, etag: "never-1")
        try await fixture.browse()
        fixture.server["Folder"]?.etag = "folder-2"
        fixture.server["Folder/New.txt"] = .init(number: 45, etag: "n")
        let readsBefore = fixture.server.requests(method: "PROPFIND").count

        try await Self.expectDeletion(Self.removeFolder(fixture, removal, version: "folder-2"), removal, in: fixture)
        if removal == .delete {
            #expect(fixture.server.requests(method: "PROPFIND").dropFirst(readsBefore).map { $0.headers["Depth"] } == ["0"])
        }
    }

    /// The deletion could not be undone, so it does not help that the database knows the server's version.
    @Test(arguments: [false, true], [false, true])
    func withoutAConfirmedTrashOnlyTheNamedVersionIsDeleted(isReconciled: Bool, capabilitiesFail: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: capabilitiesFail)
        defer { fixture.finish() }
        if capabilitiesFail {
            fixture.server.answer { $0.path.hasSuffix("/cloud/capabilities") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        }
        try await fixture.browse()
        try await Self.learnColleaguesFile(fixture, isReconciled: isReconciled)

        try await Self.expectRefusal(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, version: "folder-2", in: fixture)
        try await Self.expectDeletion(Self.removeFolder(fixture, .delete, version: "folder-2"), .delete, in: fixture)
    }

    @Test func withoutATrashNothingIsMovedThere() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()

        #expect(try await Self.removeFolder(fixture, .trash, version: "folder-1").error != nil)
        #expect(fixture.deletions == 0)
    }

    enum Delivery: CaseIterable {
        /// Only the database learns of the change.
        case scan
        /// macOS receives the change before it asks for the first time.
        case reported
        /// macOS asks while there is no connection, receives the change, and the extension starts again.
        case failedAttemptAndRestart
    }

    /// macOS names the version the folder had when the user deleted it, however often it asks and whatever it received since.
    @Test(arguments: FolderChange.allCases + [.movedFile], [Removal.delete, .trash])
    func aFolderChangedAfterItsDeletionIsKept(change: FolderChange, removal: Removal) async throws {
        for (delivery, isReconciled) in Delivery.allCases.flatMap({ [($0, false), ($0, true)] }) {
            var fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            fixture.server["Plan.txt"] = .init(number: 46, etag: "plan-1")
            fixture.server["Folder/Sub"] = .init(number: 43, directory: true, etag: "sub-1")
            fixture.server["Folder/Sub/Deep.txt"] = .init(number: 44, etag: "deep-1")
            let start = Date()
            try await fixture.browse(UnknownItemFixture.identifier(43))
            if delivery == .failedAttemptAndRestart {
                fixture.server.answer { _ in DAVServerMock.davError(503, "ServiceUnavailable") }
                #expect(try await Self.removeFolder(fixture, removal, version: "folder-1").error != nil)
                fixture.server.answer(with: nil)
            }
            Self.apply(change, to: fixture.server)
            if delivery == .scan {
                try await fixture.list("")
                try await fixture.list("/Folder")
                try await fixture.list("/Folder/Sub")
            } else {
                _ = try await fixture.receiveChanges(since: start)
            }
            if isReconciled {
                fixture.manager.recordScannedRemoteStates([folderID: "folder-2|RGDNVWCK"], forgetting: [])
            }
            if delivery == .failedAttemptAndRestart {
                fixture = try UnknownItemFixture(restarting: fixture)
            }

            // The second time macOS did not receive the refusal.
            for _ in 1 ... 2 {
                try await Self.expectRefusal(Self.removeFolder(fixture, removal, version: "folder-1"), removal, version: "folder-2", in: fixture)
            }
            try await Self.expectDeletion(Self.removeFolder(fixture, removal, version: "folder-2"), removal, in: fixture)
        }
    }

    enum OwnFile: CaseIterable {
        case uploaded
        /// macOS did not receive the answer to the upload.
        case uploadedWithoutAnswer
        /// The server has the file, and an edit of it waits here.
        case editRefused
    }

    /// The user saw his file somewhere else, although nobody changed its contents.
    @Test(arguments: OwnFile.allCases, [false, true])
    func aFileOfThisMacMovedThereMeanwhileKeepsTheFolder(file: OwnFile, isReconciled: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()
        let created = try await fixture.createFile("Plan.txt", contents: Data("plan".utf8), in: NSFileProviderItemIdentifier.rootContainer.rawValue)
        let plan = try #require(created.item)
        try await fixture.recordItems()
        switch file {
            case .uploaded: break
            case .uploadedWithoutAnswer:
                try await fixture.manager.database.writer.write { try $0.execute(sql: "UPDATE itemMetadata SET reportedRevision = NULL WHERE ocId = ?", arguments: [plan.metadata.ocId]) }
            case .editRefused:
                fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
                #expect(try await fixture.modify(plan.metadata.ocId, to: "Plan.txt", in: NSFileProviderItemIdentifier.rootContainer.rawValue, fields: .contents, contents: Data("edit".utf8), baseVersion: plan.version).error != nil)
                fixture.server.answer(with: nil)
        }
        fixture.server.move("Plan.txt", to: "Folder/Plan.txt")
        fixture.server["Folder"]?.etag = "folder-2"
        try await fixture.recordItems()
        try #require(fixture.manager.itemMetadata(ocId: plan.metadata.ocId)?.serverUrl.hasSuffix("/Folder") == true)
        if isReconciled {
            fixture.manager.recordScannedRemoteStates([folderID: "folder-2|RGDNVWCK"], forgetting: [])
        }

        try await Self.expectRefusal(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, version: "folder-2", in: fixture)
        #expect(fixture.server["Folder/Plan.txt"]?.contents == Data("plan".utf8))
    }

    enum WaitingEdit: CaseIterable {
        case refused, awaitingListing, running
    }

    /// macOS received the file only in a batch of changes, so nothing marked it.
    @Test(arguments: WaitingEdit.allCases)
    func aColleaguesFileWithAWaitingEditMovedThereMeanwhileKeepsTheFolder(edit: WaitingEdit) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        let start = Date()
        try await fixture.browse()
        let plan = UnknownItemFixture.identifier(45)
        fixture.server["Plan.txt"] = .init(number: 45, etag: "plan-1", contents: Data("plan".utf8))
        fixture.server[""]?.etag = "root-2"
        try #require(try await fixture.receiveChanges(since: start).contains(plan))
        if edit == .refused {
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
            #expect(try await fixture.modify(plan, to: "Plan.txt", in: NSFileProviderItemIdentifier.rootContainer.rawValue, fields: .contents, contents: Data("edit".utf8), baseVersion: "plan-1").error != nil)
            fixture.server.answer(with: nil)
        } else {
            let attempt = try #require(try fixture.manager.uploads.beginContentUpload(ocId: plan, destinationURL: fixture.server.account.davFilesUrl + "/Plan.txt", baseVersion: Data("plan-1".utf8)))
            if edit == .awaitingListing {
                fixture.manager.uploads.recordUploadFailure(attempt, errorDescription: "", staleLockToken: nil, awaitingReconciliation: true)
            }
        }
        try #require(fixture.manager.revisionsForTesting(ocId: plan)?.reported == nil && fixture.manager.itemMetadata(ocId: plan)?.uploaded == false)
        fixture.server.move("Plan.txt", to: "Folder/Plan.txt")
        fixture.server["Folder"]?.etag = "folder-2"
        try await fixture.recordItems()

        try await Self.expectRefusal(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, version: "folder-2", in: fixture)
        #expect(fixture.server["Folder/Plan.txt"]?.contents == Data("plan".utf8))
    }

    /// macOS then shows the state from before the change until the item is reported again.
    ///
    /// - Parameter isDownloaded: Only this Mac changed something meanwhile. The user still did not see the new file.
    @Test(arguments: [(isNew: false, isDownloaded: false), (true, false), (true, true)])
    func anOutdatedAnswerToADateIsRepaired(_ scenario: (isNew: Bool, isDownloaded: Bool)) async throws {
        let isNew = scenario.isNew
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        let start = Date()
        try await fixture.browse()
        let identifier = isNew ? UnknownItemFixture.identifier(45) : reportID
        let path = isNew ? "Folder/New.txt" : "Folder/Report.txt"
        if isNew {
            fixture.server[path] = .init(number: 45, etag: "v1")
            fixture.server["Folder"]?.etag = "folder-2"
            fixture.server[""]?.etag = "root-2"
            _ = try await fixture.receiveChanges(since: start)
        }
        let answer = try #require(try await fixture.modify(identifier, to: (path as NSString).lastPathComponent, fields: .lastUsedDate).item)
        if scenario.isDownloaded {
            fixture.manager.setMaterializationStates([(ocId: identifier, downloaded: true, visitedDirectory: nil)])
        } else {
            fixture.server[path]?.etag = "v2"
        }
        fixture.server["Folder"]?.etag = "folder-3"
        fixture.server[""]?.etag = "root-3"
        try #require(try await fixture.receiveChanges(since: start).contains(identifier))
        // An anchor names whole seconds.
        try await Task.sleep(for: .seconds(1.1))
        let delivered = Date()
        try #require(try await !fixture.receiveChanges(since: delivered).contains(identifier))

        await FileProviderExtension.markReported(answer, changedFields: .lastUsedDate, error: nil, dbManager: fixture.manager)

        #expect(try await fixture.receiveChanges(since: delivered).contains(identifier))
        try await Self.expectRefusal(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, version: "folder-3", in: fixture)
    }

    /// Nothing marked the file, but its row says that it was uploaded here.
    @Test(arguments: [false, true])
    func anUploadWithoutAnswerDoesNotKeepItsFolder(isReconciled: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()
        let created = try await fixture.createFile("New.txt", contents: Data("new".utf8))
        let new = try #require(created.item).metadata.ocId
        try await fixture.manager.database.writer.write { try $0.execute(sql: "UPDATE itemMetadata SET reportedRevision = NULL WHERE ocId = ?", arguments: [new]) }
        fixture.server["Folder"]?.etag = "folder-2"
        try await fixture.recordItems()
        if isReconciled {
            fixture.manager.recordScannedRemoteStates([folderID: "folder-2|RGDNVWCK"], forgetting: [])
        }

        try await Self.expectDeletion(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, in: fixture)
    }

    /// macOS sends dates by itself, also for what it received while the deletion waits.
    @Test(arguments: [NSFileProviderItemFields.lastUsedDate, .contentModificationDate], [false, true])
    func aDateMacOSSendsDoesNotMeanThatTheUserSawTheItem(field: NSFileProviderItemFields, isNew: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        let subfolder = UnknownItemFixture.identifier(43)
        if !isNew {
            fixture.server["Sub"] = .init(number: 43, directory: true, etag: "sub-1")
        }
        let start = Date()
        try await fixture.browse()
        if !isNew {
            try await fixture.browse(subfolder)
            fixture.server["Sub"] = nil
        }
        fixture.server["Folder/Sub"] = .init(number: 43, directory: true, etag: "sub-1")
        fixture.server["Folder"]?.etag = "folder-2"
        fixture.server[""]?.etag = "root-2"
        _ = try await fixture.receiveChanges(since: start)
        try #require(fixture.manager.itemMetadata(ocId: subfolder)?.serverUrl.hasSuffix("/Folder") == true)

        #expect(try await fixture.modify(subfolder, to: "Sub", fields: field, baseVersion: "sub-1").error == nil)

        try await Self.expectRefusal(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, version: "folder-2", in: fixture)
    }

    /// Nobody here saw what is in it, so its version is all macOS was given.
    @Test(arguments: [Removal.delete, .trash], [false, true])
    func aFolderNeverOpenedIsDeletedOnlyInTheVersionMacOSNames(removal: Removal, isListedMeanwhile: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse(startingAt: nil)
        fixture.server["Folder"]?.etag = "folder-2"
        fixture.server["Folder/New.txt"] = .init(number: 45, etag: "n")
        if isListedMeanwhile {
            try await fixture.list("")
        }

        try await Self.expectRefusal(Self.removeFolder(fixture, removal, version: "folder-1"), removal, version: "folder-2", in: fixture)
        try await Self.expectDeletion(Self.removeFolder(fixture, removal, version: "folder-2"), removal, in: fixture)
    }

    /// The user only sees that it is there.
    @Test(arguments: [false, true])
    func aChangedSubfolderNeverOpenedKeepsTheFolder(isChanged: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        fixture.server["Folder/Sub"] = .init(number: 43, directory: true, etag: "sub-1")
        fixture.server["Folder/Sub/Deep.txt"] = .init(number: 44, etag: "deep-1")
        try await fixture.browse()
        fixture.server["Folder"]?.etag = "folder-2"
        if isChanged {
            fixture.server["Folder/Sub"]?.etag = "sub-2"
            fixture.server["Folder/Sub/New.txt"] = .init(number: 45, etag: "n")
        }
        try await fixture.recordItems()

        let answer = try await Self.removeFolder(fixture, .delete, version: "folder-1")

        if isChanged {
            Self.expectRefusal(answer, .delete, version: "folder-2", in: fixture)
        } else {
            Self.expectDeletion(answer, .delete, in: fixture)
        }
    }

    /// The version of the folder changes with each of these, and macOS has not received the new one yet.
    @Test(arguments: [Removal.delete, .trash], [false, true])
    func aFolderNobodyElseTouchedIsDeletedAtOnce(removal: Removal, isReconciled: Bool) async throws {
        var fixture = UnknownItemFixture(offersTrash: true, locks: true)
        defer { fixture.finish() }
        fixture.server.setChangesFolders()
        for name in ["Folder/Moved.txt", "Folder/Document.docx", "Folder/Doc.rtfd/TXT.rtf", "Folder/Doc.rtfd", "Folder/Sub", "Folder/Sub/Deep.txt"].enumerated() {
            fixture.server[name.element] = .init(number: 60 + name.offset, directory: !name.element.contains(".") || name.element.hasSuffix("rtfd"), etag: "own-1", contents: Data("server".utf8))
        }
        let start = Date()
        try await fixture.browse(UnknownItemFixture.identifier(64))
        #expect(await fixture.fetch().error == nil)
        let package: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.fetchContents(for: .init(UnknownItemFixture.identifier(63)), version: nil, request: NSFileProviderRequest()) { url, _, error in
                if let url { try? FileManager.default.removeItem(at: url) }
                answer(error)
            }
        }
        #expect(package == nil)
        #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8)).error == nil)
        #expect(try await fixture.createFile("New.txt", contents: Data("new".utf8), in: UnknownItemFixture.identifier(64)).error == nil)
        #expect(try await fixture.modify(UnknownItemFixture.identifier(60), to: "Renamed.txt", in: UnknownItemFixture.identifier(64), fields: [.filename, .parentItemIdentifier], baseVersion: "own-1").error == nil)
        #expect(try await fixture.createFile("~$cument.docx", contents: Data()).error == nil)
        #expect(fixture.server["Folder/Document.docx"]?.lockToken != nil)
        _ = try await fixture.receiveChanges(since: start)
        if isReconciled {
            fixture.manager.recordScannedRemoteStates([folderID: fixture.server["Folder"]!.etag + "|RGDNVWCK"], forgetting: [])
        }
        fixture.server["Folder/Document.docx"]?.lockToken = nil
        fixture = try UnknownItemFixture(restarting: fixture)

        try await Self.expectDeletion(Self.removeFolder(fixture, removal, version: "folder-1"), removal, in: fixture)
    }

    /// Each has a file of this Mac that macOS does not know the folder's version of.
    @Test func manyFoldersAreDeletedAtOnce() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        let numbers = Array(100 ..< 130)
        for number in numbers {
            fixture.server["\(number)"] = .init(number: number, directory: true, etag: "many-1")
        }
        try await fixture.browse()
        for number in numbers {
            let identifier = UnknownItemFixture.identifier(number)
            try fixture.materialize(identifier)
            #expect(try await fixture.createFile("New.txt", contents: Data("new".utf8), in: identifier).error == nil)
            fixture.server["\(number)"]?.etag = "many-2"
        }

        let errors = await withTaskGroup(of: Bool.self) { group in
            for number in numbers {
                group.addTask { await fixture.delete(UnknownItemFixture.identifier(number), version: "many-1").error != nil }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }

        #expect(errors == 0)
        #expect(fixture.deletions == numbers.count)
        #expect(fixture.server["100"] == nil)
    }

    @Test(arguments: FolderChange.allCases, folderRemovals)
    func aFolderChangedOnTheServerIsNotDeleted(change: FolderChange, _ scenario: (removal: Removal, offersTrash: Bool)) async throws {
        let fixture = UnknownItemFixture(offersTrash: scenario.offersTrash)
        defer { fixture.finish() }
        fixture.server["Folder/Sub"] = .init(number: 43, directory: true, etag: "sub-1")
        fixture.server["Folder/Sub/Deep.txt"] = .init(number: 44, etag: "deep-1")
        try await fixture.browse(UnknownItemFixture.identifier(43))
        Self.apply(change, to: fixture.server)

        // The second time macOS did not receive the refusal.
        for _ in 1 ... 2 {
            try await Self.expectRefusal(Self.removeFolder(fixture, scenario.removal, version: "folder-1"), scenario.removal, version: "folder-2", in: fixture)
        }
        try await Self.expectDeletion(Self.removeFolder(fixture, scenario.removal, version: "folder-2"), scenario.removal, in: fixture)
    }

    /// The database knows the file, but the user saw it somewhere else.
    @Test(arguments: [Removal.delete, .trash])
    func aKnownFileMovedIntoTheFolderKeepsIt(removal: Removal) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        fixture.server["Plan.txt"] = .init(number: 45, etag: "plan-1")
        try await fixture.browse()
        fixture.server.move("Plan.txt", to: "Folder/Plan.txt")
        fixture.server["Folder"]?.etag = "folder-2"

        try await Self.expectRefusal(Self.removeFolder(fixture, removal, version: "folder-1"), removal, version: "folder-2", in: fixture)
        #expect(fixture.server["Folder/Plan.txt"] != nil)
    }

    /// A request between the check of the folder and its deletion leaves more time for a change nobody sees.
    @Test(arguments: [false, true])
    func nothingIsAskedBetweenTheLastCheckOfAFolderAndItsDeletion(isReconciled: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()
        #expect(try await fixture.createFile("New.txt", contents: Data("new".utf8)).error == nil)
        fixture.server["Folder"]?.etag = "folder-2"
        if isReconciled {
            fixture.manager.recordScannedRemoteStates([folderID: "folder-2|RGDNVWCK"], forgetting: [])
        }
        let account = fixture.server.account.ncKitAccount
        // What was read about the server's trash expires while the folder is read.
        fixture.server.run { request in
            guard request.method == "PROPFIND", let known = await RetrievedCapabilitiesActor.shared.getCapabilities(for: account) else { return }
            await RetrievedCapabilitiesActor.shared.setCapabilities(forAccount: account, capabilities: known.capabilities, retrievedAt: .distantPast)
        }

        #expect(await fixture.delete(folderID, version: "folder-1").error == nil)
        let requests = fixture.server.requests
        let deletion = try #require(requests.firstIndex { $0.method == "DELETE" })
        #expect(requests[deletion - 1].method == "PROPFIND")
    }

    /// This Mac's own uploads change the ETags of all folders above them.
    @Test(arguments: folderRemovals, [false, true])
    func aFolderTheUserJustWorkedIn(_ scenario: (removal: Removal, offersTrash: Bool), scannedMeanwhile: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: scenario.offersTrash)
        defer { fixture.finish() }
        try await fixture.browse()
        #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8)).error == nil)
        #expect(try await fixture.createFile("New.txt", contents: Data("new".utf8)).error == nil)
        fixture.server["Folder"]?.etag = "folder-3"
        if scannedMeanwhile {
            try await fixture.recordItems()
        }

        if !scenario.offersTrash {
            try await Self.expectRefusal(Self.removeFolder(fixture, scenario.removal, version: "folder-1"), scenario.removal, version: "folder-3", in: fixture)
        }
        try await Self.expectDeletion(Self.removeFolder(fixture, scenario.removal, version: scenario.offersTrash ? "folder-1" : "folder-3"), scenario.removal, in: fixture)
    }

    /// The server notices changes on an external storage only when the folder is read, so there the named version proves nothing.
    @Test(arguments: folderRemovals, [false, true])
    func anExternalFolderIsReadBeforeItsDeletion(_ scenario: (removal: Removal, offersTrash: Bool), isBelow: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: scenario.offersTrash)
        defer { fixture.finish() }
        fixture.server["Folder"]?.isExternal = !isBelow
        fixture.server["Folder/Mount"] = .init(number: 43, directory: true, etag: "mount-1", isExternal: true)
        try await fixture.browse(UnknownItemFixture.identifier(43))
        fixture.manager.recordScannedRemoteStates([folderID: "folder-1|RGDNVWCK", UnknownItemFixture.identifier(43): "mount-1|RGDNVWCK"], forgetting: [])
        fixture.server[isBelow ? "Folder/Mount/New.txt" : "Folder/New.txt"] = .init(number: 45, etag: "n", isExternal: true)

        try await Self.expectRefusal(Self.removeFolder(fixture, scenario.removal, version: "folder-1"), scenario.removal, version: "folder-1", in: fixture)

        try await fixture.list("/Folder")
        try await fixture.list("/Folder/Mount")
        try await Self.expectDeletion(Self.removeFolder(fixture, scenario.removal, version: "folder-1"), scenario.removal, in: fixture)
    }

    @Test func withoutATrashAnExternalFolderIsDeletedOnlyInTheNamedVersion() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder"]?.isExternal = true
        try await fixture.browse()
        try await Self.learnColleaguesFile(fixture, isReconciled: true)

        try await Self.expectRefusal(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, version: "folder-2", in: fixture)
        try await Self.expectDeletion(Self.removeFolder(fixture, .delete, version: "folder-2"), .delete, in: fixture)
    }

    /// Without a trash the user must have opened it, because nothing else tells this Mac what it holds.
    @Test(arguments: [false, true])
    func anExternalFolderNeverOpened(offersTrash: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: offersTrash)
        defer { fixture.finish() }
        fixture.server["Folder"]?.isExternal = true
        try await fixture.browse(startingAt: nil)
        let readsBefore = fixture.server.requests(method: "PROPFIND").count

        if offersTrash {
            try await Self.expectDeletion(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, in: fixture)
            #expect(fixture.server.requests(method: "PROPFIND").dropFirst(readsBefore).map { $0.headers["Depth"] } == ["0", "1", "0"])
        } else {
            try await Self.expectRefusal(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, version: "folder-1", in: fixture)
            try await fixture.browse()
            try await Self.expectDeletion(Self.removeFolder(fixture, .delete, version: "folder-1"), .delete, in: fixture)
        }
    }

    // MARK: - Folders that have contents again

    private static func deleteEmptyFolder(_ fixture: UnknownItemFixture, version: String = "folder-1") async -> NSFileProviderError.Code? {
        (await fixture.delete(folderID, baseVersion: Data(version.utf8), options: []) as? NSFileProviderError)?.code
    }

    /// macOS then restores the folder with its contents and does not repeat the deletion, so nothing is left to report.
    @Test func aFolderThatHasContentsAgainIsNotDeleted() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()

        #expect(await Self.deleteEmptyFolder(fixture) == .directoryNotEmpty)

        #expect(fixture.deletions == 0)
        #expect(await fixture.lookUp(folderID).identifier == folderID)
        #expect(await fixture.lookUp().identifier == reportID)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The new version of a folder reaches macOS before what is new in it.
    @Test func whatIsNewOnlyOnTheServerKeepsAnEmptiedFolder() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()
        #expect(await fixture.delete(version: "v1").error == nil)
        fixture.server["Folder/New.txt"] = .init(number: 43, etag: "n")

        #expect(await Self.deleteEmptyFolder(fixture) == .directoryNotEmpty)

        #expect(fixture.deletions == 1)
        #expect(fixture.server["Folder/New.txt"] != nil)
    }

    @Test func aFolderIsNotTakenForEmptyWithoutAListing() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()
        #expect(await fixture.delete(version: "v1").error == nil)
        fixture.server.answer { $0.method == "PROPFIND" && $0.headers["Depth"] == "1" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

        let error = await fixture.delete(folderID, baseVersion: Data("folder-1".utf8), options: [])

        #expect(Answer(item: nil, error: error).isRetried)
        #expect(fixture.deletions == 1)
    }

    @Test(arguments: [false, true])
    func anEmptyFolderIsDeleted(isGone: Bool) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()
        #expect(await fixture.delete(version: "v1").error == nil)
        if isGone {
            fixture.server["Folder"] = nil
        }

        #expect(await fixture.delete(folderID, baseVersion: Data("folder-1".utf8), options: []) == nil)

        #expect(fixture.server["Folder"] == nil)
        #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted == true)
    }

    // MARK: - Locks

    /// The LOCK reply names the version which was locked, also when it is not the one this Mac has.
    @Test(arguments: [false, true])
    func aLockDoesNotHideAColleaguesVersion(edits: Bool) async throws {
        let fixture = UnknownItemFixture(locks: true)
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"]?.uploadTime = 1_700_000_500
        try await fixture.browse()
        fixture.server["Folder/Report.txt"]?.etag = "v2"
        fixture.server["Folder/Report.txt"]?.uploadTime = 1_800_000_000
        fixture.server["Folder/Report.txt"]?.contents = Data("theirs".utf8)
        #expect(try await fixture.createFile(".~lock.Report.txt#", contents: Data()).error == nil)
        try #require(fixture.server.requests(method: "LOCK").count == 1)

        if edits {
            #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8)).error != nil)
        } else {
            #expect(await fixture.delete(version: "v1").code == .deletionRejected)
        }

        #expect(fixture.file?.contents == Data("theirs".utf8))
        try await fixture.list("/Folder")
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.fileProviderContentVersion != "v1")
    }

    @Test func aLockOfTheKnownVersionAllowsEditsAndDeletion() async throws {
        let fixture = UnknownItemFixture(locks: true)
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"]?.uploadTime = 1_700_000_500
        try await fixture.browse()
        #expect(try await fixture.createFile(".~lock.Report.txt#", contents: Data()).error == nil)

        let saved = try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8))

        #expect(saved.error == nil)
        #expect(fixture.file?.contents == Data("mine".utf8))
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.lockToken == "files_lock/token")
    }

    enum ActionAfterLock: CaseIterable {
        case deletion, save, saveInChunks
    }

    /// Between the edit and the lock a colleague can still write.
    @Test(arguments: ActionAfterLock.allCases, [false, true])
    func aVersionWrittenRightBeforeTheLockIsNotHidden(action: ActionAfterLock, listed: Bool) async throws {
        let fixture = UnknownItemFixture(locks: true, chunkSize: action == .saveInChunks ? 10 : nil)
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"]?.uploadTime = 1_700_000_500
        try await fixture.browse()
        fixture.server.writeBeforeNextLock(Data("theirs".utf8))
        #expect(try await fixture.createFile(".~lock.Report.txt#", contents: Data()).error == nil)
        if listed {
            try await fixture.list("/Folder")
        }

        if action == .deletion {
            #expect(await fixture.delete(version: "v1").code == .deletionRejected)
        } else {
            #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Self.savedContents).error != nil)
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.lockToken == "files_lock/token")
        }

        #expect(fixture.file?.contents == Data("theirs".utf8))
    }

    /// Lock and unlock the file. Both change its ETag and leave its contents alone.
    private static func lockAndUnlock(_ fixture: UnknownItemFixture, byThisMac: Bool) async throws {
        if byThisMac {
            #expect(try await fixture.createFile(".~lock.Report.txt#", contents: Data()).error == nil)
        } else {
            fixture.server["Folder/Report.txt"]?.etag = "locked"
        }
        try await fixture.list("/Folder")
        if byThisMac {
            #expect(await fixture.delete("template-.~lock.Report.txt#", version: "").error == nil)
        } else {
            fixture.server["Folder/Report.txt"]?.etag = "unlocked"
        }
        try #require(fixture.file?.lockToken == nil)
    }

    /// - Parameter listed: Otherwise the first save tells that the ETag is another one, and the listing after it brings the new one.
    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)], [false, true])
    func aFileCanBeSavedAfterItsLockIsReleased(_ options: (byThisMac: Bool, inChunks: Bool), listed: Bool) async throws {
        let fixture = UnknownItemFixture(locks: true, chunkSize: options.inChunks ? 10 : nil)
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"]?.uploadTime = 1_700_000_500
        try await fixture.browse()
        try await Self.lockAndUnlock(fixture, byThisMac: options.byThisMac)
        if !listed {
            #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Self.savedContents).isRetried)
        }
        try await fixture.list("/Folder")
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.fileProviderContentVersion == "v1")

        let saved = try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Self.savedContents)

        #expect(saved.error == nil)
        #expect(fixture.file?.contents == Self.savedContents)
        #expect(fixture.server.requests.contains { $0.path.contains("/uploads/") } == options.inChunks)
    }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)], [false, true])
    func aColleaguesChangeAfterAReleasedLockIsAConflict(_ options: (byThisMac: Bool, inChunks: Bool), listed: Bool) async throws {
        let fixture = UnknownItemFixture(locks: true, chunkSize: options.inChunks ? 10 : nil)
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"]?.uploadTime = 1_700_000_500
        try await fixture.browse()
        try await Self.lockAndUnlock(fixture, byThisMac: options.byThisMac)
        try await fixture.list("/Folder")
        fixture.server["Folder/Report.txt"]?.etag = "v2"
        fixture.server["Folder/Report.txt"]?.uploadTime = 1_800_000_000
        fixture.server["Folder/Report.txt"]?.contents = Data("theirs".utf8)
        if listed {
            try await fixture.list("/Folder")
        }
        let failOnConflict: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *) { [.failOnConflict] } else { [] }
        func save(version: String) async throws -> Answer {
            try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Self.savedContents, baseVersion: version, options: failOnConflict)
        }

        #expect(try await save(version: "v1").error != nil)
        try await fixture.list("/Folder")
        #expect(try await save(version: "v1").code?.rawValue == NSFileProviderError.Code.conflictWithServer)

        #expect(fixture.file?.contents == Data("theirs".utf8))
        #expect(try await save(version: "v2").error == nil, "macOS has received their version and keeps both.")
        #expect(fixture.file?.contents == Self.savedContents)
    }

    /// Longer than a chunk.
    private static let savedContents = Data("The contents saved on this Mac".utf8)

    enum LockInterruption: CaseIterable {
        /// The file cannot be read after it was locked.
        case failedRead
        /// The same, and then a scan lists the file.
        case failedReadThenListing
        /// A scan lists the file before the answer to the LOCK is stored.
        case listingMeanwhile
    }

    /// Taking the lock changes the ETag. Whoever tells this Mac, its own saves are not those of a stranger.
    ///
    /// - Parameter listsUploadTime: Otherwise nothing but the version right before the LOCK, size and date prove the contents.
    @Test(arguments: LockInterruption.allCases, [(false, false), (false, true), (true, false), (true, true)])
    func anInterruptedLockAllowsOwnSaves(interruption: LockInterruption, _ options: (inChunks: Bool, listsUploadTime: Bool)) async throws {
        let fixture = UnknownItemFixture(locks: true, chunkSize: options.inChunks ? 10 : nil)
        defer { fixture.finish() }
        if options.listsUploadTime {
            fixture.server["Folder/Report.txt"]?.uploadTime = 1_700_000_500
        }
        try await fixture.browse()
        let isLocked = OSAllocatedUnfairLock(initialState: false)
        if interruption == .listingMeanwhile {
            fixture.server.run { request in
                if request.method == "LOCK" {
                    isLocked.withLock { $0 = true }
                } else if request.method == "PROPFIND", request.headers["Depth"] == "0", isLocked.withLock({ let first = $0; $0 = false; return first }) {
                    _ = try? await fixture.list("/Folder")
                }
            }
        } else {
            fixture.server.answer { request in
                if request.method == "LOCK" {
                    isLocked.withLock { $0 = true }
                }
                return request.method == "PROPFIND" && isLocked.withLock { $0 } ? DAVServerMock.davError(503, "ServiceUnavailable") : nil
            }
        }
        #expect(try await fixture.createFile(".~lock.Report.txt#", contents: Data()).error == nil)
        fixture.server.run(beforeAnswer: nil)
        fixture.server.answer(with: nil)
        if interruption == .failedReadThenListing {
            try await fixture.list("/Folder")
        }
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.lockToken == "files_lock/token")

        let saved = try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Self.savedContents)

        #expect(saved.error == nil)
        #expect(fixture.file?.contents == Self.savedContents)
        #expect(fixture.server.requests.contains { $0.path.contains("/uploads/") } == options.inChunks)
        let again = try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("Saved again on this Mac".utf8), baseVersion: #require(saved.item?.version))
        #expect(again.error == nil)
    }

    /// Only our own LOCK explains a new ETag when nothing else proves the contents.
    @Test func withoutOwnLockSizeAndDateProveNothing() async throws {
        let fixture = UnknownItemFixture(locks: true)
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.server["Folder/Report.txt"]?.etag = "v2"
        try await fixture.list("/Folder")

        #expect(await fixture.delete(version: "v1").code == .deletionRejected)
    }

    /// This Mac could not read the file under its lock. The lock ended, and a colleague wrote contents of the same size and date.
    @Test(arguments: [false, true])
    func anOwnLockWhichEndedProvesNothing(edits: Bool) async throws {
        let fixture = UnknownItemFixture(locks: true)
        defer { fixture.finish() }
        try await fixture.browse()
        let isLocked = OSAllocatedUnfairLock(initialState: false)
        fixture.server.answer { request in
            if request.method == "LOCK" {
                isLocked.withLock { $0 = true }
            }
            return request.method == "PROPFIND" && isLocked.withLock { $0 } ? DAVServerMock.davError(503, "ServiceUnavailable") : nil
        }
        #expect(try await fixture.createFile(".~lock.Report.txt#", contents: Data()).error == nil)
        fixture.server.answer(with: nil)
        fixture.server["Folder/Report.txt"]?.lockToken = nil
        fixture.server["Folder/Report.txt"]?.etag = "v2"
        fixture.server["Folder/Report.txt"]?.contents = Data("theirs".utf8)
        try await fixture.list("/Folder")

        if edits {
            #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8)).error != nil)
        } else {
            #expect(await fixture.delete(version: "v1").code == .deletionRejected)
        }
        #expect(fixture.file?.contents == Data("theirs".utf8))
    }

    @Test func aLockedSaveWaitsWhenTheVersionCannotBeRead() async throws {
        let fixture = UnknownItemFixture(locks: true)
        defer { fixture.finish() }
        try await fixture.browse()
        #expect(try await fixture.createFile(".~lock.Report.txt#", contents: Data()).error == nil)
        fixture.server.answer { $0.method == "PROPFIND" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

        #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8)).code == .serverUnreachable)
        #expect(fixture.server.requests(method: "PUT").isEmpty)

        fixture.server.answer(with: nil)
        #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8)).error == nil)
        #expect(fixture.file?.contents == Data("mine".utf8))
    }

    // MARK: - Orderings

    enum Event: String, CaseIterable, CustomTestStringConvertible {
        case userDeletes, colleagueChanges, macOSReceivesChanges, ownUploadEnds

        var testDescription: String { rawValue }

        static let orderings: [[Event]] = permutations(of: allCases)

        private static func permutations(of events: [Event]) -> [[Event]] {
            guard !events.isEmpty else { return [[]] }
            return events.flatMap { first in permutations(of: events.filter { $0 != first }).map { [first] + $0 } }
        }
    }

    /// How the time between the user's deletion and the retry which reaches the server passes.
    enum Wait: CaseIterable {
        /// macOS asks while there is no connection, and receives the changes before it asks again.
        case failedAttempt
        /// macOS receives the changes before it asks for the first time.
        case noAttempt
        /// Only the database learns of the changes.
        case scan
    }

    /// Whatever the order, a colleague's version macOS did not have when the user deleted the file stays, and this Mac's own one goes.
    @Test(arguments: Event.orderings)
    func aFileIsDeletedOnlyInAVersionTheUserSaw(ordering: [Event]) async throws {
        for wait in Wait.allCases {
            let fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            fixture.server.setChangesFolders()
            let start = Date()
            try await fixture.browse()
            var receivedVersion = "v1"
            var deletedVersion: String?
            var theirsWasReceived = false
            func receive() async throws {
                guard try await fixture.receiveChanges(since: start).contains(reportID) else { return }
                let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
                receivedVersion = row.fileProviderContentVersion ?? row.etag
                if deletedVersion == nil, receivedVersion == "theirs" {
                    theirsWasReceived = true
                }
            }

            for event in ordering {
                switch event {
                    case .userDeletes:
                        deletedVersion = receivedVersion
                        guard wait == .failedAttempt else { continue }
                        fixture.server.answer { _ in DAVServerMock.davError(503, "ServiceUnavailable") }
                        #expect(await fixture.delete(version: receivedVersion).isRetried)
                        fixture.server.answer(with: nil)
                    case .colleagueChanges:
                        fixture.server["Folder/Report.txt"]?.etag = "theirs"
                        fixture.server["Folder/Report.txt"]?.contents = Data("their contents".utf8)
                        fixture.server["Folder"]?.etag = "colleague"
                        fixture.server[""]?.etag = "colleague-root"
                    case .macOSReceivesChanges:
                        try await receive()
                    case .ownUploadEnds:
                        let base = deletedVersion ?? receivedVersion
                        let contentsBeforeSave = fixture.file?.contents
                        let saved = try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8), baseVersion: base)
                        let replacesTheirsUnseen = contentsBeforeSave == Data("their contents".utf8) && base != "theirs"
                        #expect((saved.error != nil) == replacesTheirsUnseen, "\(wait)")
                        if saved.error == nil, let item = saved.item {
                            receivedVersion = item.version
                        }
                }
            }
            if wait == .scan {
                try await fixture.recordItems()
            } else {
                try await receive()
            }

            let isTheirs = fixture.file?.contents == Data("their contents".utf8)
            let answer = try await fixture.delete(version: #require(deletedVersion))

            if isTheirs, !theirsWasReceived {
                #expect(fixture.file != nil, "\(wait)")
                #expect(answer.error != nil, "\(wait)")
                #expect(fixture.deletions == 0, "\(wait)")
            } else {
                #expect(answer.error == nil, "\(wait)")
                #expect(fixture.file == nil, "\(wait)")
            }
        }
    }

    /// A folder made here is known completely, although its version changes with every upload into it.
    @Test func aNewFolderOfThisMacIsDeletedWithItsContents() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        fixture.server.setChangesFolders()
        let start = Date()
        try await fixture.browse()
        let created = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.createItem(
                basedOn: ItemTemplate("template", "Mine", in: .init(folderID), contentType: .folder), fields: [.filename], contents: nil, request: NSFileProviderRequest()
            ) { item, _, _, error in answer(Answer(item: item as? Item, error: error)) }
        }
        let mine = try #require(created.item)
        #expect(try await fixture.createFile("New.txt", contents: Data("new".utf8), in: mine.itemIdentifier.rawValue).error == nil)
        _ = try await fixture.receiveChanges(since: start)

        #expect(await fixture.delete(folderID, version: "folder-1").error == nil)
        #expect(fixture.server["Folder"] == nil)
    }

    @Test(arguments: [DAVServerMock.Reply.page(200), DAVServerMock.davError(503, "ServiceUnavailable"), .init(status: 404), .init(status: 207, body: Data("<d:multistatus xmlns:d=\"DAV:\">".utf8))])
    func aFolderWhichCannotBeComparedIsKept(reply: DAVServerMock.Reply) async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.server["Folder"]?.etag = "folder-2"
        fixture.server.answer { $0.method == "PROPFIND" && $0.headers["Depth"] == "1" ? reply : nil }

        #expect(await fixture.delete(folderID, version: "folder-1").isRetried)
        #expect(fixture.deletions == 0)

        fixture.server.answer(with: nil)
        #expect(await fixture.delete(folderID, version: "folder-1").error == nil)
    }

    @Test func aFolderChangingDuringTheComparisonIsKept() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.server["Folder"]?.etag = "folder-2"
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let changed = fixture.server.listing(of: "Folder", as: .init(number: 41, directory: true, etag: "folder-3"))
        fixture.server.answer { request in
            guard request.method == "PROPFIND", request.path.hasSuffix("/Folder"), request.headers["Depth"] == "0" else { return nil }
            // The second read is the one after the comparison.
            return reads.withLock { $0 += 1; return $0 } == 2 ? changed : nil
        }

        #expect(await fixture.delete(folderID, version: "folder-1").isRetried)
        #expect(reads.withLock { $0 } == 2)
        #expect(fixture.deletions == 0)
    }

    @Test func aLargeFolderIsComparedOverSeveralAttempts() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        let numbers = 100 ..< 180
        for number in numbers {
            fixture.server["Folder/\(number)"] = .init(number: number, directory: true, etag: "sub-1")
        }
        try await fixture.browse()
        try fixture.materialize(folderID)
        for number in numbers {
            try fixture.materialize(UnknownItemFixture.identifier(number))
        }
        fixture.server["Folder"]?.etag = "folder-2"
        let readsBefore = fixture.server.requests(method: "PROPFIND").count

        #expect(await fixture.delete(folderID, version: "folder-1").isRetried)
        #expect(fixture.deletions == 0)
        #expect(fixture.server.requests(method: "PROPFIND").count - readsBefore <= 65)

        #expect(await fixture.delete(folderID, version: "folder-1").error == nil)
        #expect(fixture.server["Folder"] == nil)
        #expect(fixture.server.requests(method: "PROPFIND").count - readsBefore == numbers.count + 1 + 3)
    }

    /// A failed listing in between must not make a large folder start over.
    @Test func anErrorKeepsWhatWasCompared() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        let numbers = 100 ..< 180
        for number in numbers {
            fixture.server["Folder/\(number)"] = .init(number: number, directory: true, etag: "sub-1")
        }
        try await fixture.browse()
        try fixture.materialize(folderID)
        for number in numbers {
            try fixture.materialize(UnknownItemFixture.identifier(number))
        }
        fixture.server["Folder"]?.etag = "folder-2"
        #expect(await fixture.delete(folderID, version: "folder-1").isRetried)
        fixture.server.answer { $0.headers["Depth"] == "1" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        #expect(await fixture.delete(folderID, version: "folder-1").isRetried)
        fixture.server.answer(with: nil)

        #expect(await fixture.delete(folderID, version: "folder-1").error == nil)
    }

    /// On an external storage an ETag proves nothing, so what an earlier attempt compared there does not count.
    @Test func anExternalFolderIsReadAgainInEveryAttempt() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        let numbers = 100 ..< 180
        for number in numbers {
            fixture.server["Folder/\(number)"] = .init(number: number, directory: true, etag: "sub-1")
        }
        fixture.server["Folder/0"] = .init(number: 43, directory: true, etag: "mount-1", isExternal: true)
        try await fixture.browse(UnknownItemFixture.identifier(43))
        for number in numbers {
            try fixture.materialize(UnknownItemFixture.identifier(number))
        }
        fixture.server["Folder"]?.etag = "folder-2"
        #expect(await fixture.delete(folderID, version: "folder-1").isRetried)
        fixture.server["Folder/0/New.txt"] = .init(number: 45, etag: "n", isExternal: true)

        #expect(await fixture.delete(folderID, version: "folder-1").code == .deletionRejected)
        #expect(fixture.deletions == 0)
    }

    // MARK: - Ignored names

    /// The ignore list only keeps new local items from being uploaded.
    @Test func anItemOnTheServerStaysSynchronizedUnderAnIgnoredName() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.ignore("*~")
        try await fixture.browse()

        let renamed = try await fixture.modify(to: "Report.txt~", fields: [.filename])
        #expect(renamed.error == nil)
        #expect(renamed.item?.itemIdentifier.rawValue == reportID)
        #expect(renamed.item?.filename == "Report.txt~")
        #expect(fixture.server["Folder/Report.txt~"]?.ocId == reportID)
        #expect(fixture.deletions == 0)
        #expect(try await fixture.listFolder(changes: false) == [reportID])

        let edited = try await fixture.modify(to: "Report.txt~", fields: [.contents], contents: Data("mine".utf8))
        #expect(edited.error == nil)
        #expect(fixture.server["Folder/Report.txt~"]?.contents == Data("mine".utf8))

        fixture.server["Folder/Report.txt~"]?.etag = "v3"
        fixture.server["Folder/Report.txt~"]?.contents = Data("theirs".utf8)
        #expect(try await fixture.delete(version: #require(edited.item?.version)).code == .deletionRejected)
        #expect(await fixture.delete(version: "v3").error == nil)
        #expect(fixture.server["Folder/Report.txt~"] == nil)
    }

    @Test func aFolderStaysSynchronizedUnderAnIgnoredName() async throws {
        let fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        fixture.ignore("build", "build/*", "/build/*")
        try await fixture.browse()

        #expect(try await fixture.modify(folderID, to: "build", in: NSFileProviderItemIdentifier.rootContainer.rawValue, fields: [.filename], baseVersion: "folder-1").error == nil)
        #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine".utf8)).error == nil)
        #expect(fixture.server["build/Report.txt"]?.contents == Data("mine".utf8))
        #expect(try await fixture.createFile("New.txt", contents: Data("new".utf8)).code == .excludedFromSync, "A new local file at an ignored path.")
        #expect(await fixture.delete(folderID, version: "folder-1").error == nil)
        #expect(fixture.server["build"] == nil)
    }

    /// The engine asks macOS to modify every item after an update of the app, which must not exclude this one.
    @Test func aServerFileWithAnIgnoredNameIsNotExcludedByAnUpdate() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.ignore("*~")
        fixture.server.move("Folder/Report.txt", to: "Folder/Report.txt~")
        try await fixture.browse()

        for _ in 1 ... 3 {
            #expect(try await fixture.modify(to: "Report.txt~", fields: [.lastUsedDate]).error == nil)
        }
        #expect(try await fixture.listFolder(changes: false) == [reportID])
        #expect(await fixture.fetch().contents == Data("server".utf8))
    }

    @Test func aNewFileWithAnIgnoredNameStaysHere() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.ignore("*~")
        try await fixture.browse()
        let requestsBefore = fixture.server.requests.count

        #expect(try await fixture.createFile("New.txt~", contents: Data("new".utf8)).code == .excludedFromSync)
        #expect(await fixture.delete("template-New.txt~", version: "").error == nil)

        #expect(!fixture.server.requests.dropFirst(requestsBefore).contains { $0.path.contains("/files/") })
    }

    /// macOS renames the new file, asks again, and it is excluded. The server's file is untouched.
    @Test func aNewIgnoredFileAtThePathOfAServerFileMakesWay() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.ignore("*~")
        fixture.server.move("Folder/Report.txt", to: "Folder/Report.txt~")
        try await fixture.browse()

        let collision = try await fixture.createFile("Report.txt~", contents: Data("new".utf8))
        #expect(collision.code == .filenameCollision)
        #expect(((collision.error as? NSFileProviderError)?.userInfo[NSFileProviderErrorItemKey] as? Item)?.itemIdentifier.rawValue == reportID)
        #expect(try await fixture.createFile("Report 2.txt~", contents: Data("new".utf8)).code == .excludedFromSync)

        #expect(fixture.server["Folder/Report.txt~"]?.contents == Data("server".utf8))
        #expect(fixture.server.requests(method: "PUT").isEmpty)

        fixture.server["Folder/Report.txt~"] = nil
        #expect(try await fixture.createFile("Report.txt~", contents: Data("new".utf8)).code == .excludedFromSync, "The server no longer has it.")
    }

    @Test func aNewIgnoredFolderAtThePathOfAServerFolderIsThatFolder() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.ignore("Folder")
        try await fixture.browse()

        let answer = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.createItem(
                basedOn: ItemTemplate("template", "Folder", in: .rootContainer, contentType: .folder), fields: [.filename], contents: nil, request: NSFileProviderRequest()
            ) { item, _, _, error in answer(Answer(item: item as? Item, error: error)) }
        }

        #expect(answer.error == nil)
        #expect(answer.item?.itemIdentifier.rawValue == folderID)
    }

    // MARK: - Saves of synchronized files with an ignored name

    enum Leaving: CaseIterable {
        case renamedAway, deleted, trashed
    }

    @Test(arguments: Leaving.allCases)
    func whatTakesThePlaceOfAnIgnoredServerFileIsUploaded(removal: Leaving) async throws {
        var fixture = UnknownItemFixture(offersTrash: true)
        defer { fixture.finish() }
        // Without its trash listed, the mock cannot answer for what is moved there.
        fixture.server.setListsTrash()
        // The user adds the pattern after the file is synchronized.
        try await fixture.browse()
        fixture.ignore("*.txt")

        switch removal {
            case .renamedAway: #expect(try await fixture.modify(to: "Report.txt~", fields: [.filename]).error == nil)
            case .deleted: #expect(await fixture.delete(version: "v1").error == nil)
            case .trashed: #expect(try await fixture.moveToTrash(version: "v1").error == nil)
        }
        // The extension can end in between.
        fixture = try UnknownItemFixture(restarting: fixture)
        let saved = try await fixture.createFile("Report.txt", contents: Data("new".utf8))

        #expect(saved.error == nil)
        #expect(fixture.server["Folder/Report.txt"]?.contents == Data("new".utf8))
        // The place is taken again, so a further item of the name does not take anyone's place.
        #expect(try await fixture.createFile("Report.txt", contents: Data("more".utf8)).code == .filenameCollision)
        let item = try #require(saved.item)
        let version = try #require(String(data: item.itemVersion.contentVersion, encoding: .utf8))
        #expect(await fixture.delete(item.itemIdentifier.rawValue, version: version).code == .deletionRejected)
    }

    /// The temporary folder of an app can be another one, and the old folder is renamed away first.
    @Test func whatIsSavedIntoAFolderThatTookThePlaceOfAnotherIsUploaded() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.ignore("*.txt")
        let root = NSFileProviderItemIdentifier.rootContainer.rawValue

        #expect(try await fixture.modify(folderID, to: "Folder~", in: root, fields: [.filename], baseVersion: "folder-1").error == nil)
        let folder = try await fixture.createFolder("Folder")
        let saved = try await fixture.createFile("Report.txt", contents: Data("new".utf8), in: #require(folder.item?.itemIdentifier.rawValue))

        #expect(saved.error == nil)
        #expect(fixture.server["Folder/Report.txt"]?.contents == Data("new".utf8))
    }

    /// A file the server never had, as a temporary one an app wrote while its name was ignored.
    @Test(arguments: [false, true])
    func aNeverUploadedItemMovedToThePathOfAServerFileDoesNotEndThatFile(isVacated: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.ignore("*.txt", "*.tmp")
        var temporary = SendableItemMetadata(ocId: "local", fileName: "save.tmp", account: fixture.server.account)
        temporary.serverUrl = fixture.server.account.davFilesUrl + "/Folder"
        temporary.uploaded = false
        temporary.downloaded = true
        temporary.etag = ""
        fixture.manager.addItemMetadata(temporary)
        if isVacated {
            #expect(await fixture.delete(version: "v1").error == nil)
        }

        let moved = try await fixture.modify("local", to: "Report.txt", fields: [.filename, .contents], contents: Data("new".utf8), baseVersion: "")

        if isVacated {
            #expect(moved.error == nil)
            #expect(fixture.server["Folder/Report.txt"]?.contents == Data("new".utf8))
        } else {
            #expect(moved.code == .filenameCollision)
            #expect(fixture.server["Folder/Report.txt"]?.contents == Data("server".utf8))
        }
    }

    enum KeptBackOrder: CaseIterable {
        /// The new file gets the old one's name while that is still there.
        case sameName
        /// A new folder with the file replaces the old folder.
        case otherFolder
    }

    /// Nothing tells these from a wish to delete, so the server keeps the file and the user is asked.
    @Test(arguments: KeptBackOrder.allCases)
    func aDeletionWhoseReplacementWasKeptBackIsRefusedOnce(order: KeptBackOrder) async throws {
        var fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.ignore("*.txt")

        switch order {
            case .sameName:
                #expect(try await fixture.createFile("Report.txt", contents: Data("new".utf8)).code == .filenameCollision)
                #expect(try await fixture.createFile("Report 2.txt", contents: Data("new".utf8)).code == .excludedFromSync)
            case .otherFolder:
                let folder = try await fixture.createFolder("Saving")
                let created = try await fixture.createFile("Report.txt", contents: Data("new".utf8), in: #require(folder.item?.itemIdentifier.rawValue))
                #expect(created.code == .excludedFromSync)
        }
        fixture = try UnknownItemFixture(restarting: fixture)
        let identifier = order == .sameName ? reportID : folderID
        let version = order == .sameName ? "v1" : "folder-1"

        #expect(await fixture.delete(identifier, version: version).code == .deletionRejected)
        #expect(fixture.deletions == 0)
        #expect(try await fixture.questions().map(\.situation) == [.deletedHereKeptBack])
        #expect(await fixture.delete(identifier, version: version).error == nil, "Deleting again is meant.")
    }

    @Test func whatIsNotedAtTheSameTimeIsAllKept() {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let manager = fixture.manager

        DispatchQueue.concurrentPerform(iterations: 200) { index in
            manager.noteKeptBack("a\(index).txt", ignoredFiles: nil)
            manager.noteKeptBackFolder("folder\(index)")
        }

        #expect(manager.domainDefaults.keptBackNames.count == 200)
        #expect(manager.domainDefaults.keptBackFolders.count == 200)
    }

    /// macOS offers excluded items again after each connection.
    @Test func anOfferThatIsRepeatedDoesNotRefuseAnotherDeletion() async throws {
        var fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.ignore("*.txt")
        let other = try await fixture.createFolder("Other")
        let folder = try #require(other.item?.itemIdentifier.rawValue)
        #expect(try await fixture.createFile("Report.txt", contents: Data("local".utf8), in: folder).code == .excludedFromSync)
        #expect(await fixture.delete(version: "v1").code == .deletionRejected)
        #expect(await fixture.delete(version: "v1").error == nil)
        fixture.server["Folder/Report.txt"] = .init(number: 45, etag: "t", contents: Data("theirs".utf8))
        try await fixture.list("/Folder")

        fixture = try UnknownItemFixture(restarting: fixture)
        #expect(try await fixture.createFile("Report.txt", contents: Data("local".utf8), in: folder).code == .excludedFromSync)

        #expect(await fixture.delete(UnknownItemFixture.identifier(45), version: "t").error == nil)
    }

    /// Apps and the Finder make hidden files by themselves, but a pattern of the user names the user's files.
    @Test(arguments: [false, true])
    func aHiddenFileIsProtectedIfTheUserNamedIt(isOwn: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/.env"] = .init(number: 45, etag: "t", contents: Data("server".utf8))
        try await fixture.browse()
        if isOwn {
            fixture.ignore(".env", "#own:.env")
        } else {
            fixture.ignore(".env")
        }
        let new = try await fixture.createFolder("New")
        #expect(try await fixture.createFile(".env", contents: Data("new".utf8), in: #require(new.item?.itemIdentifier.rawValue)).code == .excludedFromSync)

        let answer = await fixture.delete(folderID, version: "folder-1")

        #expect(answer.code == (isOwn ? .deletionRejected : nil))
    }

    @Test func aSynchronizedFileIsNotMovedIntoAFolderThatStaysHere() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        fixture.ignore("build")
        #expect(try await fixture.createFolder("build").code == .excludedFromSync)

        let moved = try await fixture.modify(to: "Report.txt", in: "template-build", fields: [.parentItemIdentifier])

        #expect(moved.code == .cannotSynchronize)
        #expect(((moved.error as NSError?)?.userInfo[NSUnderlyingErrorKey] as? CocoaError)?.code == .fileWriteInvalidFileName)
        #expect(fixture.server["Folder/Report.txt"]?.contents == Data("server".utf8))
        #expect(fixture.deletions == 0)
    }

    // MARK: - How apps save

    enum Save: CaseIterable {
        /// The old file becomes the backup, and a new one takes its name.
        case newFile
        /// The new contents are uploaded under a temporary name first.
        case temporaryFile
    }

    private static let bigFile = 25

    /// - Parameter contents: Longer than a chunk for a big file.
    private static func save(
        _ save: Save, _ contents: Data, replacing current: Item, backup: Item?, restart: () throws -> UnknownItemFixture, in fixture: UnknownItemFixture
    ) async throws -> (saved: Answer, backup: Answer) {
        var temporary: Item?
        if save == .temporaryFile {
            temporary = try #require(try await fixture.createFile("scene.blend@", contents: contents).item)
        }
        if let backup {
            // The rename on disk replaces the last backup.
            #expect(await fixture.delete(backup.itemIdentifier.rawValue, version: backup.version).error == nil)
        }
        let renamed = try await fixture.modify(current.itemIdentifier.rawValue, to: "scene.blend1", fields: [.filename], baseVersion: current.version)
        let fixture = try restart()
        guard let temporary else {
            return try await (fixture.createFile("scene.blend", contents: contents), renamed)
        }
        return try await (fixture.modify(temporary.itemIdentifier.rawValue, to: "scene.blend", fields: [.filename], baseVersion: temporary.version), renamed)
    }

    @Test(arguments: Save.allCases, [false, true])
    func savingThreeTimesUploadsEveryVersion(save: Save, isBig: Bool) async throws {
        var fixture = UnknownItemFixture(chunkSize: isBig ? 10 : nil)
        defer { fixture.finish() }
        fixture.server.setChangesFolders()
        fixture.ignore("*.blend1")
        fixture.server.move("Folder/Report.txt", to: "Folder/scene.blend")
        try await fixture.browse()
        var current = try #require(try await fixture.modify(to: "scene.blend", fields: [.lastUsedDate]).item)
        var previous = Data("server".utf8)
        var backup: Item?

        for number in 1 ... 3 {
            let contents = Data(String(repeating: "\(number)", count: isBig ? Self.bigFile : 5).utf8)
            let (saved, renamed) = try await Self.save(save, contents, replacing: current, backup: backup, restart: {
                guard number == 2 else { return fixture }
                fixture = try UnknownItemFixture(restarting: fixture)
                return fixture
            }, in: fixture)

            #expect(renamed.error == nil)
            #expect(renamed.item?.itemIdentifier == current.itemIdentifier)
            #expect(saved.error == nil)
            let files = [("scene.blend", contents), ("scene.blend1", previous)]
            for (name, expected) in files {
                #expect(fixture.server["Folder/" + name]?.contents == expected)
            }
            current = try #require(saved.item)
            backup = try #require(renamed.item)
            #expect(current.itemIdentifier.rawValue == fixture.server["Folder/scene.blend"]?.ocId)
            #expect(try await Set(fixture.listFolder(changes: false)) == Set([current, backup].compactMap { $0?.itemIdentifier.rawValue }))
            previous = contents
        }

        #expect(fixture.deletions == 2, "Only the backups which the next save replaced.")
        #expect((fixture.server.requests.count { $0.path.contains("/uploads/") } > 0) == isBig)
    }

    /// The rename of the current file reaches the engine before the deletion of the backup it replaces.
    @Test func aBackupStillOnTheServerIsNotOverwritten() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.ignore("*.blend1")
        fixture.server.move("Folder/Report.txt", to: "Folder/scene.blend")
        fixture.server["Folder/scene.blend1"] = .init(number: 43, etag: "old", contents: Data("backup".utf8))
        try await fixture.browse()

        #expect(try await fixture.modify(to: "scene.blend1", fields: [.filename]).code == .filenameCollision)
        #expect(fixture.server["Folder/scene.blend1"]?.contents == Data("backup".utf8))
        #expect(await fixture.delete(UnknownItemFixture.identifier(43), version: "old").error == nil)
        #expect(try await fixture.modify(to: "scene.blend1", fields: [.filename]).error == nil)
        #expect(fixture.server["Folder/scene.blend1"]?.ocId == reportID)
    }

    enum ColleaguesChange: CaseIterable {
        /// Before the old file is renamed: their version is the backup.
        case oldFile
        /// A new file under the original name, right after the rename.
        case originalName
        /// To the backup the next save would replace.
        case backup
    }

    @Test(arguments: Save.allCases, ColleaguesChange.allCases)
    func aColleaguesChangeDuringTheSaveIsKept(save: Save, change: ColleaguesChange) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.ignore("*.blend1")
        fixture.server.move("Folder/Report.txt", to: "Folder/scene.blend")
        if change == .backup {
            fixture.server["Folder/scene.blend1"] = .init(number: 43, etag: "old", contents: Data("backup".utf8))
        }
        try await fixture.browse()
        let theirs = Data("theirs".utf8)
        let mine = Data("mine".utf8)
        let temporary = save == .temporaryFile ? try await fixture.createFile("scene.blend@", contents: mine).item : nil
        func takeName(_ name: String = "scene.blend") async throws -> Answer {
            guard let temporary else { return try await fixture.createFile(name, contents: mine) }
            return try await fixture.modify(temporary.itemIdentifier.rawValue, to: name, fields: [.filename], baseVersion: temporary.version)
        }

        switch change {
            case .oldFile:
                fixture.server["Folder/scene.blend"]?.etag = "v2"
                fixture.server["Folder/scene.blend"]?.contents = theirs
                #expect(try await fixture.modify(to: "scene.blend1", fields: [.filename]).error == nil)
                #expect(try await takeName().error == nil)
                #expect(fixture.server["Folder/scene.blend1"]?.contents == theirs)
                #expect(fixture.server["Folder/scene.blend"]?.contents == mine)
            case .originalName:
                #expect(try await fixture.modify(to: "scene.blend1", fields: [.filename]).error == nil)
                fixture.server["Folder/scene.blend"] = .init(number: 45, etag: "t", contents: theirs)
                #expect(try await takeName().code == .filenameCollision)
                #expect(try await takeName("scene 2.blend").error == nil, "The name macOS chooses.")
                #expect(fixture.server["Folder/scene.blend"]?.contents == theirs)
                #expect(fixture.server["Folder/scene 2.blend"]?.contents == mine)
            case .backup:
                fixture.server["Folder/scene.blend1"]?.etag = "new"
                fixture.server["Folder/scene.blend1"]?.contents = theirs
                #expect(await fixture.delete(UnknownItemFixture.identifier(43), version: "old").code == .deletionRejected)
                #expect(try await fixture.modify(to: "scene.blend1", fields: [.filename]).code == .filenameCollision)
                #expect(try await fixture.modify(to: "scene 2.blend1", fields: [.filename]).error == nil, "The name macOS chooses.")
                #expect(try await takeName().error == nil)
                #expect(fixture.server["Folder/scene.blend1"]?.contents == theirs)
                #expect(fixture.server["Folder/scene.blend"]?.contents == mine)
        }
    }

    // MARK: - Unproved uploads

    @Test(arguments: [false, true])
    func anEditAnsweredWithoutTheFileIDIsVerified(arrived: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        let contents = Data("mine".utf8)
        fixture.server.answer { $0.method == "PUT" ? .init(status: 204, headers: ["ETag": "\"proxy\"", "OC-ETag": "\"proxy\""]) : nil }

        #expect(try await fixture.modify(to: "Report.txt", fields: [.contents], contents: contents).isRetried)

        #expect(fixture.manager.itemMetadata(ocId: reportID)?.uploaded == false)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.etag == "v1")
        fixture.server.answer(with: nil)
        if arrived {
            fixture.server["Folder/Report.txt"]?.etag = "v2"
            fixture.server["Folder/Report.txt"]?.contents = contents
            fixture.server["Folder/Report.txt"]?.checksum = fixture.server.requests(method: "PUT").first?.headers["OC-Checksum"]
        }

        let retried = try await fixture.modify(to: "Report.txt", fields: [.contents], contents: contents)

        #expect(retried.error == nil)
        #expect(retried.item?.version == fixture.file?.etag)
        #expect(fixture.file?.contents == contents)
        #expect(fixture.server.requests(method: "PUT").count == (arrived ? 1 : 2))
        #expect(fixture.downloads == 0)
    }

    /// The file on the server is another one of the same size and date.
    @Test(arguments: [false, true])
    func sizeAndDateDoNotProveAnEditAfterATimeout(failsOnConflict: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let options: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *), failsOnConflict { [.failOnConflict] } else { [] }
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(504, "GatewayTimeout") : nil }
        func edit(version: String) async throws -> Answer {
            try await fixture.modify(to: "Report.txt", fields: [.contents], contents: Data("mine!!".utf8), baseVersion: version, modifiedAt: modifiedAt, options: options)
        }
        #expect(try await edit(version: "v1").isRetried)
        fixture.server.answer(with: nil)
        fixture.server["Folder/Report.txt"]?.etag = "v2"
        fixture.server["Folder/Report.txt"]?.contents = Data("theirs".utf8)

        let conflict = try await edit(version: "v1")

        if failsOnConflict {
            #expect(conflict.code?.rawValue == NSFileProviderError.Code.conflictWithServer)
        } else {
            #expect(conflict.isRetried)
        }
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.retainsLocalUpload == true)
        #expect(fixture.file?.contents == Data("theirs".utf8))
        #expect(fixture.server.requests(method: "PUT").count == 1)
        #expect(fixture.downloads == 0)

        // macOS receives the server's version, keeps both, and then names that version. This ends the verification.
        try await fixture.list("/Folder")
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.etag == "v2")
        #expect(try await edit(version: "v2").error == nil)
        #expect(fixture.server.requests(method: "PUT").last?.headers["If-Match"] == "\"v2\"")
    }

    @Test func sizeAndDateDoNotProveANewFileAfterATimeout() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.browse()
        let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(504, "GatewayTimeout") : nil }
        #expect(try await fixture.createFile("New.txt", contents: Data("mine!!".utf8), modifiedAt: modifiedAt).isRetried)
        fixture.server.answer(with: nil)
        fixture.server["Folder/New.txt"] = .init(number: 45, etag: "n", contents: Data("theirs".utf8))

        let answer = try await fixture.createFile("New.txt", contents: Data("mine!!".utf8), modifiedAt: modifiedAt)

        #expect(answer.code == .filenameCollision)
        #expect(fixture.server["Folder/New.txt"]?.contents == Data("theirs".utf8))
        #expect(fixture.downloads == 0)
    }
}
