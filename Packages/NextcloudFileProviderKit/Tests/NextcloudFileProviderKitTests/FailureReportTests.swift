//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import Testing
import TestInterface

/// What macOS is told when an upload, a rename or a deletion fails.
@Suite("Failures reported to macOS", .serialized)
struct FailureReportTests {
    /// By `NSFileProviderReplicatedExtension.h`, macOS retries these without being told that the problem is solved.
    private static func isRetried(_ error: (any Error)?) -> Bool {
        if let error = error as? CocoaError {
            return error.code != .userCancelled
        }
        return (error as? NSFileProviderError)?.code == .serverUnreachable
    }

    private static let temporaryFailures: [NKError] = [400, 405, 408, 409, 413, 418, 423, 429, 500, 502, 503, 504, 520, 522, 524].map {
        NKError(statusCode: $0, fallbackDescription: "Failed")
    } + [
        NKError(error: URLError(.timedOut)),
        NKError(error: URLError(.serverCertificateHasUnknownRoot)),
        .errorChunkNoEnoughMemory,
        .errorChunkCreateFolder,
        .errorChunkMoveFile,
        .invalidResponseError,
        NKError(error: POSIXError(.EIO)),
        NKError(error: CocoaError(.fileReadNoSuchFile))
    ]

    private let account: Account
    private let root: MockRemoteItem
    private let folder: MockRemoteItem
    private let file: MockRemoteItem
    private let manager: FilesDatabaseManager
    private let remote: MockRemoteInterface

    init() {
        let account = DatabaseTestSuites.isolatedAccount()
        func makeItem(_ identifier: String, _ name: String, directory: Bool = false) -> MockRemoteItem {
            MockRemoteItem(
                identifier: identifier, versionIdentifier: "v1", name: name, remotePath: account.davFilesUrl + "/" + name, directory: directory,
                data: directory ? nil : Data("server".utf8), account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
            )
        }
        self.account = account
        root = MockRemoteItem.rootItem(account: account)
        folder = makeItem("folder", "Folder", directory: true)
        file = makeItem("file", "Report.txt")
        root.addChild(folder)
        root.addChild(file)
        manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(folder.toItemMetadata(account: account))
        manager.addItemMetadata(file.toItemMetadata(account: account))
        remote = MockRemoteInterface(account: account, rootItem: root)
    }

    private func item(_ metadata: SendableItemMetadata, in parent: NSFileProviderItemIdentifier = .rootContainer) -> Item {
        Item(metadata: metadata, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: manager)
    }

    private func withContents<T>(_ body: (URL) async -> T) async throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("local edit".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await body(url)
    }

    private func createFile(in parent: NSFileProviderItemIdentifier = .rootContainer, usingChunks: Bool = false) async throws -> (Item?, (any Error)?) {
        var metadata = SendableItemMetadata(ocId: "local", fileName: "New.txt", account: account)
        metadata.classFile = NKTypeClassFile.document.rawValue
        let template = item(metadata, in: parent)
        return try await withContents { url in
            await Item.create(
                basedOn: template, contents: url, account: account, remoteInterface: remote,
                forcedChunkSize: usingChunks ? 4 : nil, progress: Progress(), dbManager: manager, log: FileProviderLogMock()
            )
        }
    }

