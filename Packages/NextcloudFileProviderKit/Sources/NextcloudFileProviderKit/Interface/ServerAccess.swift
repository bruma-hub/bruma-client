//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Alamofire
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit
import os

///
/// The server as one call of macOS uses it, so that the call can be kept from changing anything there.
///
/// Once it is closed, every request that changes something is refused, and reading goes on. What is being sent is stopped unless the server can have all of it. Then its answer decides.
///
final class ServerAccess: RemoteInterface {
    /// What the call knows about the contents it was to send.
    struct Evidence: Equatable {
        /// It got as far as sending them, and the server cannot have all of them. Whatever an earlier attempt left was compared before that.
        var stoppedSending = false
        /// All of a change was sent, and no answer tells what became of it.
        var hasUnansweredWrite = false
        var hasUnansweredRead = false
        /// An attempt before this call may have sent the contents, and can still be putting them on the server.
        var hasEarlierAttempt = false
        /// The server has what an earlier attempt sent, and these contents are other ones.
        var foundEarlierContents = false
    }

    /// What the server confirmed, which is so however the call ends.
    enum Change: Sendable {
        case sent(identifier: String?, remotePath: String)
        /// An item, not leftover chunks.
        case deleted(remotePath: String)
    }

    private struct State {
        var isClosed = false
        var isHeld = false
        var evidence = Evidence()
        var transfer: Transfer?
        var chunkFolders: Set<String> = []
    }

    private let server: any RemoteInterface
    private let state = OSAllocatedUnfairLock(initialState: State())

    private let onChange: @Sendable (Change) -> Void

    init(_ server: any RemoteInterface, onChange: @escaping @Sendable (Change) -> Void = { _ in }) {
        self.server = server
        self.onChange = onChange
    }

    var isClosed: Bool { state.withLock { $0.isClosed } }
    /// Whether a pause closed it. Then the call ends as held, however long after the pause it ends.
    var isHeld: Bool { state.withLock { $0.isHeld } }
    var evidence: Evidence { state.withLock { $0.evidence } }

    /// The folders on the server this call was to send chunks to.
    var chunkFolders: Set<String> { state.withLock { $0.chunkFolders } }

    func noteEarlierAttempt() { state.withLock { $0.evidence.hasEarlierAttempt = true } }

    func noteEarlierContentsFound() { state.withLock { $0.evidence.foundEarlierContents = true } }

    func close() {
        let transfer = state.withLock { state in
            state.isClosed = true
            return state.transfer
        }
        transfer?.stopUnlessSent()
    }

    /// Close for a pause, after which a later attempt goes on with the chunks already sent.
    func hold() {
        state.withLock { $0.isHeld = true }
        close()
    }

    // MARK: - Contents

    /// Contents on their way to the server.
    private final class Transfer: Sendable {
        /// The system can have sent this much more than it reported.
        private static let unreportedBytes: Int64 = 1024 * 1024

        private struct State {
            var isStopped = false
            var isComplete = false
            var task: URLSessionTask?
            var cancel: (@Sendable () -> Void)?
        }

        /// Nil for chunks, which are no file until they are put together.
        private let size: Int64?
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(size: Int64?) { self.size = size }

        var isStopped: Bool { state.withLock { $0.isStopped } }

        func follow(_ task: URLSessionTask, isClosed: Bool) {
            state.withLock { $0.task = task }
            if isClosed { stopUnlessSent() }
        }

        func follow(cancel: @escaping @Sendable () -> Void) { state.withLock { $0.cancel = cancel } }

        /// - Returns: `false` if it was stopped before.
        func complete() -> Bool {
            state.withLock { state in
                state.isComplete = !state.isStopped
                return state.isComplete
            }
        }

        /// Whether the server can have everything by now: the count goes on until the task has ended.
        var mayHaveSentAll: Bool {
            state.withLock { state in
                guard let size, let task = state.task else { return false }
                return size - task.countOfBytesSent <= Self.unreportedBytes
            }
        }

