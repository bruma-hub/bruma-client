//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import CryptoKit
@preconcurrency import FileProvider
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit

let defaultFileChunkSize = 104_857_600 // 100 MiB

/// Return an unquoted strong ETag for a write precondition, or `nil` if it cannot be used.
func etagForConditionalWrite(_ header: String?) -> String? {
    guard let header else { return nil }
    let headerScalars = header.unicodeScalars
    let value = headerScalars.first == "\"" && headerScalars.last == "\""
        ? String(headerScalars.dropFirst().dropLast())
        : header
    guard !SendableItemMetadata.isUnfetchedContentVersion(Data(value.utf8)) else { return nil }
    // SabreDAV can unescape a backslash before the closing quote and match a different ETag.
    guard !value.isEmpty,
          !value.utf8.starts(with: "W/".utf8),
          value.unicodeScalars.last != "\\",
          value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.whitespacesAndNewlines)) == nil,
          !value.unicodeScalars.contains(where: { $0 == "\"" || $0 == "," })
    else { return nil }
    return value
}

/// The condition which sends a stored DAV lock token with an edit, or `nil` when the token cannot be used.
func lockTokenCondition(_ token: String?, for remotePath: String) -> String? {
    guard let token,
          !token.isEmpty,
          !token.contains(where: { "<>()".contains($0) }),
          token.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.whitespacesAndNewlines)) == nil,
          let destination = remotePath.urlEncoded
    else { return nil }
    let lockToken = token.hasPrefix("opaquelocktoken:") ? token : "opaquelocktoken:\(token)"
    return "<\(destination)> (<\(lockToken)>)"
}

/// The per-item prefix shared by every chunked-upload identifier for a given item, so stale chunk
/// bookkeeping from earlier versions of the same item can be swept without matching another item.
func chunkUploadIdentifierPrefix(forItemWithIdentifier itemIdentifier: String) -> String {
    let encodedIdentifier = Data(itemIdentifier.utf8)
        .map { String(format: "%02x", $0) }
        .joined()
    return encodedIdentifier + "_"
}

/// The item of an upload identifier, or `nil` if it does not begin with the prefix of one.
func itemIdentifier(ofChunkUpload uploadIdentifier: String) -> String? {
    guard let separator = uploadIdentifier.firstIndex(of: "_") else { return nil }
    let hex = Array(uploadIdentifier[..<separator].utf8)
    guard !hex.isEmpty, hex.count.isMultiple(of: 2) else { return nil }
    let bytes = stride(from: 0, to: hex.count, by: 2).compactMap { UInt8(String(decoding: hex[$0 ..< $0 + 2], as: UTF8.self), radix: 16) }
    return bytes.count * 2 == hex.count ? String(bytes: bytes, encoding: .utf8) : nil
}

/// Derives the identifier for a chunked upload's server folder and local `RemoteFileChunk` records.
///
/// A chunk's number stands for its bytes only for one chunk size, so an upload begun with another one starts over.
/// The checksum distinguishes equal-size edits within the same second. The server also remembers
/// the destination of an upload folder. Without a modification date each attempt gets a fresh ID.
func chunkUploadIdentifier(
    forItemWithIdentifier itemIdentifier: String,
    fileSize: Int64,
    modificationDate: Date?,
    chunkSize: Int,
    version: (destination: String, checksum: String)? = nil
) -> String {
    let prefix = chunkUploadIdentifierPrefix(forItemWithIdentifier: itemIdentifier)

    guard let modificationDate else {
        return prefix + UUID().uuidString
    }

    let mtimeSeconds = Int64(modificationDate.timeIntervalSince1970.rounded())
    let contentIdentifier = "\(prefix)\(fileSize)_\(mtimeSeconds)_\(chunkSize)"
    guard let version else { return contentIdentifier }

    let identity = Data("\(version.destination)\0\(version.checksum)".utf8)
    let versionHash = SHA256.hash(data: identity)
        .map { String(format: "%02x", $0) }
        .joined()
    return "\(contentIdentifier)_\(versionHash)"
}

typealias UploadResult = (
    ocId: String?,
    etag: String?,
    date: Date?,
    size: Int64?,
    failure: UploadFailure?,
    createAttempt: PendingCreateUploadRecord?
)

private enum CreateDestinationCheck {
    case available
    case replace(SendableItemMetadata)
    case finished(UploadResult)
}

