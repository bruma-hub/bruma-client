//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Alamofire
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit
import os

///
/// The server as the extension uses it: after a status 429 nothing is sent to it until its wait is over.
///
/// A request in that time fails like the one the server refused, so that what it was for is tried again later.
///
struct RateLimitedRemote: RemoteInterface {
    let server: any RemoteInterface
    let limit: RateLimit
    let requests: RunningRequests
    let gate: ServerGate

    init(_ server: any RemoteInterface, limit: RateLimit = .shared, requests: RunningRequests = RunningRequests(), gate: ServerGate = ServerGate()) {
        self.server = server
        self.limit = limit
        self.requests = requests
        self.gate = gate
    }

    func isWaiting(_ account: Account) -> Bool { limit.isWaiting(for: account.serverUrl) }

    /// NextcloudKit names an account by the user name and the server, with a space between them.
    private func serverUrl(of account: String) -> String { account.components(separatedBy: " ").last ?? account }

    private func isWaiting(_ account: String) -> Bool { limit.isWaiting(for: serverUrl(of: account)) }

    /// A request which is not sent fails like one of the wait, also while the account is being forgotten.
    private func begin(_ account: Account) -> Bool { !gate.isHeld() && !isWaiting(account) && requests.begin() }

    private func begin(_ account: String) -> Bool { !gate.isHeld() && !isWaiting(account) && requests.begin() }

    /// Why a request was not sent. Without a sign-in it is a refused login, whatever else holds it back.
    private var notSent: NKError {
        if requests.isSignedOut { return .notSignedIn }
        return gate.isHeld() ? .serverHold : .rateLimited
    }

    /// What an answer means: first whether a 403 is one of the terms, then whether a sign-out came meanwhile, which also while asking about the terms goes before them.
    private func taken(_ error: NKError, sent signOuts: Int) async -> NKError {
        var heard = error
        if error.errorCode == 403, await gate.isRefusedForTerms() {
            heard = .serverHold
        }
        return requests.outcome(of: heard, sent: signOuts)
    }

    private func following<R: Request>(_ requestHandler: @escaping (R) -> Void) -> (R) -> Void {
        { [requests] request in
            requests.follow(request)
            requestHandler(request)
        }
    }

    // NextcloudKit returns headers for few requests; the task has them, except for the assembly of chunks, which gets the default wait.
    private final class Answer: Sendable {
        private let task = OSAllocatedUnfairLock<URLSessionTask?>(initialState: nil)

        /// The task is handed over on `queue` before the answer is: by NextcloudKit on the main queue, for a chunk on the queue of the options.
        func response(after queue: DispatchQueue) async -> HTTPURLResponse? {
            await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
            return task.withLock { $0?.response as? HTTPURLResponse }
        }

        func following(_ taskHandler: @Sendable @escaping (URLSessionTask) -> Void) -> @Sendable (URLSessionTask) -> Void {
            { [self] next in
                task.withLock { $0 = next }
                taskHandler(next)
            }
        }
    }

    private func note(_ error: NKError, _ serverUrl: String, _ response: HTTPURLResponse? = nil) {
        guard error.errorCode == 429 || response?.statusCode == 429 else { return }
        limit.note(serverUrl, retryAfter: response?.value(forHTTPHeaderField: "Retry-After"))
    }

    /// For the requests whose headers NextcloudKit does not return.
    private func note(_ error: NKError, _ serverUrl: String, _ answer: Answer, _ queue: DispatchQueue) async {
        guard error.errorCode == 429 else { return }
        note(error, serverUrl, await answer.response(after: queue))
    }

    func setDelegate(_ delegate: NextcloudKitDelegate) { server.setDelegate(delegate) }