        func stopUnlessSent() {
            let (task, cancel) = state.withLock { state -> (URLSessionTask?, (@Sendable () -> Void)?) in
                guard !state.isComplete else { return (nil, nil) }
                if let size {
                    guard let task = state.task, size - task.countOfBytesSent > Self.unreportedBytes else { return (nil, nil) }
                }
                state.isStopped = true
                return (state.task, state.cancel)
            }
            cancel?()
            task?.cancel()
        }
    }

    private func begin(_ transfer: Transfer) -> Bool {
        state.withLock { state in
            guard !state.isClosed else {
                state.evidence.stoppedSending = true
                return false
            }
            state.transfer = transfer
            return true
        }
    }

    /// - Returns: The error to go on with.
    private func end(_ transfer: Transfer, with error: NKError, mayHaveArrived: Bool) -> NKError {
        state.withLock { state in
            state.transfer = nil
            if transfer.isStopped, error != .success {
                if transfer.mayHaveSentAll {
                    state.evidence.hasUnansweredWrite = true
                    return error.isAmbiguousCreateResponse ? error : NKError(error: URLError(.networkConnectionLost))
                }
                state.evidence.stoppedSending = true
                return .uploadStopped
            }
            if mayHaveArrived { state.evidence.hasUnansweredWrite = true }
            return error
        }
    }

    func upload(
        remotePath: String, localPath: String, creationDate: Date?, modificationDate: Date?, account: Account, options: NKRequestOptions,
        requestHandler: @escaping (UploadRequest) -> Void, taskHandler: @Sendable @escaping (URLSessionTask) -> Void, progressHandler: @escaping (Progress) -> Void
    ) async -> (account: String, ocId: String?, etag: String?, date: NSDate?, size: Int64, response: HTTPURLResponse?, remoteError: NKError) {
        let size = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? 0
        let transfer = Transfer(size: size)
        guard begin(transfer) else { return (account.ncKitAccount, nil, nil, nil, 0, nil, .uploadStopped) }
        var result = await server.upload(
            remotePath: remotePath, localPath: localPath, creationDate: creationDate, modificationDate: modificationDate, account: account, options: options,
            requestHandler: requestHandler,
            taskHandler: { task in
                transfer.follow(task, isClosed: self.isClosed)
                taskHandler(task)
            },
            progressHandler: progressHandler
        )
        let error = result.remoteError
        result.remoteError = end(transfer, with: error, mayHaveArrived: error == .success ? result.ocId?.isEmpty != false : error.isAmbiguousCreateResponse)
        if result.remoteError == .success {
            onChange(.sent(identifier: result.ocId.flatMap { $0.isEmpty ? nil : $0 }, remotePath: remotePath))
        }
        return result
    }

