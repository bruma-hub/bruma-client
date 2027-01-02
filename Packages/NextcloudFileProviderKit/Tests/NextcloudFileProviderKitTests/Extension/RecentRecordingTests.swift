//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)

private extension FileProviderExtension {
    func recent() async -> [TransferRecord] {
        await UnknownItemFixture.waitForAnswer { answer in getRecentTransfers { answer($0?.records ?? []) } }
    }
}

private extension UnknownItemFixture {
    static func known() async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture()
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        return fixture
    }

    /// The server has a trash and lists it.
    static func withTrash() async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: true)
        fixture.server.setListsTrash()
        try await fixture.recordItems()
        return fixture
    }

    func moveToTrash(_ identifier: String = reportID, name: String = "Report.txt", contentType: UTType = .plainText, editing: Bool = false) async -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, name, in: .trashContainer, contentType: contentType),
                baseVersion: .init(contentVersion: Data((contentType == .folder ? "folder-1" : "v1").utf8), metadataVersion: Data()),
                changedFields: editing ? [.parentItemIdentifier, .contents] : [.parentItemIdentifier], contents: editing ? url : nil,
                request: NSFileProviderRequest()
            ) { answer($3) }
        }
    }

    func createItem(_ name: String, contentType: UTType, contents: Data?, options: NSFileProviderCreateItemOptions = []) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate("template", name, in: .init(folderID), contentType: contentType),
                fields: contents == nil ? [.filename] : [.contents, .filename], contents: contents == nil ? nil : url, options: options, request: NSFileProviderRequest()
            ) { answer($3) }
        }
    }
}