    func createFolder(
        remotePath: String, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, ocId: String?, date: NSDate?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, nil, nil, notSent) }
        defer { requests.end() }
        let answer = Answer()
        var result = await server.createFolder(remotePath: remotePath, account: account, options: options, taskHandler: answer.following(taskHandler))
        await note(result.error, account.serverUrl, answer, options.queue)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func upload(
        remotePath: String, localPath: String, creationDate: Date?, modificationDate: Date?, account: Account, options: NKRequestOptions,
        requestHandler: @escaping (UploadRequest) -> Void, taskHandler: @Sendable @escaping (URLSessionTask) -> Void, progressHandler: @escaping (Progress) -> Void
    ) async -> (account: String, ocId: String?, etag: String?, date: NSDate?, size: Int64, response: HTTPURLResponse?, remoteError: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, nil, nil, nil, 0, nil, notSent) }
        defer { requests.end() }
        var result = await server.upload(
            remotePath: remotePath, localPath: localPath, creationDate: creationDate, modificationDate: modificationDate, account: account, options: options,
            requestHandler: following(requestHandler), taskHandler: taskHandler, progressHandler: progressHandler
        )
        note(result.remoteError, account.serverUrl, result.response)
        result.remoteError = await taken(result.remoteError, sent: signOuts)
        return result
    }

    func chunkedUpload(
        localPath: String, remotePath: String, remoteChunkStoreFolderName: String, localDirectory: URL, chunkSize: Int, remainingChunks: [RemoteFileChunk], creationDate: Date?, modificationDate: Date?,
        overwrite: Bool, destinationEtag: String?, account: Account, options: NKRequestOptions, currentNumChunksUpdateHandler: @escaping (Int) -> Void, chunkCounter: @escaping (Int) -> Void,
        log: any FileProviderLogging, chunkUploadStartHandler: @escaping ([RemoteFileChunk]) -> Void, requestHandler: @escaping (UploadRequest) -> Void,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void, progressHandler: @escaping (Progress) -> Void, assemblyChecksum: @escaping () throws -> String?,
        chunkUploadCompleteHandler: @escaping (RemoteFileChunk) -> Void
    ) async -> (account: String, file: NKFile?, chunksDirectory: URL?, failure: UploadFailure?) {
        let options = options.forRequest.inOrder
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, nil, nil, .other(notSent)) }
        defer { requests.end() }
        let answer = Answer()
        var result = await server.chunkedUpload(
            localPath: localPath, remotePath: remotePath, remoteChunkStoreFolderName: remoteChunkStoreFolderName, localDirectory: localDirectory, chunkSize: chunkSize, remainingChunks: remainingChunks,
            creationDate: creationDate, modificationDate: modificationDate, overwrite: overwrite, destinationEtag: destinationEtag, account: account, options: options,
            currentNumChunksUpdateHandler: currentNumChunksUpdateHandler, chunkCounter: chunkCounter, log: log, chunkUploadStartHandler: chunkUploadStartHandler,
            requestHandler: following(requestHandler), taskHandler: answer.following(taskHandler), progressHandler: progressHandler, assemblyChecksum: assemblyChecksum,
            chunkUploadCompleteHandler: chunkUploadCompleteHandler
        )
        if let error = result.failure?.underlyingError {
            await note(error, account.serverUrl, answer, options.queue)
            let meant = await taken(error, sent: signOuts)
            if meant != error { result.failure = .other(meant) }
        }
        return result
    }

    func isUploadFolderGone(_ remoteChunkStoreFolderName: String, of account: Account) async -> Bool {
        guard begin(account) else { return false }
        defer { requests.end() }
        return await server.isUploadFolderGone(remoteChunkStoreFolderName, of: account)
    }

    func removeLocalChunks(remoteChunkStoreFolderName: String, in localDirectory: URL) throws {
        try server.removeLocalChunks(remoteChunkStoreFolderName: remoteChunkStoreFolderName, in: localDirectory)
    }

    func move(
        remotePathSource: String, remotePathDestination: String, overwrite: Bool, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, nil, notSent) }
        defer { requests.end() }
        let answer = Answer()
        var result = await server.move(remotePathSource: remotePathSource, remotePathDestination: remotePathDestination, overwrite: overwrite, account: account, options: options, taskHandler: answer.following(taskHandler))
        await note(result.error, account.serverUrl, answer, options.queue)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func downloadAsync(
        serverUrlFileName: Any, fileNameLocalPath: String, account: String, options: NKRequestOptions, requestHandler: @escaping (DownloadRequest) -> Void,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void, progressHandler: @escaping (Progress) -> Void
    ) async -> (account: String, response: AFDownloadResponse<URL?>?, nkError: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account, nil, notSent) }
        defer { requests.end() }
        var result = await server.downloadAsync(
            serverUrlFileName: serverUrlFileName, fileNameLocalPath: fileNameLocalPath, account: account, options: options, requestHandler: following(requestHandler), taskHandler: taskHandler, progressHandler: progressHandler
        )
        note(result.nkError, serverUrl(of: account), result.response?.response)
        result.nkError = await taken(result.nkError, sent: signOuts)
        return result
    }

    func enumerate(
        remotePath: String, depth: EnumerateDepth, showHiddenFiles: Bool, includeHiddenFiles: [String], requestBody: Data?, account: Account, options: NKRequestOptions,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, files: [NKFile], data: AFDataResponse<Data>?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, [], nil, notSent) }
        defer { requests.end() }
        var result = await server.enumerate(
            remotePath: remotePath, depth: depth, showHiddenFiles: showHiddenFiles, includeHiddenFiles: includeHiddenFiles, requestBody: requestBody, account: account, options: options, taskHandler: taskHandler
        )
        note(result.error, account.serverUrl, result.data?.response)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func getFileFromFileIdAsync(
        fileId: String?, link: String?, account: String, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, file: NKFile?, responseData: AFDataResponse<Data>?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account, nil, nil, notSent) }
        defer { requests.end() }
        var result = await server.getFileFromFileIdAsync(fileId: fileId, link: link, account: account, options: options, taskHandler: taskHandler)
        note(result.error, serverUrl(of: account), result.responseData?.response)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func delete(
        remotePath: String, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, response: HTTPURLResponse?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, nil, notSent) }
        defer { requests.end() }
        var result = await server.delete(remotePath: remotePath, account: account, options: options, taskHandler: taskHandler)
        note(result.error, account.serverUrl, result.response)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func lockUnlockFile(
        serverUrlFileName: String, type: NKLockType?, shouldLock: Bool, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async throws -> NKLock? {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { throw notSent }
        defer { requests.end() }
        let answer = Answer()
        do {
            return try await server.lockUnlockFile(serverUrlFileName: serverUrlFileName, type: type, shouldLock: shouldLock, account: account, options: options, taskHandler: answer.following(taskHandler))
        } catch let error as NKError {
            await note(error, account.serverUrl, answer, options.queue)
            throw await taken(error, sent: signOuts)
        }
    }

    func sendOCS(_ request: OCSRequest, account: Account) async -> OCSResponse {
        guard begin(account) else { return OCSResponse(status: notSent == .serverHold ? nil : notSent.errorCode) }
        defer { requests.end() }

        let response = await server.sendOCS(request, account: account)

        if response.status == 429 {
            limit.note(account.serverUrl, retryAfter: response.retryAfter)
        }

        return response
    }

    func listingTrashAsync(
        filename: String?, showHiddenFiles: Bool, account: String, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, items: [NKTrash]?, responseData: AFDataResponse<Data>?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account, nil, nil, notSent) }
        defer { requests.end() }
        var result = await server.listingTrashAsync(filename: filename, showHiddenFiles: showHiddenFiles, account: account, options: options, taskHandler: taskHandler)
        note(result.error, serverUrl(of: account), result.responseData?.response)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func restoreFromTrash(
        filename: String, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, nil, notSent) }
        defer { requests.end() }
        let answer = Answer()
        var result = await server.restoreFromTrash(filename: filename, account: account, options: options, taskHandler: answer.following(taskHandler))
        await note(result.error, account.serverUrl, answer, options.queue)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func downloadThumbnail(
        url: URL, account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, nil, notSent) }
        defer { requests.end() }
        let answer = Answer()
        var result = await server.downloadThumbnail(url: url, account: account, options: options, taskHandler: answer.following(taskHandler))
        await note(result.error, account.serverUrl, answer, options.queue)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func fetchCapabilities(
        account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, capabilities: Capabilities?, data: Data?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account.ncKitAccount, nil, nil, notSent) }
        defer { requests.end() }
        let answer = Answer()
        var result = await server.fetchCapabilities(account: account, options: options, taskHandler: answer.following(taskHandler))
        await note(result.error, account.serverUrl, answer, options.queue)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func getUserProfileAsync(
        account: String, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, userProfile: NKUserProfile?, responseData: AFDataResponse<Data>?, error: NKError) {
        let options = options.forRequest
        let signOuts = requests.signOuts
        guard begin(account) else { return (account, nil, nil, notSent) }
        defer { requests.end() }
        var result = await server.getUserProfileAsync(account: account, options: options, taskHandler: taskHandler)
        note(result.error, serverUrl(of: account), result.responseData?.response)
        result.error = await taken(result.error, sent: signOuts)
        return result
    }

    func tryAuthenticationAttempt(
        account: Account, options: NKRequestOptions, taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> AuthenticationAttemptResultState {
        let options = options.forRequest
        // Not a refused password, so the setup of the account is tried again.
        guard begin(account) else { return .connectionError }
        defer { requests.end() }
        return await server.tryAuthenticationAttempt(account: account, options: options, taskHandler: taskHandler)
    }
}