    private func editFile(fields: NSFileProviderItemFields = [.contents], target: Item? = nil, usingChunks: Bool = false) async throws -> (Item?, (any Error)?) {
        let known = try item(#require(manager.itemMetadata(ocId: file.identifier)))
        let version = NSFileProviderItemVersion(contentVersion: Data("v1".utf8), metadataVersion: Data())
        return try await withContents { url in
            await known.modify(
                itemTarget: target ?? known, baseVersion: version, changedFields: fields, contents: fields.contains(.contents) ? url : nil,
                forcedChunkSize: usingChunks ? 4 : nil, dbManager: manager
            )
        }
    }

    @Test(arguments: temporaryFailures)
    func aTemporaryFailureIsRetried(failure: NKError) async throws {
        remote.uploadError = failure
        let (created, creationError) = try await createFile()
        #expect(created == nil)
        #expect(Self.isRetried(creationError), "new file: \(String(describing: creationError))")

        let (edited, editError) = try await editFile()
        #expect(edited == nil)
        #expect(Self.isRetried(editError), "edit: \(String(describing: editError))")

        remote.deleteError = failure
        let deletionError = await item(folder.toItemMetadata(account: account)).delete(dbManager: manager)
        #expect(Self.isRetried(deletionError), "deletion: \(String(describing: deletionError))")
    }

    @Test(arguments: [(403, NSFileProviderError.Code.cannotSynchronize), (507, .insufficientQuota), (401, .notAuthenticated)])
    func aFailureOnlyTheUserCanSolveIsReleasedByASignal(status: Int, expected: NSFileProviderError.Code) async throws {
        remote.uploadError = NKError(statusCode: status, fallbackDescription: "Refused")

        #expect(try await (createFile().1 as? NSFileProviderError)?.code == expected)
        #expect(try await (editFile().1 as? NSFileProviderError)?.code == expected)
    }

    /// NextcloudKit refuses before it cuts the chunks or while it writes them, and the system while a folder is made.
    @Test(arguments: [
        NKError.errorChunkNoEnoughMemory,
        NKError(errorCode: -3, errorDescription: "There is not enough available disk space to proceed.", kind: .localStorageFull),
        NKError(error: CocoaError(.fileWriteOutOfSpace))
    ])
    func aFullDiskOfThisMacIsToldAsSuch(error: NKError) {
        #expect((ErrorPolicy.error(for: .server(error)) as? CocoaError)?.code == .fileWriteOutOfSpace)
    }

    @Test(arguments: [-2, -3, -4], [(Int64(0), true), (1_999_999, true), (2_000_000, false), (nil, false)] as [(Int64?, Bool)])
    func aChunkWhichCouldNotBeWrittenMeansAFullDiskOnlyWithoutRoom(code: Int, free: (bytes: Int64?, isFull: Bool)) {
        let thrown = NKError(errorCode: code, errorDescription: "Failed", kind: code == -3 ? .localStorageFull : nil)
        let answer = ErrorPolicy.error(for: .server(chunkWriteFailure(thrown, freeBytes: free.bytes))) as? CocoaError
        #expect(answer?.code == (free.isFull ? .fileWriteOutOfSpace : .fileWriteUnknown))
    }

    @Test func aFullServerIsReportedBeforeUploading() async throws {
        root.quotaAvailableBytes = 1
        #expect(try await (createFile().1 as? NSFileProviderError)?.code == .insufficientQuota)
        #expect(try await (editFile().1 as? NSFileProviderError)?.code == .insufficientQuota)
        #expect(remote.uploadOperationCount == 0)
    }

    /// The assembly fails after every chunk was sent.
    @Test(arguments: [NKError(error: URLError(.timedOut)), NKError(statusCode: 423, fallbackDescription: "Locked"), NKError(statusCode: 504, fallbackDescription: "Timeout")])
    func aFailedAssemblyOfChunksIsRetried(failure: NKError) async throws {
        remote.uploadError = failure
        #expect(try await Self.isRetried(createFile(usingChunks: true).1))
        #expect(try await Self.isRetried(editFile(usingChunks: true).1))

        remote.uploadError = nil
        let (created, creationError) = try await createFile(usingChunks: true)
        #expect(creationError == nil)
        #expect(created?.filename == "New.txt")
        #expect(root.children.filter { $0.name == "New.txt" }.map(\.data) == [Data("local edit".utf8)])
        let (_, editError) = try await editFile(usingChunks: true)
        #expect(editError == nil)
        #expect(file.data == Data("local edit".utf8))
    }

    /// With only some chunks recorded, the next attempt would rely on the server to notice that others are missing.
    @Test(arguments: [413, 423, 429])
    func aRefusedAssemblySendsEveryChunkAgain(status: Int) async throws {
        remote.uploadError = NKError(statusCode: status, fallbackDescription: "Refused")
        _ = try await editFile(usingChunks: true)
        let uploadId = try #require(remote.chunkUploadDirectories.keys.first)
        #expect(manager.remoteFileChunks(uploadId: uploadId) == [])
        #expect(remote.chunkUploadDirectories[uploadId].map { FileManager.default.fileExists(atPath: $0.path) } == false)

        remote.uploadError = nil
        #expect(try await editFile(usingChunks: true).1 == nil)
        #expect(file.data == Data("local edit".utf8))
        #expect(manager.remoteFileChunks(uploadId: uploadId) == [])
        #expect(remote.chunkUploadDirectories[uploadId].map { FileManager.default.fileExists(atPath: $0.path) } == false)
    }

    /// The server or macOS can have deleted the chunks meanwhile. The error for a missing chunk is the one for an empty or absent local file.
    @Test(arguments: [NKError(statusCode: 400, fallbackDescription: "Bad Request"), NKError(error: NSError(domain: "chunkedFile", code: -6))])
    func lostChunksAreSentAgainFromTheBeginning(failure: NKError) async throws {
        remote.uploadError = NKError(statusCode: 423, fallbackDescription: "Locked")
        _ = try await editFile(usingChunks: true)
        let uploadId = try #require(remote.chunkUploadDirectories.keys.first)
        remote.uploadError = nil
        remote.chunkTransferError = failure.errorCode == -6 ? failure : nil
        remote.uploadError = failure.errorCode == -6 ? nil : failure
        #expect(try await Self.isRetried(editFile(usingChunks: true).1))

        #expect(manager.remoteFileChunks(uploadId: uploadId) == [], "The next attempt sends every chunk.")
        remote.uploadError = nil
        remote.chunkTransferError = nil
        #expect(try await editFile(usingChunks: true).1 == nil)
        #expect(file.data == Data("local edit".utf8))
    }

    /// The listing of what the folder contained can be empty, as when a proxy answers.
    @Test func aTrashedFolderWithoutAListingDoesNotEndTheExtension() async throws {
        let remote = MockRemoteInterface(account: account, rootItem: root, rootTrashItem: MockRemoteItem.rootTrashItem(account: account))
        remote.enumerateErrorBySuffix["Folder (trashed)"] = .success
        let metadata = folder.toItemMetadata(account: account)
        func item(in parent: NSFileProviderItemIdentifier) -> Item {
            Item(metadata: metadata, parentItemIdentifier: parent, account: account, remoteInterface: remote, dbManager: manager)
        }

        let (trashed, error) = await item(in: .rootContainer).modify(
            itemTarget: item(in: .trashContainer), baseVersion: item(in: .rootContainer).itemVersion, changedFields: [.parentItemIdentifier], contents: nil, dbManager: manager
        )

        #expect(error == nil)
        #expect(trashed?.parentItemIdentifier == .trashContainer)
    }

    /// `noSuchItem` makes macOS delete the file together with the edit.
    @Test(arguments: [true, false])
    func anEditNeverReportsAMissingItem(renames: Bool) async throws {
        var target = file.toItemMetadata(account: account)
        if renames {
            target.apply(fileName: "Renamed.txt")
        }
        root.removeChild(file)
        remote.uploadError = NKError(statusCode: 404, fallbackDescription: "Not Found")

        let (_, error) = try await editFile(fields: renames ? [.contents, .filename] : [.contents], target: item(target))

        #expect((error as? NSFileProviderError)?.code == .cannotSynchronize, "\(String(describing: error))")
    }

    @Test func aMissingPreviewIsNoError() async throws {
        remote.thumbnailError = NKError(statusCode: 404, fallbackDescription: "Not Found")
        var metadata = file.toItemMetadata(account: account)
        metadata.hasPreview = true

        let (data, error) = await item(metadata).performFetchThumbnail(
            size: CGSize(width: 64, height: 64), domain: nil, progress: Progress(), cancellation: NetworkOperationCancellation(log: FileProviderLogMock())
        )

        #expect(data == nil)
        #expect(error == nil)
    }

    @Test func anEditMovedToAnUnknownFolderIsRetried() async throws {
        let target = item(file.toItemMetadata(account: account), in: .init("unknown"))

        let (_, error) = try await editFile(fields: [.contents, .parentItemIdentifier], target: target)

        #expect(Self.isRetried(error), "\(String(describing: error))")
    }
}