/// Upload a file directly or in chunks. For a chunked upload, the destination write is the final assembly request.
///
/// - Parameters:
///   - localFilePath: Path to the local bytes.
///   - remotePath: Destination path on the server.
///   - sourceMetadata: Existing item's metadata, used for path matching and conflict-copy chunk naming when available.
///   - remoteInterface: Transport used for the upload and its server lookups.
///   - account: Account that owns the destination.
///   - chunkSize: Size above which to upload in chunks, also used as the chunk size. Defaults to the server setting or the client default.
///   - itemIdentifier: Identifier used for upload tracking and chunk cleanup.
///   - dbManager: Metadata database that records create attempts and chunks.
///   - progress: Progress whose cancellation stops the operation.
///   - creationDate: Creation date to send, if available.
///   - modificationDate: Modification date to send and use in chunk naming, if available.
///   - options: Request options, including any DAV lock or create-only condition.
///   - creatingNewFile: Whether to use create-attempt tracking to recover an interrupted create.
///   - destinationEtag: Strong destination ETag required by a conditional edit, if supplied.
///   - editChecksum: Whole-file checksum for the edit's direct PUT or final assembly MOVE.
///   - log: File Provider log for the transfer.
///   - requestHandler: Callback when the transport exposes an upload request.
///   - taskHandler: Callback for network tasks exposed by the transport.
///   - progressHandler: Callback for transfer progress.
///   - destinationWriteStartHandler: Called before the PUT or assembly MOVE. Throw from this callback to prevent the write.
///   - chunkUploadCompleteHandler: Callback after a chunk is uploaded.
/// - Returns: Available upload metadata, any failure, and the persisted create attempt when applicable.
func upload(
    fileLocatedAt localFilePath: String,
    toRemotePath remotePath: String,
    sourceMetadata: SendableItemMetadata? = nil,
    usingRemoteInterface remoteInterface: RemoteInterface,
    withAccount account: Account,
    inChunksSized chunkSize: Int? = nil,
    forItemWithIdentifier itemIdentifier: String,
    dbManager: FilesDatabaseManager,
    progress: Progress = Progress(),
    creationDate: Date? = nil,
    modificationDate: Date? = nil,
    options: NKRequestOptions = .init(queue: .global(qos: .utility)),
    creatingNewFile: Bool = false,
    destinationEtag: String? = nil,
    editChecksum: String? = nil,
    log: any FileProviderLogging,
    requestHandler: @Sendable @escaping (UploadRequest) -> Void = { _ in },
    taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
    progressHandler: @Sendable @escaping (Progress) -> Void = { _ in },
    destinationWriteStartHandler: @Sendable @escaping () throws -> Void = {},
    chunkUploadCompleteHandler: @Sendable @escaping (_ fileChunk: RemoteFileChunk) -> Void = { _ in }
) async -> UploadResult {
    await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation in
        await performUpload(
            fileLocatedAt: localFilePath,
            toRemotePath: remotePath,
            sourceMetadata: sourceMetadata,
            usingRemoteInterface: remoteInterface,
            withAccount: account,
            inChunksSized: chunkSize,
            forItemWithIdentifier: itemIdentifier,
            dbManager: dbManager,
            cancellation: cancellation,
            creationDate: creationDate,
            modificationDate: modificationDate,
            options: options,
            creatingNewFile: creatingNewFile,
            destinationEtag: destinationEtag,
            editChecksum: editChecksum,
            log: log,
            requestHandler: { request in
                cancellation.register(request: request)
                requestHandler(request)
            },
            taskHandler: { task in
                cancellation.register(task: task)
                taskHandler(task)
            },
            progressHandler: progressHandler,
            destinationWriteStartHandler: destinationWriteStartHandler,
            chunkUploadCompleteHandler: chunkUploadCompleteHandler
        )
    }
}