    func chunkedUpload(
        localPath: String, remotePath: String, remoteChunkStoreFolderName: String, localDirectory: URL, chunkSize: Int, remainingChunks: [RemoteFileChunk], creationDate: Date?, modificationDate: Date?,
        overwrite: Bool, destinationEtag: String?, account: Account, options: NKRequestOptions, currentNumChunksUpdateHandler: @escaping (Int) -> Void, chunkCounter: @escaping (Int) -> Void,
        log: any FileProviderLogging, chunkUploadStartHandler: @escaping ([RemoteFileChunk]) -> Void, requestHandler: @escaping (UploadRequest) -> Void,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void, progressHandler: @escaping (Progress) -> Void, assemblyChecksum: @escaping () throws -> String?,
        chunkUploadCompleteHandler: @escaping (RemoteFileChunk) -> Void
    ) async -> (account: String, file: NKFile?, chunksDirectory: URL?, failure: UploadFailure?) {
        state.withLock { _ = $0.chunkFolders.insert(remoteChunkStoreFolderName) }
        let transfer = Transfer(size: nil)
        guard begin(transfer) else { return (account.ncKitAccount, nil, nil, .other(.uploadStopped)) }
        let isAssembling = OSAllocatedUnfairLock(initialState: false)
        nonisolated(unsafe) let handlers = (currentNumChunksUpdateHandler, chunkCounter, chunkUploadStartHandler, requestHandler, progressHandler, assemblyChecksum, chunkUploadCompleteHandler)
        nonisolated(unsafe) let options = options
        let upload = Task { [server] in
            nonisolated(unsafe) let result = await server.chunkedUpload(
                localPath: localPath, remotePath: remotePath, remoteChunkStoreFolderName: remoteChunkStoreFolderName, localDirectory: localDirectory, chunkSize: chunkSize, remainingChunks: remainingChunks,
                creationDate: creationDate, modificationDate: modificationDate, overwrite: overwrite, destinationEtag: destinationEtag, account: account, options: options,
                currentNumChunksUpdateHandler: handlers.0, chunkCounter: handlers.1, log: log, chunkUploadStartHandler: handlers.2, requestHandler: handlers.3,
                taskHandler: { task in
                    transfer.follow(task, isClosed: self.isClosed)
                    taskHandler(task)
                },
                progressHandler: handlers.4,
                assemblyChecksum: {
                    guard transfer.complete() else { throw NKError.uploadStopped }
                    let checksum = try handlers.5()
                    isAssembling.withLock { $0 = true }
                    return checksum
                },
                chunkUploadCompleteHandler: handlers.6
            )
            return result
        }
        transfer.follow { upload.cancel() }
        if isClosed { transfer.stopUnlessSent() }
        var result = await withTaskCancellationHandler { await upload.value } onCancel: { upload.cancel() }
        let error = result.failure?.underlyingError ?? .success
        let ended = end(transfer, with: error, mayHaveArrived: isAssembling.withLock { $0 } && error.isAmbiguousCreateResponse)
        if ended != error {
            result.failure = .other(ended)
            // An earlier attempt can be putting together what is in the folder.
            if !evidence.hasEarlierAttempt, !isHeld { await server.discardUploads([remoteChunkStoreFolderName], of: account) }
        }
        if result.failure == nil {
            onChange(.sent(identifier: result.file.flatMap { $0.ocId.isEmpty ? nil : $0.ocId }, remotePath: remotePath))
        }
        return result
    }

    // MARK: - Other changes

    private func note(unansweredWrite error: NKError) {
        if error.isAmbiguousCreateResponse { state.withLock { $0.evidence.hasUnansweredWrite = true } }
    }

    func delete(
        remotePath: String, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, response: HTTPURLResponse?, error: NKError) {
        guard !isClosed else { return (account.ncKitAccount, nil, .uploadStopped) }
        let result = await server.delete(remotePath: remotePath, account: account, options: options, taskHandler: taskHandler)
        note(unansweredWrite: result.error)
        if result.error == .success, !remotePath.hasPrefix("\(account.serverUrl)/remote.php/dav/uploads/") {
            onChange(.deleted(remotePath: remotePath))
        }
        return result
    }

    func createFolder(
        remotePath: String, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, ocId: String?, date: NSDate?, error: NKError) {
        guard !isClosed else { return (account.ncKitAccount, nil, nil, .uploadStopped) }
        return await server.createFolder(remotePath: remotePath, account: account, options: options, taskHandler: taskHandler)
    }

    func move(
        remotePathSource: String, remotePathDestination: String, overwrite: Bool, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        guard !isClosed else { return (account.ncKitAccount, nil, .uploadStopped) }
        return await server.move(remotePathSource: remotePathSource, remotePathDestination: remotePathDestination, overwrite: overwrite, account: account, options: options, taskHandler: taskHandler)
    }

    func restoreFromTrash(
        filename: String, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        guard !isClosed else { return (account.ncKitAccount, nil, .uploadStopped) }
        return await server.restoreFromTrash(filename: filename, account: account, options: options, taskHandler: taskHandler)
    }

