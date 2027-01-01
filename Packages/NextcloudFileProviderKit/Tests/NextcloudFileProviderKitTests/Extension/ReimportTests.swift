//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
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
private let reportPath = "Folder/Report.txt"
private let copyPath = "Folder/Report (conflicted copy).txt"
private let theirs = Data("server".utf8)
private let mine = Data("edited".utf8)
private let newer = Data("changed on the server".utf8)

private func checksum(_ contents: Data) -> String {
    "SHA256:" + SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
}

/// An item whose type macOS does not name.
private final class UntypedItem: NSObject, NSFileProviderItem {
    let itemIdentifier = NSFileProviderItemIdentifier("__fp/fs/fileID(1)")
    let parentItemIdentifier = NSFileProviderItemIdentifier.rootContainer
    let filename = "Unknown"
}

private struct Offer {
    let identifier: String?
    let version: String?
    let fetchesContents: Bool
    let error: (any Error)?
}

private extension UnknownItemFixture {
    /// macOS is told to download the server's version, of a file matched again or one whose edit was kept as a copy.
    func askToDownload(after cause: String) async throws {
        if cause == "adopted" {
            try await download()
            changeOnServer()
            beginImport()
            let offer = try await offer(contents: theirs)
            try #require(offer.error == nil && offer.fetchesContents)
        } else {
            try await download()
            changeOnServer()
            _ = try await modify()
            try await recordItems()
            try #require(await modify().error == nil)
            try #require(server[copyPath]?.contents == edit)
        }
    }

    func trash(baseVersion: Data) async -> (any Error)? {
        let error: (any Error)? = await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(reportID, "Report.txt", in: .trashContainer, contentType: .plainText),
                baseVersion: .init(contentVersion: baseVersion, metadataVersion: Data()),
                changedFields: [.parentItemIdentifier], contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
        await MainActor.run {}
        return error
    }

    /// macOS adopts a file which only the server changed, and the download which should follow fails.
    func adoptWithoutGettingTheNewContents() async throws -> Offer {
        try await download()
        changeOnServer()
        beginImport()
        let offer = try await offer(contents: theirs)
        try #require(offer.error == nil && offer.fetchesContents)
        server.answer { $0.method == "GET" ? .init(status: 503, body: Data()) : nil }
        try #require(await fetch().error != nil)
        server.answer(with: nil)
        return offer
    }

    /// macOS offers an item it found on disk. A file without contents was not downloaded.
    func offer(
        _ name: String = "Report.txt", contents: Data? = nil, contentType: UTType = .plainText, in parent: NSFileProviderItemIdentifier = .init(folderID),
        options: NSFileProviderCreateItemOptions = .mayAlreadyExist
    ) async throws -> Offer {
        let url = contents.map { _ in FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
        if let url { try contents?.write(to: url) }
        defer { url.map { try? FileManager.default.removeItem(at: $0) } }
        let offer: Offer = await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate("__fp/fs/docID(1)", name, in: parent, contentType: contentType, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000)),
                fields: [.contents, .filename], contents: url, options: options, request: NSFileProviderRequest()
            ) { item, _, fetchesContents, error in
                answer(Offer(
                    identifier: item?.itemIdentifier.rawValue, version: item.flatMap { $0.itemVersion.map { String(decoding: $0.contentVersion, as: UTF8.self) } },
                    fetchesContents: fetchesContents, error: error
                ))
            }
        }
        await MainActor.run {}
        return offer
    }

    /// The folder has a folder with a file added while the database was lost, and maybe another folder.
    static func withNestedFolders(sibling: String? = nil) -> UnknownItemFixture {
        let fixture = UnknownItemFixture()
        fixture.server["Folder/Sub"] = .init(number: 50, directory: true, etag: "sub-1")
        fixture.server["Folder/Sub/New.txt"] = .init(number: 53, etag: "v1", contents: theirs)
        if let sibling {
            fixture.server[sibling] = .init(number: 52, directory: true, etag: "sibling-1")
        }
        return fixture
    }

    func beginImport() {
        manager.noteBackingStore(Data("first".utf8))
        manager.noteBackingStore(Data("second".utf8))
    }

    func offerFolder(_ name: String, in parent: NSFileProviderItemIdentifier) async throws {
        let offer = try await offer(name, contentType: .folder, in: parent)
        #expect(offer.error == nil)
    }

    /// - Parameter isCut: The search stops at its listing budget after one chain of folders.
    func search(isCut: Bool = false) async throws {
        let limits = isCut ? WorkingSetScanLimits(listingBudget: .zero, resumeDelay: .zero) : .default
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: server.account, remoteInterface: server.kit, dbManager: manager, domain: nil,
            scanLimits: limits, log: FileProviderLogMock()
        )
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges(for: observer, from: Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity))
        _ = try await observer.identifiers()
        await MainActor.run {}
    }

    var hasReadChanges: Bool {
        get throws { try manager.openFailures().hasReadRemoteChanges }
    }

    var knowsNewFile: Bool {
        manager.itemMetadata(ocId: UnknownItemFixture.identifier(53)) != nil
    }

    var downloads: Int {
        server.requests(method: "GET").count { $0.path.hasSuffix(reportPath) }
    }

    var writes: [String] {
        server.requests.map(\.method).filter { ["PUT", "MKCOL", "MOVE", "DELETE"].contains($0) }
    }

    /// macOS downloads the file, so this Mac has the server's contents.
    func download() async throws {
        try await recordItems()
        let fetched = await fetch()
        try #require(fetched.error == nil)
    }

    func changeOnServer(_ path: String = reportPath, to contents: Data = newer, etag: String = "v2") {
        server[path]?.contents = contents
        server[path]?.etag = etag
    }

    /// The database is gone, and the user chose Rebuild.
    func rebuildingDatabase() throws -> UnknownItemFixture {
        let url = try #require(manager.databaseURL)
        try manager.database.writer.close()
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            try FileManager.default.removeItem(atPath: url.path + suffix)
        }
        _ = try FilesDatabaseManager.resolve(
            .rebuild, databaseDirectory: url.deletingLastPathComponent(), fileProviderDomainIdentifier: .init(url.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults
        )
        return try UnknownItemFixture(restarting: self)
    }

    var situations: [QuestionSituation] {
        get throws { try manager.questions().map(\.situation) }
    }

    /// The offer is what this Mac had before the server's change, so only the server's version is left to fetch.
    func expectTheServersVersionWithoutACopy(of contents: Data, name: String = "Report.txt", sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let writesBefore = writes
        let offer = try await offer(name, contents: contents)
        #expect(offer.error == nil, sourceLocation: sourceLocation)
        #expect(offer.fetchesContents, sourceLocation: sourceLocation)
        #expect(writes == writesBefore, sourceLocation: sourceLocation)
        #expect(try situations.isEmpty, sourceLocation: sourceLocation)
    }

    func expectACopy(of contents: Data, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let offer = try await offer(contents: contents)
        #expect(offer.error == nil, sourceLocation: sourceLocation)
        #expect(offer.fetchesContents, sourceLocation: sourceLocation)
        #expect(server[copyPath]?.contents == contents, sourceLocation: sourceLocation)
        #expect(try situations == [.foundDifferent], "Nothing tells which side changed.", sourceLocation: sourceLocation)
    }
}