@Suite struct RecentRecordingTests {
    @Test func aDownloadIsListed() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }

        #expect(await fixture.download(reportID) == nil)

        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.downloaded])
        #expect(records.map(\.itemIdentifier) == [reportID])
        #expect(records.map(\.name) == ["Report.txt"])
        #expect(records.map(\.path) == ["Folder/Report.txt"])
    }

    @Test func anUploadIsListedWithItsPath() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }

        #expect(try await fixture.createNew() == nil)

        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.uploaded])
        #expect(records.map(\.name) == ["New.txt"])
        #expect(records.map(\.path) == ["Folder/New.txt"])
        #expect(records.map(\.itemIdentifier) == [fixture.server["Folder/New.txt"]?.ocId])
    }

    @Test func anEditIsListedAsUploaded() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }

        #expect(try await fixture.modify().error == nil)

        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.uploaded])
        #expect(records.map(\.itemIdentifier) == [reportID])
        #expect(records.map(\.path) == ["Folder/Report.txt"])
    }

    @Test func aDeletionIsListedByName() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }

        #expect(await fixture.delete() == nil)

        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.deleted])
        #expect(records.map(\.name) == ["Report.txt"])
        #expect(records.map(\.path) == [nil])
    }

    @Test func aMoveToTheTrashIsListedAsDeleted() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }

        let error = await fixture.moveToTrash()

        #expect(error == nil)
        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.deleted])
        #expect(records.map(\.name) == ["Report.txt"])
    }

    /// The server keeps the item, and macOS gets it back without an error.
    @Test func aRefusedMoveToTheTrashIsNotListed() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "DELETE" ? DAVServerMock.davError(403, "Forbidden") : nil }

        #expect(await fixture.moveToTrash() == nil)

        #expect(fixture.server["Folder/Report.txt"] != nil)
        #expect(await fixture.provider.recent().isEmpty)
    }

    @Test func anEditSentBeforeARefusedTrashingIsListedAsUploaded() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "DELETE" ? DAVServerMock.davError(403, "Forbidden") : nil }

        _ = await fixture.moveToTrash(editing: true)

        #expect(fixture.server["Folder/Report.txt"]?.contents == fixture.edit)
        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.uploaded])
        #expect(records.map(\.itemIdentifier) == [reportID])
    }

    @Test func aFolderOnlyTrashedOnThisMacIsNotListed() async throws {
        let fixture = try await UnknownItemFixture.withTrash()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = nil
        fixture.server["Folder"] = nil

        #expect(await fixture.moveToTrash(folderID, name: "Folder", contentType: .folder) == nil)

        #expect(fixture.server.requests(method: "DELETE").isEmpty)
        #expect(await fixture.provider.recent().isEmpty)
    }

    @Test(arguments: [403, 503]) func aDeletionTheServerDoesNotCarryOutIsNotListed(status: Int) async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "DELETE" ? DAVServerMock.davError(status, "Refused") : nil }

        #expect(await fixture.delete() != nil)

        #expect(await fixture.provider.recent().isEmpty)
    }

    @Test func aCancelledDownloadIsNotListed() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }
        let (release, released) = AsyncStream<Void>.makeStream()
        let (held, isHeld) = AsyncStream<Void>.makeStream()
        fixture.server.run { request in
            guard request.method == "GET", request.path.hasSuffix("Report.txt") else { return }
            isHeld.yield()
            _ = try? await nextTestValue(from: release)
        }
        let (ends, ended) = AsyncStream<Bool>.makeStream()
        let progress = fixture.provider.fetchContents(for: .init(reportID), version: nil, request: NSFileProviderRequest()) { url, _, error in
            if let url { try? FileManager.default.removeItem(at: url) }
            ended.yield(error != nil)
        }
        try #require(try await nextTestValue(from: held) != nil)

        progress.cancel()
        released.yield()

        #expect(try await nextTestValue(from: ends) == true)
        #expect(await fixture.provider.recent().isEmpty)
    }

    /// The server refuses the edit first. macOS repeats it after a listing, and only then is the copy uploaded.
    @Test func aConflictIsListedUnderTheNameOfTheCopy() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        fixture.server["Folder/Report.txt"] = .init(number: 42, etag: "v2", contents: Data("another version".utf8))

        #expect(try await fixture.modify().error != nil)
        await MainActor.run {}
        #expect(await fixture.provider.recent().isEmpty)
        try await fixture.recordItems()

        #expect(try await fixture.modify().error == nil)

        let copy = "Folder/Report (conflicted copy).txt"
        #expect(fixture.server[copy]?.contents == fixture.edit)
        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.uploaded])
        #expect(records.map(\.name) == ["Report (conflicted copy).txt"])
        #expect(records.map(\.path) == [copy])
        #expect(records.map(\.itemIdentifier) != [reportID])
    }

    @Test func aChunkedUploadIsListed() async throws {
        let fixture = UnknownItemFixture(chunkSize: 4)
        defer { fixture.finish() }
        try await fixture.recordItems()

        #expect(try await fixture.createNew() == nil)

        #expect(!fixture.server.requests(method: "MOVE").isEmpty)
        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.uploaded])
        #expect(records.map(\.path) == ["Folder/New.txt"])
    }

    @Test func openingALockFileIsNotListed() async throws {
        let fixture = UnknownItemFixture(locks: true)
        defer { fixture.finish() }
        try await fixture.recordItems()
        let lockFile: String? = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.createItem(
                basedOn: ItemTemplate("template", "~$port.docx", in: .init(folderID), contentType: .data), fields: [.contents, .filename],
                contents: nil, request: NSFileProviderRequest()
            ) { item, _, _, _ in answer(item?.itemIdentifier.rawValue) }
        }

        _ = await fixture.download(try #require(lockFile))

        #expect(await fixture.provider.recent().isEmpty)
    }

    @Test func renamingAndNewFoldersAreNotListed() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }

        #expect(try await fixture.modify(fields: .filename, name: "Renamed.txt").error == nil)
        #expect(try await fixture.createItem("New", contentType: .folder, contents: nil) == nil)

        #expect(await fixture.provider.recent().isEmpty)
    }

    @Test func aLockFileIsNotListed() async throws {
        let fixture = UnknownItemFixture(locks: true)
        defer { fixture.finish() }
        try await fixture.recordItems()

        _ = try await fixture.createItem("~$port.docx", contentType: .data, contents: Data("lock".utf8))

        #expect(await fixture.provider.recent().isEmpty)
    }

    @Test func aFailedUploadIsNotListed() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }

        #expect(try await fixture.createNew() != nil)

        #expect(await fixture.provider.recent().isEmpty)
    }

    @Test func anItemOfferedAgainWithoutAnUploadIsNotListed() async throws {
        let fixture = try await UnknownItemFixture.known()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "PUT" ? .lost : nil }
        #expect(try await fixture.createNew() != nil)
        fixture.server.answer(with: nil)

        #expect(try await fixture.createItem("New.txt", contentType: .plainText, contents: fixture.edit, options: .mayAlreadyExist) == nil)

        #expect(fixture.server.requests(method: "PUT").count == 1)
        #expect(await fixture.provider.recent().isEmpty)
    }

    @Test func aRepairWithoutLossIsListed() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let damaged = DatabaseProblemTests()
        try damaged.fill()
        try damaged.damage(rootOf: "itemMetadata_on_fileId")

        let repaired = try damaged.open()
        #expect(fixture.provider.useDatabase(repaired, generation: fixture.provider.setupGeneration))

        let records = await fixture.provider.recent()
        #expect(records.map(\.kind) == [.databaseRepaired])
        #expect(records.map(\.name) == [""])
    }

    @Test func aHealthyDatabaseIsNotListedAsRepaired() async {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        #expect(fixture.provider.useDatabase(fixture.manager, generation: fixture.provider.setupGeneration))

        #expect(await fixture.provider.recent().isEmpty)
    }

    /// An extension of a domain which already has a list on disk.
    private func makeProviderWithList() throws -> (provider: FileProviderExtension, file: URL) {
        let directory = TestFolder.make()
        let file = directory.appendingPathComponent("recent.json")
        let entry = TransferEntry(kind: TransferKind.uploaded.rawValue, itemIdentifier: reportID, name: "Report.txt", path: nil, date: Date())
        try JSONEncoder().encode([entry]).write(to: file)
        let server = DAVServerMock()
        let provider = FileProviderExtension(
            domain: .init(identifier: .init(UUID().uuidString), displayName: "Test"), ncKit: server.kit, databaseDirectory: directory
        )
        return (provider, file)
    }

    @Test func removingTheAccountDeletesTheList() async throws {
        let (provider, file) = try makeProviderWithList()
        defer { provider.invalidate() }
        #expect(await provider.recent().count == 1)

        _ = provider.removeAccount(erasingSession: true)

        #expect(await provider.recent().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func signingOutKeepsTheList() async throws {
        let (provider, file) = try makeProviderWithList()
        defer { provider.invalidate() }

        _ = provider.removeAccount()
        _ = provider.removeAccount(erasingSession: true, keepingFailures: true)

        #expect(await provider.recent().count == 1)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
