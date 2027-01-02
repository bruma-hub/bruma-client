//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Alamofire
@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import NextcloudKit
import os
@testable import TestInterface
import Testing
import UniformTypeIdentifiers

/// A server whose uploads and downloads report their progress before they run.
private final class ReportingRemoteInterface: MockRemoteInterface, @unchecked Sendable {
    var transferProgress: Progress?

    override func upload(
        remotePath: String, localPath: String, creationDate: Date?, modificationDate: Date?, account: Account, options: NKRequestOptions,
        requestHandler: @escaping (UploadRequest) -> Void, taskHandler: @escaping (URLSessionTask) -> Void, progressHandler: @escaping (Progress) -> Void
    ) async -> (account: String, ocId: String?, etag: String?, date: NSDate?, size: Int64, response: HTTPURLResponse?, remoteError: NKError) {
        if let transferProgress {
            progressHandler(transferProgress)
        }
        return await super.upload(
            remotePath: remotePath, localPath: localPath, creationDate: creationDate, modificationDate: modificationDate, account: account,
            options: options, requestHandler: requestHandler, taskHandler: taskHandler, progressHandler: progressHandler
        )
    }

    override func downloadAsync(
        serverUrlFileName: Any, fileNameLocalPath: String, account: String, options: NKRequestOptions,
        requestHandler: @escaping (DownloadRequest) -> Void, taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
        progressHandler: @escaping (Progress) -> Void
    ) async -> (account: String, response: AFDownloadResponse<URL?>?, nkError: NKError) {
        if let transferProgress {
            progressHandler(transferProgress)
        }
        return await super.downloadAsync(
            serverUrlFileName: serverUrlFileName, fileNameLocalPath: fileNameLocalPath, account: account, options: options,
            requestHandler: requestHandler, taskHandler: taskHandler, progressHandler: progressHandler
        )
    }
}

@Suite struct TransferProgressTests {
    private static let folderID = UnknownItemFixture.identifier(41)
    private static let reportID = UnknownItemFixture.identifier(42)

    private func operation(_ kind: SyncOperationKind = .fetch, _ identifier: String = reportID) -> SyncOperation {
        SyncOperation(kind: kind, item: .init(identifier))
    }

    /// What NextcloudKit reports while it transfers a file.
    private func transfer(_ completed: Int64 = 34, of total: Int64 = 80) -> Progress {
        let progress = Progress(totalUnitCount: total)
        progress.completedUnitCount = completed
        return progress
    }

    @Test func aByteCountIsReadFromARunningTransfer() {
        let running = RunningOperations()
        let download = operation()
        let progress = Progress()
        running.begin(download, progress: progress)
        #expect(running.transferred.isEmpty)

        progress.showBytes(of: transfer())

        #expect(running.transferred[download.offer]?.completed == 34)
        #expect(running.transferred[download.offer]?.total == 80)
        running.end(download)
        #expect(running.transferred.isEmpty)
    }

    @Test func aCountOfItemsIsNotReadAsBytes() {
        let running = RunningOperations()
        let items = Progress(totalUnitCount: 5)
        running.begin(operation(), progress: items)
        #expect(running.transferred.isEmpty)

        items.showBytes(of: transfer())

        #expect(running.transferred.count == 1)
    }

    @Test func theQueueCarriesTheBytes() throws {
        let manager = DatabaseTestSuites.makeManager()
        let download = operation()

        let with = try manager.queueList(running: [download], transferred: [download.offer: (completed: 34, total: 80)]).operations
        let without = try manager.queueList(running: [download]).operations

        #expect(with.map(\.completedBytes) == [34])
        #expect(with.map(\.totalBytes) == [80])
        #expect(without.map(\.totalBytes) == [0])
    }