    func lockUnlockFile(
        serverUrlFileName: String, type: NKLockType?, shouldLock: Bool, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async throws -> NKLock? {
        guard !isClosed else { throw NKError.uploadStopped }
        return try await server.lockUnlockFile(serverUrlFileName: serverUrlFileName, type: type, shouldLock: shouldLock, account: account, options: options, taskHandler: taskHandler)
    }

    func sendOCS(_ request: OCSRequest, account: Account) async -> OCSResponse {
        guard !isClosed || request.method == "GET" else { return OCSResponse(status: nil) }
        return await server.sendOCS(request, account: account)
    }

    // MARK: - Reading

    private func note(read error: NKError) {
        if error != .success, !error.isNotFoundError { state.withLock { $0.evidence.hasUnansweredRead = true } }
    }

    func enumerate(
        remotePath: String, depth: EnumerateDepth, showHiddenFiles: Bool, includeHiddenFiles: [String], requestBody: Data?, account: Account, options: NKRequestOptions,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, files: [NKFile], data: AFDataResponse<Data>?, error: NKError) {
        let result = await server.enumerate(
            remotePath: remotePath, depth: depth, showHiddenFiles: showHiddenFiles, includeHiddenFiles: includeHiddenFiles, requestBody: requestBody, account: account, options: options, taskHandler: taskHandler
        )
        note(read: result.error)
        return result
    }

    func getFileFromFileIdAsync(
        fileId: String?, link: String?, account: String, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, file: NKFile?, responseData: AFDataResponse<Data>?, error: NKError) {
        let result = await server.getFileFromFileIdAsync(fileId: fileId, link: link, account: account, options: options, taskHandler: taskHandler)
        note(read: result.error)
        return result
    }

    func downloadAsync(
        serverUrlFileName: Any, fileNameLocalPath: String, account: String, options: NKRequestOptions, requestHandler: @escaping (DownloadRequest) -> Void,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void, progressHandler: @escaping (Progress) -> Void
    ) async -> (account: String, response: AFDownloadResponse<URL?>?, nkError: NKError) {
        let result = await server.downloadAsync(
            serverUrlFileName: serverUrlFileName, fileNameLocalPath: fileNameLocalPath, account: account, options: options, requestHandler: requestHandler, taskHandler: taskHandler, progressHandler: progressHandler
        )
        note(read: result.nkError)
        return result
    }

    func listingTrashAsync(
        filename: String?, showHiddenFiles: Bool, account: String, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, items: [NKTrash]?, responseData: AFDataResponse<Data>?, error: NKError) {
        let result = await server.listingTrashAsync(filename: filename, showHiddenFiles: showHiddenFiles, account: account, options: options, taskHandler: taskHandler)
        note(read: result.error)
        return result
    }

    func fetchCapabilities(
        account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, capabilities: Capabilities?, data: Data?, error: NKError) {
        await server.fetchCapabilities(account: account, options: options, taskHandler: taskHandler)
    }

    func downloadThumbnail(
        url: URL, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        await server.downloadThumbnail(url: url, account: account, options: options, taskHandler: taskHandler)
    }

    func getUserProfileAsync(
        account: String, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, userProfile: NKUserProfile?, responseData: AFDataResponse<Data>?, error: NKError) {
        await server.getUserProfileAsync(account: account, options: options, taskHandler: taskHandler)
    }

    func tryAuthenticationAttempt(
        account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> AuthenticationAttemptResultState {
        await server.tryAuthenticationAttempt(account: account, options: options, taskHandler: taskHandler)
    }

    func setDelegate(_ delegate: NextcloudKitDelegate) { server.setDelegate(delegate) }

    func isUploadFolderGone(_ remoteChunkStoreFolderName: String, of account: Account) async -> Bool {
        guard !isClosed else { return false }
        return await server.isUploadFolderGone(remoteChunkStoreFolderName, of: account)
    }

    func removeLocalChunk(remoteChunkStoreFolderName: String, fileName: String, in localDirectory: URL) {
        server.removeLocalChunk(remoteChunkStoreFolderName: remoteChunkStoreFolderName, fileName: fileName, in: localDirectory)
    }

    func removeLocalChunks(remoteChunkStoreFolderName: String, in localDirectory: URL) throws {
        try server.removeLocalChunks(remoteChunkStoreFolderName: remoteChunkStoreFolderName, in: localDirectory)
    }
}

extension RemoteInterface {
    /// Delete the chunks of uploads that were not put together. Those the server keeps, it deletes itself after a day.
    func discardUploads(_ identifiers: Set<String>, of account: Account) async {
        for identifier in identifiers {
            _ = await delete(remotePath: "\(account.serverUrl)/remote.php/dav/uploads/\(account.id)/\(identifier)", account: account, options: .init(timeout: 10), taskHandler: { _ in })
        }
    }
}