/// macOS lost what it knew and offers every item on disk again.
/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    /// The server's item keeps its identifier through an import, so nothing else would end an edit recorded for it. A file offered without contents has no edit on this Mac.
    @Test(arguments: [theirs, mine, nil])
    func anImportThatBringsTheFileEndsTheEditOfTheItem(contents: Data?) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server[reportPath]?.checksum = checksum(theirs)
        try fixture.manager.noteUnsentEdit(of: .init(
            operation: .init(kind: .modify, item: .init(reportID)), baseVersion: nil, contents: URL(filePath: "/dev/null"), progress: Progress(), server: ServerAccess(fixture.server.kit)
        ))
        fixture.beginImport()
        #expect(fixture.manager.hasUnsentEdit(reportID))

        let offer = try await fixture.offer(contents: contents)

        #expect(offer.error == nil)
        #expect(offer.identifier == reportID)
        #expect(!fixture.manager.hasUnsentEdit(reportID))
    }

    // MARK: - Files

    /// Other clients can list SHA-1.
    @Test(arguments: [checksum(theirs), "SHA1:" + Insecure.SHA1.hash(data: theirs).map { String(format: "%02X", $0) }.joined()])
    func anIdenticalFileIsTheServersItem(checksum: String) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server[reportPath]?.checksum = checksum

        let offer = try await fixture.offer(contents: theirs)

        #expect(offer.error == nil)
        #expect(offer.identifier == reportID)
        #expect(offer.version == "v1")
        #expect(!offer.fetchesContents)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.downloaded == true)
    }

    /// The server's file is downloaded to compare it, for example when it was uploaded in a browser.
    @Test(arguments: [nil, "ADLER32:0a1b2c3d"])
    func anIdenticalFileWithoutAUsableChecksumIsTheServersItem(checksum: String?) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server[reportPath]?.checksum = checksum

        let offer = try await fixture.offer(contents: theirs)

        #expect(offer.error == nil)
        #expect(offer.identifier == reportID)
        #expect(offer.version == "v1")
        #expect(!offer.fetchesContents)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.downloads == 1)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.downloaded == true)
    }

    /// - Parameters:
    ///   - checksum: What the server lists for its own contents. Without one, equal size and date prove nothing.
    ///   - downloads: Only contents of the same size are worth a download.
    @Test(arguments: [(mine, checksum(theirs), 0), (Data("longer than the server's".utf8), nil, 0), (mine, nil, 1)])
    func anotherFileIsKeptNextToTheServers(contents: Data, checksum: String?, downloads: Int) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server[reportPath]?.checksum = checksum

        // The process can end before macOS gets the first answer.
        for _ in 0 ..< 2 {
            let offer = try await fixture.offer(contents: contents)
            #expect(offer.error == nil)
            #expect(offer.identifier == reportID)
            #expect(offer.version == "unfetched:v1")
            #expect(offer.fetchesContents, "Otherwise this Mac would show its own contents as the server's version.")
        }

        #expect(fixture.server[reportPath]?.contents == theirs)
        #expect(fixture.server[copyPath]?.contents == contents)
        #expect(fixture.writes == ["PUT"])
        #expect(fixture.downloads == 2 * downloads)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.downloaded == false)
    }

    /// - Parameter status: With 200, only a part of the file arrives.
    @Test(arguments: [200, 503])
    func anInterruptedComparisonDecidesNothing(status: Int) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let part = Data(UUID().uuidString.utf8)
        fixture.server[reportPath]?.contents = part + part
        fixture.server.answer { $0.method == "GET" ? .init(status: status, body: part) : nil }

        let offer = try await fixture.offer(contents: part + part)

        #expect((offer.error as? CocoaError)?.code == .fileWriteUnknown || (offer.error as? NSFileProviderError)?.code == .serverUnreachable)
        #expect(!offer.fetchesContents)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)
        #expect(Self.temporaryFiles(beginningWith: part).isEmpty)

        fixture.server.answer(with: nil)
        #expect(try await fixture.offer(contents: part + part).identifier == reportID)
        #expect(fixture.writes.isEmpty)
        #expect(Self.temporaryFiles(beginningWith: part).isEmpty)
    }

    /// What was compared must be what is adopted, whichever of the two versions the file here equals.
    @Test(arguments: [mine, theirs])
    func aFileThatChangesDuringTheComparisonIsComparedAgain(contents: Data) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let server = fixture.server
        server.run { request in
            guard request.method == "GET" else { return }
            server[reportPath]?.etag = "v2"
            server[reportPath]?.contents = mine
        }

        let offer = try await fixture.offer(contents: contents)

        #expect((offer.error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)

        server.run(beforeAnswer: nil)
        let next = try await fixture.offer(contents: contents)
        #expect(next.error == nil)
        #expect(next.version == (contents == theirs ? "unfetched:v2" : "v2"))
        #expect(next.fetchesContents == (contents == theirs))
        #expect(server[copyPath]?.contents == (contents == theirs ? theirs : nil))
    }

    /// The Mac still has the old contents then, so an edit of them must not replace the server's newer ones.
    @Test(arguments: [nil, Data(), NSFileProviderItemVersion.beforeFirstSyncComponent])
    func anEditMadeBeforeTheNewContentsArrivedIsKeptAsACopy(base: Data?) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let offer = try await fixture.adoptWithoutGettingTheNewContents()
        let version = base ?? Data((offer.version ?? "").utf8)

        _ = try await fixture.modify(baseVersion: version)
        #expect(fixture.writes.isEmpty, "The server's version is not this Mac's to replace.")
        try await fixture.recordItems()
        let saved = try await fixture.modify(baseVersion: version)

        #expect(saved.error == nil)
        #expect(!fixture.server.requests.contains { $0.headers.values.contains { $0.contains("unfetched") } })
        #expect(fixture.server[reportPath]?.contents == newer)
        #expect(fixture.server[copyPath]?.contents == fixture.edit)
        #expect(try fixture.situations == [.changedOnBothSides])
    }

    @Test func aListingBeforeTheContentsArriveDoesNotMakeThemKnown() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let offer = try await fixture.adoptWithoutGettingTheNewContents()
        let latest = Data("changed again".utf8)
        fixture.changeOnServer(to: latest, etag: "v3")
        try await fixture.recordItems()
        let version = Data((offer.version ?? "").utf8)

        _ = try await fixture.modify(baseVersion: version)
        try await fixture.recordItems()
        _ = try await fixture.modify(baseVersion: version)

        #expect(fixture.server[reportPath]?.contents == latest)
        #expect(fixture.server[copyPath]?.contents == fixture.edit)
    }

    @Test func anEditOfTheContentsWhichArrivedAfterAllIsUploaded() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        _ = try await fixture.adoptWithoutGettingTheNewContents()
        let fetched = await fixture.fetch()
        #expect(fetched.contents == newer)

        let saved = try await fixture.modify(baseVersion: fetched.version)

        #expect(saved.error == nil)
        #expect(fixture.server[reportPath]?.contents == fixture.edit)
        #expect(try fixture.situations.isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.contentVersion == fixture.server[reportPath]?.etag)
    }

    /// Whatever macOS does next with the version the download returned is based on contents it has.
    @Test(arguments: ["adopted", "conflict"], ["save", "save after a restart", "save after removing the download", "delete", "trash"])
    func afterTheDownloadArrivedNothingIsInDoubt(askedAfter cause: String, then action: String) async throws {
        var fixture = UnknownItemFixture(offersTrash: action == "trash")
        defer { fixture.finish() }
        if action == "trash" {
            fixture.server.setListsTrash()
        }
        try await fixture.askToDownload(after: cause)
        var fetched = await fixture.fetch()
        try #require(fetched.error == nil)
        if action == "save after removing the download" {
            fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: false, visitedDirectory: nil)])
            fetched = await fixture.fetch()
            try #require(fetched.error == nil)
        }
        if action == "save after a restart" {
            fixture = try UnknownItemFixture(restarting: fixture)
        }
        let questions = try fixture.situations
        #expect(questions == (cause == "conflict" ? [.changedOnBothSides] : []))
        let writes = fixture.writes

        switch action {
            case "delete", "trash":
                let error = action == "trash" ? await fixture.trash(baseVersion: fetched.version) : await fixture.delete(reportID, baseVersion: fetched.version)
                #expect(error == nil)
                #expect(fixture.server[reportPath] == nil)
                #expect(fixture.server.trashedContents == (action == "trash" ? [newer] : []))
                // With one of the two versions gone there is nothing left to choose, and the other one stays.
                #expect(try fixture.situations.isEmpty)
                #expect(fixture.server[copyPath]?.contents == (cause == "conflict" ? fixture.edit : nil))
            default:
                #expect(try await fixture.modify(baseVersion: fetched.version).error == nil)
                #expect(fixture.writes == writes + ["PUT"])
                #expect(fixture.server[reportPath]?.contents == fixture.edit)
                #expect(try fixture.situations == questions)
        }
    }

    @Test func aVersionTheServerGotDuringTheDownloadIsNotReplaced() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.askToDownload(after: "adopted")
        let server = fixture.server
        let latest = Data("changed again".utf8)
        server.run { request in
            guard request.method == "GET" else { return }
            server[reportPath]?.etag = "v3"
            server[reportPath]?.contents = latest
        }
        let fetched = await fixture.fetch()
        server.run(beforeAnswer: nil)

        _ = try await fixture.modify(baseVersion: fetched.version)

        #expect(server[reportPath]?.contents == latest)
    }

    /// A listing records the newer version while the older one is downloaded.
    @Test func aDownloadOfAnOlderVersionThanTheRecordedOneIsNotTheNewOne() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.askToDownload(after: "adopted")
        let manager = fixture.manager
        fixture.server.run { request in
            guard request.method == "GET", var row = manager.itemMetadata(ocId: reportID) else { return }
            row.etag = "v3"
            manager.addItemMetadata(row)
        }

        let fetched = await fixture.fetch()

        #expect(fetched.error != nil)
        #expect(manager.itemMetadata(ocId: reportID)?.awaitsContents == true)
    }

    /// The process ended during an upload, and macOS asks for the contents.
    @Test func aDownloadBesideAnAbandonedUploadHasArrivedToo() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.askToDownload(after: "adopted")
        var abandoned = try #require(fixture.manager.itemMetadata(ocId: reportID))
        abandoned.status = Status.inUpload.rawValue
        abandoned.uploaded = false
        abandoned.session = UUID().uuidString
        fixture.manager.addItemMetadata(abandoned)

        let fetched = await fixture.fetch()

        #expect(fetched.error == nil)
        #expect(fetched.version == Data("v2".utf8))
    }

    @Test func aFileWhoseNewContentsNeverArrivedIsNotDeletedUnasked() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let offer = try await fixture.adoptWithoutGettingTheNewContents()

        let error = await fixture.delete(reportID, baseVersion: Data((offer.version ?? "").utf8))

        #expect(error != nil)
        #expect(fixture.server[reportPath]?.contents == newer)
    }

    @Test func aCancelledComparisonDecidesNothing() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let (downloads, download) = AsyncStream<Void>.makeStream()
        fixture.server.answer { request in
            guard request.method == "GET", request.path.hasSuffix(reportPath) else { return nil }
            download.yield()
            return .unanswered
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try theirs.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let (errors, answer) = AsyncStream<(any Error)?>.makeStream()

        let progress = fixture.provider.createItem(
            basedOn: ItemTemplate("template", "Report.txt", in: .init(folderID), contentType: .plainText), fields: [.contents], contents: url,
            options: .mayAlreadyExist, request: NSFileProviderRequest()
        ) { answer.yield($3) }
        _ = try await nextTestValue(from: downloads)
        progress.cancel()

        let error = try #require(try await nextTestValue(from: errors))
        #expect((error as? CocoaError)?.code == .userCancelled)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)
    }

    private static func temporaryFiles(beginningWith contents: Data) -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: [.isRegularFileKey])
        return (files ?? []).filter { url in
            // Other programs keep pipes there. Reading one waits for them and takes their data.
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let file = try? FileHandle(forReadingFrom: url)
            else { return false }
            defer { try? file.close() }
            return (try? file.read(upToCount: contents.count)) == contents
        }
    }

    /// macOS must keep the file and offer it again.
    @Test func aFileWhoseCopyIsRefusedStaysOnThisMac() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }

        let offer = try await fixture.offer(contents: mine)

        #expect((offer.error as? NSFileProviderError)?.code == .insufficientQuota)
        #expect(!offer.fetchesContents)
        #expect(try fixture.manager.openFailures().totalCount == 1)
    }

    @Test func aFileTheServerDoesNotHaveIsUploaded() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        let offer = try await fixture.offer("Mine.txt", contents: mine)

        #expect(offer.error == nil)
        #expect(offer.identifier == fixture.server["Folder/Mine.txt"]?.ocId)
        #expect(fixture.server["Folder/Mine.txt"]?.contents == mine)
    }

    @Test func aFileThatWasNotDownloadedIsTheServersItem() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        let offer = try await fixture.offer()

        #expect(offer.error == nil)
        #expect(offer.identifier == reportID)
        #expect(!offer.fetchesContents)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.downloaded == false)
    }

    /// Without an item and without an error macOS removes it, and there are no contents to lose.
    @Test(arguments: ["Gone.txt", "Gone.ignored"])
    func aFileThatWasNotDownloadedAndIsNotOnTheServerIsNoItem(name: String) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.ignored"], log: FileProviderLogMock())

        let offer = try await fixture.offer(name)

        #expect(offer.error == nil)
        #expect(offer.identifier == nil)
        #expect(fixture.writes.isEmpty)
    }

    /// A server which cannot be asked proves nothing.
    @Test(arguments: [nil, theirs])
    func withoutAnAnswerFromTheServerTheFileStays(contents: Data?) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        fixture.server.answer { $0.path.hasSuffix(".txt") ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

        let offer = try await fixture.offer(contents: contents)

        #expect((offer.error as? NSFileProviderError)?.code == .serverUnreachable)
        #expect(fixture.writes.isEmpty)
    }

    /// The ignore list only keeps new files from being uploaded.
    @Test func anIgnoredNameTheServerHasIsMatchedToo() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.txt"], log: FileProviderLogMock())
        fixture.server[reportPath]?.checksum = checksum(theirs)

        let offer = try await fixture.offer(contents: theirs)

        #expect(offer.error == nil)
        #expect(offer.identifier == reportID)
    }

    @Test func withoutTheOptionAnIdenticalFileIsANameCollision() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server[reportPath]?.checksum = checksum(theirs)

        let offer = try await fixture.offer(contents: theirs, options: [])

        #expect((offer.error as? NSFileProviderError)?.code == .filenameCollision)
        #expect(fixture.server[copyPath] == nil)
    }

    // MARK: - Files only the server changed

    /// A search can have recorded the server's new version already, which macOS does not have.
    @Test(arguments: [false, true], [false, true])
    func aDownloadedFileWhichOnlyTheServerChangedIsNoConflict(isRebuilt: Bool, isRecordedAgain: Bool) async throws {
        var fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.download()
        fixture.changeOnServer()
        if isRecordedAgain {
            try await fixture.recordItems()
        }
        if isRebuilt {
            fixture = try fixture.rebuildingDatabase()
        }
        fixture.beginImport()

        try await fixture.expectTheServersVersionWithoutACopy(of: theirs)

        #expect(fixture.manager.itemMetadata(ocId: reportID)?.downloaded == false)
        #expect(await fixture.fetch().contents == newer)
    }

    @Test(arguments: [false, true])
    func anEditOfADownloadedFileIsStillKeptAsACopy(isRebuilt: Bool) async throws {
        var fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.download()
        fixture.changeOnServer()
        if isRebuilt {
            fixture = try fixture.rebuildingDatabase()
        }
        fixture.beginImport()

        try await fixture.expectACopy(of: mine)
    }

    /// An older version put back on this Mac is a change, although the server had it once.
    @Test func contentsFromBeforeTheLastDownloadAreKeptAsACopy() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.download()
        fixture.changeOnServer()
        try await fixture.download()
        fixture.changeOnServer(to: Data("third".utf8), etag: "v3")
        fixture.beginImport()

        try await fixture.expectACopy(of: theirs)
    }

    @Test(arguments: [false, true])
    func anUploadedEditWhichOnlyTheServerChangedSinceIsNoConflict(isRebuilt: Bool) async throws {
        var fixture = UnknownItemFixture()
        defer { fixture.finish() }
        #expect(try await fixture.modify().error == nil)
        fixture.changeOnServer()
        if isRebuilt {
            fixture = try fixture.rebuildingDatabase()
        }
        fixture.beginImport()

        try await fixture.expectTheServersVersionWithoutACopy(of: fixture.edit)
    }

    @Test func anUploadedNewFileWhichOnlyTheServerChangedSinceIsNoConflict() async throws {
        var fixture = UnknownItemFixture()
        defer { fixture.finish() }
        #expect(try await fixture.create().error == nil)
        fixture.changeOnServer("Folder/New.txt")
        fixture = try fixture.rebuildingDatabase()
        fixture.beginImport()

        try await fixture.expectTheServersVersionWithoutACopy(of: fixture.edit, name: "New.txt")
    }

    /// The server can have got the edit or not. Putting the earlier contents back is a change either way.
    @Test(arguments: [false, true])
    func contentsSharedBeforeAnUnsentEditAreKeptAsACopy(isRebuilt: Bool) async throws {
        var fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.download()
        fixture.server.answer { $0.method == "PUT" ? .offline : nil }
        #expect(try await fixture.modify().error != nil)
        fixture.server.answer(with: nil)
        fixture.changeOnServer()
        if isRebuilt {
            fixture = try fixture.rebuildingDatabase()
        }
        fixture.beginImport()

        let offer = try await fixture.offer(contents: theirs)

        #expect(offer.error == nil)
        #expect(fixture.server[copyPath]?.contents == theirs)
    }

    @Test func aCancelledDeletionKeepsTheCopy() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.download()
        let mark = PendingDecisionRecord(
            itemIdentifier: reportID, situation: PendingDecisionRecord.noSituation, operation: SyncOperationKind.delete.rawValue, name: "Report.txt",
            path: nil, baseVersion: nil, contentsDigest: nil, reason: nil, state: .deletionCancelled, choice: nil, revision: 1, date: 0
        )
        try fixture.manager.database.write(durability: .full) { try mark.insert($0) }
        fixture.changeOnServer()
        fixture.beginImport()

        try await fixture.expectACopy(of: theirs)
    }

    /// A file downloaded by an earlier build has no record until it is found equal once.
    @Test func aFileFoundEqualOnceIsNoConflictTheNextTime() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.beginImport()
        #expect(try await fixture.offer(contents: theirs).error == nil)
        fixture.changeOnServer()
        fixture.manager.noteBackingStore(Data("third".utf8))

        try await fixture.expectTheServersVersionWithoutACopy(of: theirs)
    }

    @Test func withoutARecordNothingTellsWhichSideChanged() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        fixture.changeOnServer()
        fixture.beginImport()

        try await fixture.expectACopy(of: theirs)
    }

    @Test func theOldContentsOfferedAgainAfterAFailedDownloadAreNoConflict() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        _ = try await fixture.adoptWithoutGettingTheNewContents()
        fixture.manager.noteBackingStore(Data("third".utf8))

        try await fixture.expectTheServersVersionWithoutACopy(of: theirs)
    }

    /// An edit after the record was made is kept as a copy, however the record came about.
    @Test(arguments: ["upload", "new file", "found equal"])
    func anEditSinceTheRecordIsKeptAsACopy(recordedBy: String) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        var name = "Report.txt"
        switch recordedBy {
            case "upload":
                #expect(try await fixture.modify().error == nil)
            case "new file":
                name = "New.txt"
                #expect(try await fixture.create().error == nil)
            default:
                fixture.beginImport()
                #expect(try await fixture.offer(contents: theirs).error == nil)
        }
        fixture.changeOnServer("Folder/\(name)")
        fixture.manager.noteBackingStore(Data("third".utf8))
        fixture.manager.noteBackingStore(Data("fourth".utf8))

        let offer = try await fixture.offer(name, contents: mine)

        #expect(offer.error == nil)
        #expect(try fixture.situations == [.foundDifferent])
    }

    /// A download or upload which ends after the edit was offered records contents again.
    @Test func anUnsentEditOutweighsTheRecord() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let file = try Self.file(with: theirs)
        defer { try? FileManager.default.removeItem(at: file) }
        try fixture.manager.noteUnsentEdit(of: .init(
            operation: .init(kind: .modify, item: .init(reportID)), baseVersion: nil, contents: file, progress: Progress(), server: ServerAccess(fixture.server.kit)
        ))

        fixture.manager.noteSyncedContents(at: file, ofItem: reportID)

        #expect(!fixture.manager.isUnchangedSinceSync(file, ofItem: reportID))
    }

    @Test(arguments: [PendingDecisionRecord.State.asked, .cancelled, .cancelledBeforeImport])
    func aHeldOrCancelledUploadOutweighsTheRecord(state: PendingDecisionRecord.State) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let file = try Self.file(with: theirs)
        defer { try? FileManager.default.removeItem(at: file) }
        fixture.manager.noteSyncedContents(at: file, ofItem: reportID)
        #expect(fixture.manager.isUnchangedSinceSync(file, ofItem: reportID))
        let held = PendingDecisionRecord(
            itemIdentifier: reportID, situation: PendingDecisionRecord.noSituation, operation: SyncOperationKind.modify.rawValue, name: "Report.txt",
            path: nil, baseVersion: nil, contentsDigest: nil, reason: nil, state: state, choice: nil, revision: 1, date: 0
        )

        try fixture.manager.database.write(durability: .full) { try held.insert($0) }

        #expect(!fixture.manager.isUnchangedSinceSync(file, ofItem: reportID))
    }

    @Test func aQuestionAboutVersionsOutweighsTheRecord() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let file = try Self.file(with: theirs)
        defer { try? FileManager.default.removeItem(at: file) }
        fixture.manager.noteSyncedContents(at: file, ofItem: reportID)
        let question = VersionQuestionRecord(
            itemIdentifier: reportID, copyIdentifier: "", situation: QuestionSituation.changedOnBothSides.rawValue, name: "Report.txt",
            path: nil, version: "v1", revision: 1, date: 0
        )

        try fixture.manager.database.write(durability: .full) { try question.insert($0) }

        #expect(!fixture.manager.isUnchangedSinceSync(file, ofItem: reportID))
    }

    /// The offered contents can have been changed here, also when nothing can be done with them yet.
    @Test func contentsOfferedWhileTheExtensionCannotServeForgetTheRecord() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let file = try Self.file(with: theirs)
        defer { try? FileManager.default.removeItem(at: file) }
        fixture.manager.noteSyncedContents(at: file, ofItem: reportID)
        fixture.provider.ncAccount = nil

        #expect(try await fixture.modify().error != nil)

        #expect(!fixture.manager.isUnchangedSinceSync(file, ofItem: reportID))
    }

    private static func file(with contents: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: url)
        return url
    }

    // MARK: - Folders

    /// A package on the server is a folder like any other.
    @Test(arguments: [("Folder", UTType.folder), ("Tool.app", .applicationBundle)])
    func anExistingFolderIsTheServersItemAndKeepsItsChildren(name: String, contentType: UTType) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Tool.app"] = .init(number: 51, directory: true, etag: "tool-1")
        try await fixture.recordItems()

        let offer = try await fixture.offer(name, contentType: contentType, in: .rootContainer)

        #expect(offer.error == nil)
        #expect(offer.identifier == fixture.server[name]?.ocId)
        #expect(fixture.server[reportPath]?.contents == theirs)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.deleted == false)
        #expect(fixture.writes.isEmpty)
        #expect(offer.identifier.flatMap { fixture.manager.itemMetadata(ocId: $0) }?.visitedDirectory == true, "Otherwise its changes would not be looked for.")
    }

    @Test func aFolderTheServerDoesNotHaveIsCreated() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        let offer = try await fixture.offer("Mine", contentType: .folder, in: .rootContainer)

        #expect(offer.error == nil)
        #expect(offer.identifier == fixture.server["Mine"]?.ocId)
        #expect(fixture.writes == ["MKCOL"])
    }

    /// macOS deletes an item it gets no answer for, a folder with everything in it, and would replace a folder by a file.
    @Test(arguments: [nil, false, true])
    func anItemOfUnknownTypeIsNotMatched(serverHasFolder: Bool?) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Unknown"] = serverHasFolder.map { .init(number: 50, directory: $0, etag: "v1") }

        let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.createItem(basedOn: UntypedItem(), fields: [], contents: nil, options: .mayAlreadyExist, request: NSFileProviderRequest()) { answer($3) }
        }

        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(fixture.writes.isEmpty)
        #expect(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(50)) == nil)
    }

    // MARK: - Changes on the server

    @Test func aFolderOfferedAfterASearchIsSearchedToo() async throws {
        let fixture = UnknownItemFixture.withNestedFolders()
        defer { fixture.finish() }
        fixture.beginImport()
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.search()
        try await fixture.offerFolder("Sub", in: .init(folderID))
        #expect(fixture.manager.finishImport())

        try await fixture.search()

        #expect(fixture.knowsNewFile)
        #expect(try fixture.hasReadChanges)
    }

    /// The search passed the folder before macOS offered it, and ends after the import.
    @Test func aSearchAcrossTheEndOfTheImportLeavesNothingOut() async throws {
        let fixture = UnknownItemFixture.withNestedFolders(sibling: "Folder/Other")
        defer { fixture.finish() }
        fixture.beginImport()
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.offerFolder("Other", in: .init(folderID))
        fixture.server.run { request in
            guard request.path.hasSuffix("/Folder/Other"), request.headers["Depth"] == "1", fixture.manager.remoteChanges == .importing else { return }
            try? await fixture.offerFolder("Sub", in: .init(folderID))
            #expect(fixture.manager.finishImport())
        }

        try await fixture.search()
        #expect(fixture.manager.remoteChanges == .unread)
        try await fixture.search()

        #expect(fixture.knowsNewFile)
        #expect(try fixture.hasReadChanges)
    }

    /// A large account needs several searches, which remember what the earlier ones covered.
    @Test func searchesDuringTheImportDoNotCountForLaterOnes() async throws {
        let fixture = UnknownItemFixture.withNestedFolders(sibling: "Another")
        defer { fixture.finish() }
        fixture.beginImport()
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.offerFolder("Another", in: .rootContainer)
        for _ in 0 ..< 2 {
            try await fixture.search(isCut: true)
        }
        #expect(fixture.manager.scannedRemoteStates()?.count == 2, "Each search goes on where the one before stopped.")
        try await fixture.offerFolder("Sub", in: .init(folderID))
        #expect(fixture.manager.finishImport())

        var searches = 0
        while try !fixture.hasReadChanges, searches < 5 {
            try await fixture.search(isCut: true)
            searches += 1
        }

        #expect(try fixture.hasReadChanges)
        #expect(fixture.knowsNewFile)
    }

    /// Two folders are merged. Nothing else tells that the changes in the inner one count from now on.
    @Test func aMergedFolderIsSearchedToo() async throws {
        let fixture = UnknownItemFixture.withNestedFolders()
        defer { fixture.finish() }
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.search()
        #expect(!fixture.knowsNewFile)

        try await fixture.offerFolder("Sub", in: .init(folderID))
        try await fixture.search()

        #expect(fixture.knowsNewFile)
    }

    /// A folder can also be offered late, after a temporary error, or merged at any time.
    @Test(arguments: [false, true])
    func aFolderOfferedDuringASearchIsSearchedToo(afterImport: Bool) async throws {
        let fixture = UnknownItemFixture.withNestedFolders(sibling: "Folder/Other")
        defer { fixture.finish() }
        if afterImport {
            fixture.beginImport()
        }
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.offerFolder("Other", in: .init(folderID))
        #expect(fixture.manager.finishImport())
        let subID = UnknownItemFixture.identifier(50)
        fixture.server.run { request in
            guard request.path.hasSuffix("/Folder/Other"), request.headers["Depth"] == "1", fixture.manager.itemMetadata(ocId: subID)?.visitedDirectory == false else { return }
            try? await fixture.offerFolder("Sub", in: .init(folderID))
        }

        try await fixture.search()
        #expect(fixture.manager.itemMetadata(ocId: subID)?.visitedDirectory == true)
        #expect(try !fixture.hasReadChanges)
        try await fixture.search()

        #expect(fixture.knowsNewFile)
        #expect(try fixture.hasReadChanges)
    }

    /// Not every way a folder becomes visited forgets the state above it.
    ///
    /// - Parameter isCreated: The user creates a folder the server already has. Otherwise the database holds the state from before.
    @Test(arguments: [false, true])
    func aStoredStateAboveAnUnreadFolderDoesNotLast(isCreated: Bool) async throws {
        let fixture = UnknownItemFixture.withNestedFolders()
        defer { fixture.finish() }
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.search()
        #expect(try fixture.hasReadChanges)
        if isCreated {
            #expect(try await fixture.offer("Sub", contentType: .folder, options: []).error == nil)
        } else {
            try fixture.materialize(UnknownItemFixture.identifier(50))
        }

        try await fixture.search()
        #expect(try fixture.hasReadChanges == fixture.knowsNewFile, "A search which passed the folder is not complete.")
        try await fixture.search()

        #expect(fixture.knowsNewFile)
        #expect(try fixture.hasReadChanges)
    }

    /// The folder keeps the state from when it held a downloaded file, so nothing shows that it was not read since.
    @Test(arguments: [[], NSFileProviderCreateItemOptions.mayAlreadyExist])
    func aFolderReadLongAgoIsReadAgain(options: NSFileProviderCreateItemOptions) async throws {
        let fixture = UnknownItemFixture.withNestedFolders()
        defer { fixture.finish() }
        let newFile = fixture.server["Folder/Sub/New.txt"]
        fixture.server["Folder/Sub/New.txt"] = nil
        fixture.server["Folder/Sub/Old.txt"] = .init(number: 54, etag: "v1", contents: mine)
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.offerFolder("Sub", in: .init(folderID))
        try await fixture.search()
        let subID = UnknownItemFixture.identifier(50)
        try #require(fixture.manager.scannedRemoteStates(ocIds: [subID])?.count == 1)
        fixture.manager.setMaterializationStates([(ocId: subID, downloaded: nil, visitedDirectory: false)])
        fixture.server["Folder/Sub/New.txt"] = newFile
        fixture.server["Folder/Sub"]?.etag = "sub-2"
        fixture.server["Folder"]?.etag = "folder-2"
        try await fixture.search()
        try #require(!fixture.knowsNewFile)

        #expect(try await fixture.offer("Sub", contentType: .folder, options: options).error == nil)
        try await fixture.search()

        #expect(fixture.knowsNewFile)
        #expect(try fixture.hasReadChanges)
    }

    /// The search has listed the folder above, and still reads a sibling when the folder appears with its state from before.
    ///
    /// - Parameter options: Empty when the user creates a folder the server already has.
    @Test(arguments: [[], NSFileProviderCreateItemOptions.mayAlreadyExist])
    func aStateFromBeforeDoesNotOutliveASearch(options: NSFileProviderCreateItemOptions) async throws {
        let fixture = UnknownItemFixture.withNestedFolders(sibling: "Folder/Other")
        defer { fixture.finish() }
        let subID = UnknownItemFixture.identifier(50)
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.offerFolder("Other", in: .init(folderID))
        try await fixture.search()
        fixture.manager.recordScannedRemoteStates([subID: "old"], forgetting: [folderID])
        fixture.server["Folder/Other"]?.etag = "sibling-2"
        fixture.server["Folder"]?.etag = "folder-2"
        let isOffered = OSAllocatedUnfairLock(initialState: false)
        fixture.server.run { request in
            guard request.path.hasSuffix("/Folder/Other"), request.headers["Depth"] == "1", !isOffered.withLock({ let wasOffered = $0; $0 = true; return wasOffered }) else { return }
            _ = try? await fixture.offer("Sub", contentType: .folder, options: options)
        }

        for _ in 0 ..< 3 {
            try await fixture.search()
        }

        #expect(fixture.manager.itemMetadata(ocId: subID)?.visitedDirectory == true)
        #expect(fixture.knowsNewFile)
        #expect(try fixture.hasReadChanges)
    }

    /// The search runs between the creation on the server and its record.
    @Test func aFolderCreatedDuringASearchDoesNotKeepSearchesFromEnding() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.offerFolder("Folder", in: .rootContainer)
        try await fixture.search()
        let isSearched = OSAllocatedUnfairLock(initialState: false)
        fixture.server.run { request in
            guard request.path.hasSuffix("/Folder/Mine"), request.method == "PROPFIND", !isSearched.withLock({ let wasSearched = $0; $0 = true; return wasSearched }) else { return }
            fixture.server["Folder"]?.etag = "folder-2"
            try? await fixture.search()
        }

        #expect(try await fixture.offer("Mine", contentType: .folder, options: []).error == nil)
        #expect(isSearched.withLock { $0 })
        for _ in 0 ..< 2 {
            try await fixture.search()
        }

        #expect(try fixture.hasReadChanges)
    }

    // MARK: - A failed upload from before

    /// - Parameters:
    ///   - status: 507 leaves the server's version, 412 means that it has another one.
    ///   - reached: The server has the edit although it refused it, for example from another Mac.
    @Test(arguments: [507, 412], [false, true])
    func aFailedUploadFromBeforeDoesNotKeepTheItemBack(status: Int, reached: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        try fixture.materialize(folderID)
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        if status == 412 {
            fixture.server[reportPath]?.etag = "v2"
            fixture.server[reportPath]?.contents = Data("somebody else's".utf8)
        } else {
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(status, "InsufficientStorage") : nil }
        }
        #expect(try await fixture.modify().error != nil)
        try #require(fixture.manager.itemMetadata(ocId: reportID)?.retainsLocalUpload == true)
        fixture.server.answer(with: nil)
        if reached {
            fixture.server[reportPath]?.etag = "v3"
            fixture.server[reportPath]?.contents = fixture.edit
        }
        fixture.beginImport()

        let offer = try await fixture.offer(contents: fixture.edit)

        #expect(offer.error == nil)
        #expect(offer.fetchesContents == !reached)
        #expect(fixture.server[copyPath]?.contents == (reached ? nil : fixture.edit))
        let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
        #expect(row.etag == fixture.file?.etag)
        #expect(!row.retainsLocalUpload)
        #expect(row.uploadRecovery == nil)
        #expect(await fixture.fetch().contents == fixture.file?.contents)

        #expect(fixture.manager.finishImport())
        fixture.server[reportPath]?.etag = "v4"
        fixture.server[reportPath]?.contents = Data("later".utf8)
        fixture.server["Folder"]?.etag = "folder-2"
        try await fixture.search()
        #expect(try fixture.hasReadChanges)
        #expect(await fixture.fetch().contents == Data("later".utf8))
    }
}