    @Test func theBytesSurviveTheTripToTheApp() throws {
        let operation = QueuedOperation(
            itemIdentifier: "id", operation: .fetch, purpose: .download, name: "File.txt", path: nil, waitingSince: nil, canBeCancelled: true,
            completedBytes: 34, totalBytes: 80
        )

        let data = try NSKeyedArchiver.archivedData(withRootObject: operation, requiringSecureCoding: true)
        let received = try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: QueuedOperation.self, from: data))

        #expect(received.completedBytes == 34)
        #expect(received.totalBytes == 80)
    }

    private func makeRemoteFile() -> (remote: ReportingRemoteInterface, account: Account, metadata: SendableItemMetadata, manager: FilesDatabaseManager) {
        let account = DatabaseTestSuites.isolatedAccount()
        let root = MockRemoteItem.rootItem(account: account)
        let remote = ReportingRemoteInterface(account: account, rootItem: root)
        remote.injectMock(account)
        let file = MockRemoteItem(
            identifier: "file", versionIdentifier: "0", name: "File.txt", remotePath: account.davFilesUrl + "/File.txt", data: Data("contents".utf8),
            account: account.ncKitAccount, username: account.username, userId: account.id, serverUrl: account.serverUrl
        )
        root.children.append(file)
        file.parent = root
        var metadata = file.toItemMetadata(account: account)
        metadata.downloaded = false
        let manager = DatabaseTestSuites.makeManager(account: account)
        manager.addItemMetadata(metadata)
        return (remote, account, metadata, manager)
    }

    @Test func aRunningDownloadReportsItsBytes() async {
        let (remote, account, metadata, manager) = makeRemoteFile()
        let progress = Progress()
        let item = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: account, remoteInterface: remote, dbManager: manager)
        remote.transferProgress = transfer()
        let seen = OSAllocatedUnfairLock(initialState: [Int64]())
        remote.downloadHandler = { seen.withLock { $0 = [progress.completedUnitCount, progress.totalUnitCount, progress.kind == .file ? 1 : 0] } }

        let (url, _, _) = await item.fetchContents(progress: progress, dbManager: manager)
        if let url { try? FileManager.default.removeItem(at: url) }

        #expect(seen.withLock { $0 } == [34, 80, 1])
    }

    @Test func aRunningUploadReportsItsBytes() async throws {
        let (remote, account, _, manager) = makeRemoteFile()
        let contents = TestFolder.make().appendingPathComponent("New.txt")
        try Data("contents".utf8).write(to: contents)
        let progress = Progress()
        remote.transferProgress = transfer()
        let seen = OSAllocatedUnfairLock(initialState: [Int64]())
        remote.uploadHandler = { seen.withLock { $0 = [progress.completedUnitCount, progress.totalUnitCount, progress.kind == .file ? 1 : 0] } }

        _ = await Item.create(
            basedOn: ItemTemplate("template", "New.txt", in: .rootContainer, contentType: .plainText), contents: contents, account: account,
            remoteInterface: remote, progress: progress, dbManager: manager, log: FileProviderLogMock()
        )

        #expect(seen.withLock { $0 } == [34, 80, 1])
    }

    /// The extension hands the progress of a call to its list of running calls, and the queue takes the bytes from there.
    @Test(arguments: [false, true]) func thePendingActionsHaveTheBytesOfARunningCall(uploads: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        let (release, released) = AsyncStream<Void>.makeStream()
        let (held, isHeld) = AsyncStream<Void>.makeStream()
        fixture.server.run { request in
            guard request.method == (uploads ? "PUT" : "GET"), request.path.hasSuffix(uploads ? "New.txt" : "Report.txt") else { return }
            isHeld.yield()
            _ = try? await nextTestValue(from: release)
        }
        let contents = TestFolder.make().appendingPathComponent("New.txt")
        try fixture.edit.write(to: contents)
        let (ends, ended) = AsyncStream<Void>.makeStream()
        let progress = if uploads {
            fixture.provider.createItem(
                basedOn: ItemTemplate("template", "New.txt", in: .init(Self.folderID), contentType: .plainText), fields: [.contents, .filename],
                contents: contents, request: NSFileProviderRequest()
            ) { _, _, _, _ in ended.yield() }
        } else {
            fixture.provider.fetchContents(for: .init(Self.reportID), version: nil, request: NSFileProviderRequest()) { url, _, _ in
                if let url { try? FileManager.default.removeItem(at: url) }
                ended.yield()
            }
        }
        try #require(try await nextTestValue(from: held) != nil)

        progress.showBytes(of: transfer())
        let bytes: [Int64] = await UnknownItemFixture.waitForAnswer { answer in
            fixture.provider.getPendingActions { answer(($0?.operations ?? []).flatMap { [$0.completedBytes, $0.totalBytes] }) }
        }
        released.yield()

        #expect(bytes == [34, 80])
        _ = try await nextTestValue(from: ends)
    }
}