/// - Parameters:
///   - destinationEtag: The destination version required for an edit's PUT or final chunk assembly.
///   - editChecksum: The checksum of the complete edit, never of an individual chunk.
///   - destinationWriteStartHandler: A check that can stop the destination write by throwing before it is sent.
private func performUpload(
    fileLocatedAt localFilePath: String,
    toRemotePath remotePath: String,
    sourceMetadata: SendableItemMetadata?,
    usingRemoteInterface remoteInterface: RemoteInterface,
    withAccount account: Account,
    inChunksSized chunkSize: Int?,
    forItemWithIdentifier itemIdentifier: String,
    dbManager: FilesDatabaseManager,
    cancellation: NetworkOperationCancellation,
    creationDate: Date?,
    modificationDate: Date?,
    options: NKRequestOptions,
    creatingNewFile: Bool,
    destinationEtag: String?,
    editChecksum: String?,
    log: any FileProviderLogging,
    requestHandler: @Sendable @escaping (UploadRequest) -> Void,
    taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
    progressHandler: @Sendable @escaping (Progress) -> Void,
    destinationWriteStartHandler: @Sendable @escaping () throws -> Void,
    chunkUploadCompleteHandler: @Sendable @escaping (RemoteFileChunk) -> Void
) async -> UploadResult {
    let uploadLogger = FileProviderLogger(category: "upload", log: log)

    guard !cancellation.isCancelled, !Task.isCancelled else {
        return (nil, nil, nil, nil, .other(NKError(error: URLError(.cancelled))), nil)
    }

    func byteCount(ofFileAt path: String) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
    }

    let chunkSize = await {
        if let chunkSize {
            uploadLogger.info("Using provided chunkSize: \(chunkSize)")
            return chunkSize
        }

        let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account)

        guard error == .success,
              let capabilities,
              let serverChunkSize = capabilities.files?.chunkedUpload?.maxChunkSize,
              serverChunkSize > 0
        else {
            uploadLogger.info(
                """
                Received nil capabilities data.
                    Received error: \(error.errorDescription)
                    Capabilities nil: \(capabilities == nil ? "YES" : "NO")
                    (if capabilities are not nil the server may just not provide chunk size data).
                    Using default file chunk size: \(defaultFileChunkSize)
                """
            )
            return defaultFileChunkSize
        }
        uploadLogger.info(
            """
            Received file chunk size from server: \(serverChunkSize)
            """
        )
        return Int(serverChunkSize)
    }()

    guard !cancellation.isCancelled, !Task.isCancelled else {
        return (nil, nil, nil, nil, .other(NKError(error: URLError(.cancelled))), nil)
    }

    // Before anything reads the file, so that its size, its checksum and its chunks are all of the clone.
    var clone: UploadClone?
    defer { clone?.remove() }
    if byteCount(ofFileAt: localFilePath) > chunkSize {
        do {
            clone = try UploadClone(of: URL(fileURLWithPath: localFilePath), in: dbManager.temporaryDirectory)
        } catch {
            uploadLogger.error("Could not set the file aside for its upload.", [.error: error, .url: remotePath])
            return (nil, nil, nil, nil, .other((error as? NKError) ?? NKError(error: error)), nil)
        }
    }
    let contentsPath = clone?.url.path ?? localFilePath
    let fileSize = byteCount(ofFileAt: contentsPath)

    let createChecksum: String?
    do {
        createChecksum = creatingNewFile ? try CreateUploadChecksum.header(forFileAt: contentsPath, cancellation: cancellation) : nil
        // The caller measured the file before it was set aside, and what it records must be what is sent.
        if let editChecksum, try CreateUploadChecksum.header(forFileAt: contentsPath, cancellation: cancellation) != editChecksum {
            return (nil, nil, nil, nil, .other(.changedWhileRead), nil)
        }
    } catch where cancellation.isCancelled || Task.isCancelled {
        return (nil, nil, nil, nil, .other(.cancelled), nil)
    } catch {
        return (nil, nil, nil, nil, .other(NKError(error: error)), nil)
    }

    let pendingAttempt = creatingNewFile ? dbManager.pendingCreateUpload(itemIdentifier: itemIdentifier) : nil
    let destinationPath = creatingNewFile ? account.filesRootRelativePath(for: remotePath, sourceMetadata: sourceMetadata) : nil
    let priorAttempt: PendingCreateUploadRecord? = if let pending = pendingAttempt,
                                                      let pendingPath = account.filesRootRelativePath(for: pending.remotePath, sourceMetadata: sourceMetadata),
                                                      let destinationPath,
                                                      pendingPath.utf8.elementsEqual(destinationPath.utf8)
    {
        pending
    } else {
        nil
    }

    func reconcileCreate(
        at destination: (metadata: SendableItemMetadata, responseBody: Data?),
        priorAttempt: PendingCreateUploadRecord
    ) -> CreateDestinationCheck? {
        let (metadata, responseBody) = destination
        guard !metadata.directory,
              priorAttempt.baseOcId == nil || priorAttempt.baseOcId == metadata.ocId,
              !metadata.etag.isEmpty,
              // Answering with another item's identifier, or writing to it, would replace what macOS has under it.
              metadata.ocId == itemIdentifier || !dbManager.holdsLocalWork(onItem: metadata.ocId)
        else {
            return nil
        }
        // macOS did not hear of this success. Only the very version made then, offered with the same contents, is done.
        if priorAttempt.isFinished {
            guard priorAttempt.baseEtag == metadata.etag, priorAttempt.checksum == createChecksum, metadata.size == fileSize else { return nil }
            uploadLogger.info("Recognized a file create which had succeeded.", [.item: metadata.ocId, .url: remotePath])
            return .finished((metadata.ocId, metadata.etag, metadata.date, metadata.size, nil, priorAttempt))
        }
        if priorAttempt.baseOcId != nil, priorAttempt.baseEtag == metadata.etag {
            return .replace(metadata)
        }

        guard let listed = CreateUploadChecksum.listed(metadata: metadata, responseBody: responseBody) else {
            return .finished((nil, nil, nil, nil, .recoveryUnconfirmed(.invalidResponseError), priorAttempt))
        }

        let contentsUnchanged = priorAttempt.checksum == createChecksum
        // Equal size and date do not prove that the server has this file. As a name collision both files are kept.
        guard listed.checksums.contains(priorAttempt.checksum.lowercased()) else { return nil }

        if !contentsUnchanged {
            (remoteInterface as? ServerAccess)?.noteEarlierContentsFound()
            return .replace(metadata)
        }
        guard metadata.size == fileSize else { return nil }
        uploadLogger.info("Recovered a file create from the destination metadata.", [.item: metadata.ocId, .url: remotePath])
        return .finished((metadata.ocId, metadata.etag, metadata.date, metadata.size, nil, priorAttempt))
    }

    func checkDestination(
        afterCollision collisionError: NKError? = nil,
        replacement: SendableItemMetadata? = nil
    ) async -> CreateDestinationCheck {
        let lookup = await remoteInterface.uploadDestination(
            at: remotePath,
            account: account,
            sourceMetadata: sourceMetadata,
            taskHandler: taskHandler
        )
        guard !cancellation.isCancelled, !Task.isCancelled else {
            return .finished((nil, nil, nil, nil, .other(.cancelled), nil))
        }
        if case let .failure(lookupError) = lookup, let priorAttempt {
            return .finished((nil, nil, nil, nil, .recoveryUnconfirmed(lookupError), priorAttempt))
        }
        let destination = try? lookup.get()
        if let replacement, let collisionError {
            let metadata = destination?.metadata
            let versionUnchanged = metadata?.ocId == replacement.ocId && metadata?.etag == replacement.etag
            if metadata == nil || versionUnchanged {
                return .finished((nil, nil, nil, nil, .recoveryUnconfirmed(collisionError), priorAttempt))
            }
        }
        if let destination,
           let priorAttempt,
           replacement == nil,
           let reconciliation = reconcileCreate(at: destination, priorAttempt: priorAttempt)
        {
            if case .replace = reconciliation, let collisionError {
                return .finished((nil, nil, nil, nil, .recoveryUnconfirmed(collisionError), priorAttempt))
            }
            return reconciliation
        }
        guard destination != nil || collisionError != nil else { return .available }
        let error = collisionError ?? NKError(statusCode: 412, fallbackDescription: "Precondition Failed")
        return .finished((nil, nil, nil, nil, .destinationCollision(error, metadata: destination?.metadata), nil))
    }

    // The prior upload may already occupy the destination and consume the remaining quota.
    let replacement: SendableItemMetadata?
    if priorAttempt != nil {
        switch await checkDestination() {
            case .available: replacement = nil
            case let .replace(metadata): replacement = metadata
            case let .finished(result): return result
        }
    } else {
        replacement = nil
    }

    // Pre-flight quota check: a depth-0 PROPFIND on the destination's parent picks up
    // the user-level quota plus any tighter per-folder quota (group folders, external
    // shares). Failing fast here keeps multi-GB chunked uploads from running for minutes
    // before being rejected by a final 507.

    let requiredBytes = max(0, fileSize - max(0, replacement?.size ?? 0))
    // No quota refuses an upload which needs no room. A pending conflict copy also needs its folder confirmed.
    if requiredBytes > 0 || sourceMetadata?.isPendingConflictCopy == true, let lastSlash = remotePath.lastIndex(of: "/") {
        let parentRemotePath = String(remotePath[..<lastSlash])

        if !parentRemotePath.isEmpty {
            let writeConditions = ["If-Match", "If-None-Match", "If"]
            let headers = (options.customHeader ?? [:]).filter { !writeConditions.contains($0.key) }
            let (_, files, _, propfindError) = await remoteInterface.enumerate(
                remotePath: parentRemotePath,
                depth: .target,
                showHiddenFiles: true,
                includeHiddenFiles: [],
                requestBody: nil,
                account: account,
                options: options.withUploadHeaders(headers),
                taskHandler: taskHandler
            )

            guard !cancellation.isCancelled, !Task.isCancelled else {
                return (nil, nil, nil, nil, .other(NKError(error: URLError(.cancelled))), nil)
            }

            // The create-only condition protects the name, but the folder at this path may have been replaced.
            if let sourceMetadata, sourceMetadata.isPendingConflictCopy {
                guard let parent = dbManager.parentItemIdentifierFromMetadata(sourceMetadata) else {
                    return (nil, nil, nil, nil, .other(.metadataDatabaseUnreadable), nil)
                }
                if parent != .rootContainer {
                    guard propfindError == .success else { return (nil, nil, nil, nil, .other(propfindError), nil) }
                    guard files.count == 1, let folder = files.first, folder.directory, folder.ocId == parent.rawValue else {
                        return (nil, nil, nil, nil, .other(.staleRemoteRead), nil)
                    }
                }
            }

            if propfindError == .success, let availableBytes = files.first?.quotaAvailableBytes, availableBytes >= 0, requiredBytes > availableBytes {
                uploadLogger.info("Refusing upload: file size \(fileSize) bytes exceeds available server quota of \(availableBytes) bytes.", [.url: remotePath])

                let error = NKError(statusCode: 507, fallbackDescription: "Insufficient quota on the server.")
                return (nil, nil, nil, nil, .other(error), nil)
            } else if propfindError != .success {
                uploadLogger.info("Could not check available quota. Proceeding with upload anyway.", [.error: propfindError, .url: parentRemotePath])
            }
        }
    }

    guard !cancellation.isCancelled, !Task.isCancelled else {
        return (nil, nil, nil, nil, .other(NKError(error: URLError(.cancelled))), nil)
    }

    func recordCreateAttempt() throws -> PendingCreateUploadRecord? {
        guard let createChecksum else { return nil }
        guard !cancellation.isCancelled, !Task.isCancelled else { throw NKError.cancelled }
        let attempt = PendingCreateUploadRecord(
            account: account.ncKitAccount,
            itemIdentifier: itemIdentifier,
            remotePath: remotePath,
            checksum: createChecksum,
            baseOcId: replacement?.ocId,
            baseEtag: replacement?.etag
        )
        guard dbManager.recordPendingCreateUpload(attempt, replacing: pendingAttempt) else {
            throw NKError.metadataDatabaseWriteFailed
        }
        return attempt
    }

    func restorePriorAttempt(replacing attempt: PendingCreateUploadRecord) {
        // A success under another path stays known.
        if let previous = priorAttempt ?? pendingAttempt.flatMap({ $0.isFinished ? $0 : nil }) {
            _ = dbManager.recordPendingCreateUpload(previous, replacing: attempt)
        } else {
            dbManager.discardPendingCreateUpload(attempt)
        }
    }

    let writeETag = creatingNewFile ? replacement?.etag : destinationEtag
    var createAttempt: PendingCreateUploadRecord?

    // Only the direct PUT or final assembly MOVE can change the destination.
    func startDestinationWrite() throws -> String? {
        // The request announces `fileSize`, and its body is read only now.
        guard byteCount(ofFileAt: contentsPath) == fileSize else { throw NKError.changedWhileRead }
        createAttempt = try recordCreateAttempt()
        guard !cancellation.isCancelled, !Task.isCancelled else { throw NKError.cancelled }
        try destinationWriteStartHandler()
        return createChecksum ?? editChecksum
    }

    // A file which was not set aside is sent whole, also if it has grown meanwhile.
    guard clone != nil, fileSize > chunkSize else {
        var headers = options.customHeader ?? [:]
        if let writeETag {
            headers["If-Match"] = "\"\(writeETag)\""
        } else if creatingNewFile {
            headers["If-None-Match"] = "*"
        }
        do {
            if let checksum = try startDestinationWrite() {
                headers["OC-Checksum"] = checksum
            }
        } catch {
            if let createAttempt {
                restorePriorAttempt(replacing: createAttempt)
            }
            let failure = (error as? NKError) ?? NKError(error: error)
            return (nil, nil, nil, nil, .other(failure), nil)
        }
        let (_, ocId, etag, date, size, _, remoteError) = await remoteInterface.upload(
            remotePath: remotePath,
            localPath: contentsPath,
            creationDate: creationDate,
            modificationDate: modificationDate,
            account: account,
            options: options.withUploadHeaders(headers),
            requestHandler: requestHandler,
            taskHandler: taskHandler,
            progressHandler: progressHandler
        )

        if let createAttempt, remoteError != .success, !remoteError.isAmbiguousCreateResponse {
            restorePriorAttempt(replacing: createAttempt)
        }
        if creatingNewFile,
           remoteError.isPreconditionFailedError || (replacement != nil && remoteError.hasNotFoundStatus),
           case let .finished(result) = await checkDestination(afterCollision: remoteError, replacement: replacement)
        {
            return result
        }
        if remoteError == .success, let replacement, etag?.isEmpty != false || ocId != replacement.ocId {
            return (nil, nil, nil, nil, .recoveryUnconfirmed(.invalidResponseError), createAttempt)
        }
        let failure: UploadFailure? = remoteError == .success ? nil : .other(remoteError)
        return (ocId, etag, date as? Date, size, failure, createAttempt)
    }

    guard !cancellation.isCancelled, !Task.isCancelled else {
        return (nil, nil, nil, nil, .other(.cancelled), nil)
    }
    let requiresEmptyDestination = !creatingNewFile && options.customHeader?["If-None-Match"] == "*"
    let chunkChecksum: String
    do {
        chunkChecksum = try createChecksum ?? editChecksum ?? CreateUploadChecksum.header(forFileAt: contentsPath, cancellation: cancellation)
    } catch where cancellation.isCancelled || Task.isCancelled {
        return (nil, nil, nil, nil, .other(.cancelled), nil)
    } catch {
        return (nil, nil, nil, nil, .other(NKError(error: error)), nil)
    }
    let chunkUploadId = chunkUploadIdentifier(
        forItemWithIdentifier: itemIdentifier,
        fileSize: fileSize,
        modificationDate: modificationDate,
        chunkSize: chunkSize,
        version: (remotePath, chunkChecksum)
    )

    uploadLogger.info(
        """
        Performing chunked upload to \(remotePath)
            localFilePath: \(localFilePath)
            contentsPath: \(contentsPath)
            remoteChunkStoreFolderName: \(chunkUploadId)
            chunkSize: \(chunkSize)
        """
    )

    var completedChunksDirectory: URL?
    var shouldRemoveLocalChunkUpload = false
    defer {
        if shouldRemoveLocalChunkUpload {
            removeLocalChunkUpload(
                uploadIdentifier: chunkUploadId,
                chunksDirectory: completedChunksDirectory,
                usingRemoteInterface: remoteInterface,
                dbManager: dbManager,
                logger: uploadLogger
            )
        }
    }

    // Discard local chunks for older contents or destinations. The lookup by the current
    // identifier below keeps stale rows out of this upload even if their cleanup fails.
    discardChunkUploads(
        forItemIdentifiers: [itemIdentifier],
        excluding: chunkUploadId,
        usingRemoteInterface: remoteInterface,
        dbManager: dbManager,
        logger: uploadLogger
    )

    setChunkUploadIdentifier(
        uploadIdentifier: chunkUploadId,
        itemIdentifier: itemIdentifier,
        dbManager: dbManager,
        logger: uploadLogger
    )

    // An empty list would start the upload from scratch and overwrite the recorded chunks; the identifier stays bound, so the next attempt resumes.
    guard var remainingChunks = dbManager.remoteFileChunks(uploadId: chunkUploadId) else {
        uploadLogger.error("Could not read the recorded chunks of the upload. The upload is retried later.", [.name: chunkUploadId])
        return (nil, nil, nil, nil, .other(.metadataDatabaseUnreadable), nil)
    }

    // The server deletes an abandoned folder, and with it the chunks which are not recorded as left to send.
    if !remainingChunks.isEmpty, await remoteInterface.isUploadFolderGone(chunkUploadId, of: account) {
        guard dbManager.removeRemoteFileChunks(uploadId: chunkUploadId) else {
            return (nil, nil, nil, nil, .other(.metadataDatabaseWriteFailed), nil)
        }
        remainingChunks = []
    }

    if creatingNewFile,
       priorAttempt == nil,
       remainingChunks.isEmpty,
       case let .finished(result) = await checkDestination()
    {
        return result
    }

    let chunkDestination = if replacement != nil, let destinationPath {
        account.davFilesUrl + "/" + destinationPath
    } else {
        remotePath
    }
    let chunkOptions: NKRequestOptions
    if requiresEmptyDestination {
        // Use the assembly MOVE's Overwrite condition, so the chunk requests do not inherit If-None-Match.
        var headers = options.customHeader ?? [:]
        headers.removeValue(forKey: "If-None-Match")
        chunkOptions = options.withUploadHeaders(headers)
    } else {
        chunkOptions = options
    }
    let isResuming = !remainingChunks.isEmpty
    let (_, file, chunksDirectory, failure) = await remoteInterface.chunkedUpload(
        localPath: contentsPath,
        remotePath: chunkDestination,
        remoteChunkStoreFolderName: chunkUploadId,
        localDirectory: dbManager.temporaryDirectory,
        chunkSize: chunkSize,
        remainingChunks: remainingChunks,
        creationDate: creationDate,
        modificationDate: modificationDate,
        overwrite: !requiresEmptyDestination && (!creatingNewFile || replacement != nil),
        destinationEtag: writeETag,
        account: account,
        options: chunkOptions,
        currentNumChunksUpdateHandler: { _ in },
        chunkCounter: { currentChunk in
            uploadLogger.info(
                """
                \(localFilePath) current chunk: \(currentChunk)
                """
            )
        },
        log: log,
        chunkUploadStartHandler: { chunks in
            uploadLogger.info("\(localFilePath) chunked upload starting...")

            // Do not add chunks to database if we have done this already
            guard !isResuming else { return }

            if !dbManager.addRemoteFileChunks(chunks) {
                uploadLogger.error("Could not write chunks to db, won't be able to resume upload if transfer stops.")
            }
        },
        requestHandler: requestHandler,
        taskHandler: taskHandler,
        progressHandler: progressHandler,
        assemblyChecksum: startDestinationWrite,
        chunkUploadCompleteHandler: { chunk in
            uploadLogger.info(
                "\(localFilePath) chunk \(chunk.fileName) done"
            )
            if !dbManager.removeRemoteFileChunk(uploadId: chunkUploadId, fileName: chunk.fileName) {
                uploadLogger.error("Could not delete chunks in db, won't resume upload correctly if transfer stops.")
            }

            chunkUploadCompleteHandler(chunk)
        }
    )

    completedChunksDirectory = chunksDirectory
    let chunkUploadCompleted = failure == nil && file != nil
    let hasRemainingChunks = dbManager.hasRemoteFileChunks(uploadId: chunkUploadId)
    let recordsDoNotFit = failure?.underlyingError.isMissingChunkError == true
    shouldRemoveLocalChunkUpload = chunkUploadCompleted || !hasRemainingChunks || recordsDoNotFit

    if let error = failure?.underlyingError,
       error.isCancelledError || error.isChunkingCancellationError,
       cancellation.isCancelled || Task.isCancelled
    {
        return (nil, nil, nil, nil, .other(.cancelled), nil)
    }

    if chunkUploadCompleted {
        if let replacement, file?.etag.isEmpty != false || file?.ocId != replacement.ocId {
            return (nil, nil, nil, nil, .recoveryUnconfirmed(.invalidResponseError), createAttempt)
        }
        uploadLogger.info("File successfully uploaded in chunks.", [.url: remotePath])
    } else if let createAttempt, let failure, !failure.underlyingError.isAmbiguousCreateResponse {
        restorePriorAttempt(replacing: createAttempt)
    }

    let collisionError: NKError? = switch failure {
        case let .destinationCollision(error, _): error
        case let .other(error) where replacement != nil && (error.isPreconditionFailedError || error.hasNotFoundStatus): error
        default: nil
    }
    if let collisionError,
       case let .finished(result) = await checkDestination(afterCollision: collisionError, replacement: replacement)
    {
        return result
    }
    return (file?.ocId, file?.etag, file?.date, file?.size, failure, createAttempt)
}
