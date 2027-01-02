//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit
import UniformTypeIdentifiers

public extension Item {
    private static func hasAliasSignature(at url: URL) -> Bool {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fileHandle.close() }

        // Apple bookmark and alias files start with this signature.
        let signature = Data("book".utf8)
        return (try? fileHandle.read(upToCount: signature.count)) == signature
    }

    /// Download a file. When a version is supplied, verify its file ID and ETag before sending a conditional GET.
    ///
    /// - Parameters:
    ///   - remotePath: Server path of the file.
    ///   - localPath: Temporary destination for the downloaded contents.
    ///   - itemIdentifier: Expected File Provider item identifier, also used to register tasks.
    ///   - trashedItem: The item, if it is in the trash, where the server names it by its file ID.
    ///   - domain: Domain used to register tasks, if available.
    ///   - progress: Progress whose cancellation stops the transfer.
    ///   - knownETag: ETag of the version the server listed last.
    ///   - matchingETag: Strong ETag required for a guarded download, or `nil` for a regular download.
    ///   - cancellation: Cancellation scope that owns the network requests.
    ///   - progressHandler: Callback for transfer progress.
    /// - Returns: The transfer result, or a stale-read error if the source check or a download response cannot establish the expected version.
    internal func downloadFileContents(
        remotePath: String,
        localPath: String,
        itemIdentifier: NSFileProviderItemIdentifier,
        trashedItem: SendableItemMetadata? = nil,
        domain: NSFileProviderDomain?,
        progress: Progress,
        knownETag: String,
        matchingETag: String? = nil,
        cancellation: NetworkOperationCancellation,
        progressHandler: @Sendable @escaping (Progress) -> Void = { _ in }
    ) async -> NKError {
        guard !progress.isCancelled, !Task.isCancelled else {
            return NKError(errorCode: NSURLErrorCancelled, errorDescription: CocoaError(.userCancelled).localizedDescription)
        }
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: itemIdentifier, completionHandler: { _ in })
            }
        }
        if let matchingETag {
            let source = await readSourceFile(
                at: remotePath,
                cancellation: cancellation,
                taskHandler: registerTask
            )
            if cancellation.isCancelled {
                return .cancelled
            }
            // Nothing was learned about the file, and the download waits for the sign-in.
            if source.error.isRefusedLogin {
                return source.error
            }
            guard source.error == .success,
                  let file = source.file,
                  file.ocId == itemIdentifier.rawValue,
                  !file.directory,
                  let sourceETag = etagForConditionalWrite(file.etag),
                  sourceETag.utf8.elementsEqual(matchingETag.utf8)
            else { return .staleRemoteRead }
        }
        let ifMatch = matchingETag.map { "\"\($0)\"" }
        let (_, response, error) = await remoteInterface.downloadAsync(
            serverUrlFileName: remotePath,
            fileNameLocalPath: localPath,
            account: account.ncKitAccount,
            options: .init(customHeader: ifMatch.map { ["If-Match": $0, "Cache-Control": "no-cache"] }),
            requestHandler: { cancellation.register(request: $0) },
            taskHandler: { task in
                cancellation.register(task: task)
                registerTask(task)
            },
            progressHandler: progressHandler
        )
        guard !progress.isCancelled, !Task.isCancelled else {
            return NKError(errorCode: NSURLErrorCancelled, errorDescription: CocoaError(.userCancelled).localizedDescription)
        }
        if ifMatch != nil, error.hasNotFoundStatus {
            return .staleRemoteRead
        }
        guard error == .success || error.hasNotFoundStatus else {
            return error
        }
        if error == .success {
            let completeDownloadStatus = 200
            guard let httpResponse = response?.response,
                  httpResponse.statusCode == completeDownloadStatus,
                  httpResponse.value(forHTTPHeaderField: "Content-Range") == nil
            else { return .staleRemoteRead }
            if Self.hasETag(knownETag, in: httpResponse) {
                return .success
            }
        }

        // Neither a 404 nor contents without the expected ETag say who answered, so the server is asked about the file.
        let source = await readSourceFile(at: remotePath, cancellation: cancellation, taskHandler: registerTask)
        guard source.error == .success else { return source.error }
        guard let file = source.file,
              file.ocId == itemIdentifier.rawValue || trashedItem?.isNamed(byFileId: file.fileId) == true,
              !file.directory
        else {
            return .staleRemoteRead
        }
        guard error == .success else { return error }
        if let httpResponse = response?.response, Self.hasETag(file.etag, in: httpResponse) {
            return .success
        }
        // Without the header, the size tells the file from a page. It is compared after decompression, which restores the file's size.
        let downloadedSize = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? NSNumber)?.int64Value
        return downloadedSize == file.size ? .success : .invalidResponseError
    }

    /// Whether the reply is the given version. A server which compresses the reply weakens its ETag or appends the encoding.
    private static func hasETag(_ etag: String, in response: HTTPURLResponse) -> Bool {
        guard !etag.isEmpty else { return false }
        return ["OC-ETag", "ETag"].contains { header in
            guard var value = response.value(forHTTPHeaderField: header) else { return false }
            if value.hasPrefix("W/") {
                value.removeFirst(2)
            }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard value.hasPrefix(etag) else { return false }
            let encoding = value.dropFirst(etag.count).trimmingCharacters(in: CharacterSet(charactersIn: "-;"))
            return value == etag || ["gzip", "br", "zstd", "deflate"].contains(encoding)
        }
    }

    /// Download the folder at `directoryRemotePath` and its descendants.
    /// `requestedFolderIsPackage` classifies that folder using the database row read by `beginDownload`.
    /// Inside packages, stage listed children whose rows are marked `deleted` for folder completion.
    private func fetchDirectoryContents(
        itemIdentifier: NSFileProviderItemIdentifier,
        directoryLocalPath: String,
        rootMetadata: SendableItemMetadata,
        requestedFolderIsPackage: Bool,
        domain: NSFileProviderDomain?,
        progress: Progress,
        operation: DownloadOperation,
        childOperations: inout [DownloadOperation],
        downloadedMetadatas: inout [String: SendableItemMetadata]
    ) async throws -> [String] {
        func checkFetchCancellation() throws {
            if progress.isCancelled || Task.isCancelled {
                throw operation.error(for: CocoaError(.userCancelled))
            }
        }

        func fetchError(_ error: NKError, readingRoot: Bool = false) -> Error {
            if error == .staleRemoteRead {
                return CocoaError(.fileReadUnknown)
            }
            // A missing descendant does not mean the folder requested by File Provider is gone.
            if error.hasNotFoundStatus, !readingRoot {
                return ErrorPolicy.error(for: .changedMeanwhile)
            }
            return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
                ?? ErrorPolicy.error(for: .unexpectedReply)
        }

        progress.totalUnitCount = 1 // Add 1 for final procedures

        var directoryRemotePath = rootMetadata.remotePath()
        var remoteDirectories = [(metadata: rootMetadata, operation: operation, packageContents: requestedFolderIsPackage)]
        var downloadedFileOcIds: [String] = []
        while !remoteDirectories.isEmpty {
            let directory = remoteDirectories.removeFirst()
            let remoteDirectoryPath = directory.metadata.remotePath()
            func readDirectory() async throws -> RemoteReadResult {
                try checkFetchCancellation()
                try dbManager.validateDownload(directory.operation)
                let result = await Enumerator.readServerUrl(
                    remoteDirectoryPath,
                    account: account,
                    sourceMetadata: directory.metadata,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    domain: domain,
                    enumeratedItemIdentifier: itemIdentifier,
                    expectedDirectoryOcId: directory.operation.ocId,
                    fetchingDirectoryContents: true,
                    taskHandler: { operation.cancellation.register(task: $0) },
                    isCancelled: { progress.isCancelled || Task.isCancelled },
                    log: logger.log
                )
                try checkFetchCancellation()
                return result
            }
            var readResult = try await readDirectory()
            if readResult.error == .staleRemoteRead {
                readResult = try await readDirectory()
                // The first listing identified this directory before reconciliation rejected its snapshot.
                if readResult.error?.isNotFoundError == true {
                    throw CocoaError(.fileReadUnknown)
                }
            }

            if let readError = readResult.error, readError != .success {
                logger.error("Could not enumerate directory contents.", [.name: metadata.fileName, .url: remoteDirectoryPath, .error: readError])

                throw fetchError(readError, readingRoot: directory.operation.identifier == operation.identifier)
            }

            guard var metadatas = readResult.metadatas, !metadatas.isEmpty else {
                logger.error("Could not fetch directory contents.", [.name: metadata.fileName, .url: remoteDirectoryPath])
                throw ErrorPolicy.error(for: .unexpectedReply)
            }

            try dbManager.validateDownload(directory.operation)
            let directoryMetadata = metadatas.removeFirst()
            downloadedMetadatas[directoryMetadata.ocId] = directoryMetadata
            // Reading a folder in the Trash can find that the trash has it under another name than the database had.
            if directory.operation.identifier == operation.identifier, directoryMetadata.isTrashed {
                directoryRemotePath = directoryMetadata.remotePath()
            }
            if directory.packageContents {
                try dbManager.ensurePackageDownloadMembersExist(metadatas, for: directory.operation)
            } else {
                metadatas = try dbManager.directoryDownloadMetadatas(metadatas)
            }
            progress.totalUnitCount += Int64(metadatas.count)

            for metadata in metadatas {
                try checkFetchCancellation()
                let remotePath = metadata.remotePath()
                let relativePath =
                    remotePath.replacingOccurrences(of: directoryRemotePath, with: "")
                let childLocalPath = directoryLocalPath + relativePath
                let childOperation = operation.childOperation(for: metadata.ocId)

                guard let stagedMetadata = dbManager.beginDownload(
                    childOperation,
                    listedMetadata: metadata,
                    allowsDeletedPackageMember: directory.packageContents
                ) else {
                    throw ErrorPolicy.error(for: .changedMeanwhile)
                }
                childOperations.append(childOperation)
                downloadedMetadatas[metadata.ocId] = metadata
                if metadata.directory {
                    // Ordinary subfolders inside a package still contain package members.
                    let childPackageContents = directory.packageContents || Self.isBundleOrPackage(
                        contentType: Self.contentType(for: metadata),
                        filename: Self.filename(for: metadata)
                    )
                    remoteDirectories.append((
                        metadata: metadata,
                        operation: childOperation,
                        packageContents: childPackageContents
                    ))
                    try FileManager.default.createDirectory(
                        at: URL(fileURLWithPath: childLocalPath),
                        withIntermediateDirectories: true,
                        attributes: nil
                    )
                } else {
                    let identifier = NSFileProviderItemIdentifier(metadata.ocId)

                    let error = await downloadFileContents(
                        remotePath: remotePath,
                        localPath: childLocalPath,
                        itemIdentifier: identifier,
                        trashedItem: metadata.isTrashed ? metadata : nil,
                        domain: domain,
                        progress: progress,
                        knownETag: metadata.etag,
                        matchingETag: stagedMetadata.retainsLocalUpload ? etagForConditionalWrite(stagedMetadata.etag) : nil,
                        cancellation: operation.cancellation
                    )

                    guard error == .success else {
                        logger.error("Could not acquire contents of item.", [.name: metadata.fileName, .url: remotePath, .error: error])
                        let cancelled = error.errorCode == NSURLErrorCancelled
                        _ = try? dbManager.finishDownload(
                            childOperation,
                            status: cancelled ? .normal : .downloadError,
                            downloaded: false,
                            error: cancelled ? nil : error.errorDescription
                        )
                        throw operation.error(for: fetchError(error))
                    }
                    try dbManager.validateDownload(childOperation)
                    // The server can list an alias as a generic file, so recheck known aliases when their ETag changes.
                    if stagedMetadata.etag != metadata.etag,
                       stagedMetadata.contentType == UTType.aliasFile.identifier,
                       Self.hasAliasSignature(at: URL(fileURLWithPath: childLocalPath))
                    {
                        downloadedMetadatas[metadata.ocId]?.contentType = UTType.aliasFile.identifier
                    }
                    downloadedFileOcIds.append(metadata.ocId)
                }

                progress.completedUnitCount += 1
            }
        }

        return downloadedFileOcIds
    }

    /// Fetch contents for File Provider. A guarded fetch may return the server version while preserving a pending upload in the metadata database.
    ///
    /// - Parameters:
    ///   - domain: Domain used to register tasks and refresh download actions, if available.
    ///   - progress: Progress for the fetch and its cancellation.
    ///   - dbManager: Metadata database that owns download state.
    /// - Returns: A contents URL and the current item on success, or the error that prevented the fetch.
    func fetchContents(
        domain: NSFileProviderDomain? = nil,
        progress: Progress = .init(),
        dbManager: FilesDatabaseManager
    ) async -> (URL?, Item?, Error?) {
        await NetworkOperationCancellation(log: logger.log).run(progress: progress) { @Sendable cancellation in
            await self.performFetchContents(domain: domain, progress: progress, dbManager: dbManager, cancellation: cancellation)
        }
    }

    internal func performFetchContents(
        domain: NSFileProviderDomain?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        cancellation: NetworkOperationCancellation
    ) async -> (URL?, Item?, Error?) {
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, CocoaError(.userCancelled))
        }
        let ocId = itemIdentifier.rawValue
        guard !metadata.isLockFile else {
            logger.info("System requested fetch of lock file, will just provide local contents URL if possible.", [.name: filename])

            if let domain, let localUrl = await localUrlForContents(domain: domain) {
                return (localUrl, self, nil)
            } else {
                logger.error("Could not get local content URL for lock file.")
                return (nil, self, NSFileProviderError(.excludedFromSync))
            }
        }

        // Give each fetch its own destination so cleanup cannot remove another fetch's contents.
        let localPath = dbManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let operation = DownloadOperation(ocId: ocId, cancellation: cancellation, log: logger.log)
        guard var updatedMetadata = dbManager.beginDownload(operation) else {
            logger.error("Could not acquire updated metadata, unable to update item status to downloading.", [.item: itemIdentifier])

            if let current = dbManager.itemMetadata(ocId: ocId), !current.deleted {
                return (nil, nil, ErrorPolicy.error(for: .changedMeanwhile))
            }
            return (
                nil,
                nil,
                NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
            )
        }

        let serverUrlFileName = updatedMetadata.remotePath()
        let currentContentType = Self.contentType(for: updatedMetadata)
        let isDirectory = currentContentType.conforms(to: .directory)
        logger.debug("Fetching item.", [.name: updatedMetadata.fileName, .url: serverUrlFileName])

        var childOperations: [DownloadOperation] = []
        var downloadedMetadatas: [String: SendableItemMetadata] = [:]
        var downloadedFileOcIds: [String] = []
        var contentsReturned = false
        var fetchErrorDescription: String?
        var fetchWasCancelled = false
        defer {
            if !contentsReturned {
                for childOperation in childOperations {
                    _ = try? dbManager.finishDownload(childOperation, status: .normal, downloaded: false)
                }
                let cancelled = fetchWasCancelled || cancellation.isCancelled || Task.isCancelled
                _ = try? dbManager.finishDownload(
                    operation,
                    status: cancelled ? .normal : .downloadError,
                    downloaded: false,
                    error: cancelled ? nil : fetchErrorDescription
                )
                do {
                    try FileManager.default.removeItem(at: localPath)
                } catch CocoaError.fileNoSuchFile {
                    // Failure may precede creation of the temporary contents.
                } catch {
                    logger.error("Could not remove unreturned download contents.", [.item: ocId, .url: localPath, .error: error])
                }
            }
        }

        if isDirectory {
            logger.debug("is a directory, creating directory locally and fetching its contents.", [.item: ocId, .name: updatedMetadata.fileName])

            do {
                try FileManager.default.createDirectory(
                    at: localPath,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            } catch {
                logger.error("Could not create directory for item.", [.name: updatedMetadata.fileName, .error: error, .url: localPath])

                fetchErrorDescription = error.localizedDescription
                return (nil, nil, operation.error(for: error))
            }

            do {
                let requestedFolderIsPackage = Self.isBundleOrPackage(
                    contentType: currentContentType,
                    filename: Self.filename(for: updatedMetadata)
                )
                downloadedFileOcIds = try await fetchDirectoryContents(
                    itemIdentifier: itemIdentifier,
                    directoryLocalPath: localPath.path,
                    rootMetadata: updatedMetadata,
                    requestedFolderIsPackage: requestedFolderIsPackage,
                    domain: domain,
                    progress: progress,
                    operation: operation,
                    childOperations: &childOperations,
                    downloadedMetadatas: &downloadedMetadatas
                )
            } catch {
                logger.error("Could not fetch directory contents.", [.item: ocId, .error: error])

                fetchWasCancelled = error is CancellationError || (error as? CocoaError)?.code == .userCancelled
                fetchErrorDescription = error.localizedDescription
                return (nil, nil, operation.error(for: error))
            }

        } else {
            let matchingETag = updatedMetadata.retainsLocalUpload ? etagForConditionalWrite(updatedMetadata.etag) : nil
            var remotePath = serverUrlFileName
            // The database can have the name from before the deletion.
            if updatedMetadata.serverUrl == account.trashUrl {
                switch await resolveTrashbinItemRemotePath(taskHandler: { cancellation.register(task: $0) }) {
                    case let .resolved(path):
                        remotePath = path
                    case .alreadyGone:
                        return (nil, nil, operation.error(for: NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)))
                    case let .unresolved(error):
                        fetchErrorDescription = error.errorDescription
                        return (nil, nil, operation.error(for: error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)))
                }
            }
            let error = await downloadFileContents(
                remotePath: remotePath,
                localPath: localPath.path,
                itemIdentifier: itemIdentifier,
                trashedItem: updatedMetadata.isTrashed ? updatedMetadata : nil,
                domain: domain,
                progress: progress,
                knownETag: updatedMetadata.etag,
                matchingETag: matchingETag,
                cancellation: cancellation,
                progressHandler: { progress.showBytes(of: $0) }
            )

            if error != .success {
                logger.error("Could not acquire contents of item.", [.item: ocId, .name: updatedMetadata.fileName, .error: error])

                fetchWasCancelled = error.errorCode == NSURLErrorCancelled
                fetchErrorDescription = error.errorDescription
                // The server has the file but its contents were not found, which the next attempt settles.
                let isUndecided = error.hasNotFoundStatus && !error.isNotFoundError
                let reported = isUndecided
                    ? ErrorPolicy.error(for: .changedMeanwhile)
                    : error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier) ?? ErrorPolicy.error(for: .unexpectedReply)
                return (nil, nil, operation.error(for: reported))
            }
        }

        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, operation.error(for: CocoaError(.userCancelled)))
        }
        logger.debug("Acquired contents of item.", [.item: ocId, .name: updatedMetadata.fileName])

        var detectedContentType: String?
        if !isDirectory,
           updatedMetadata.contentType != UTType.aliasFile.identifier,
           Self.hasAliasSignature(at: localPath)
        {
            logger.debug("Detected macOS alias file by magic number.", [.name: updatedMetadata.fileName])
            updatedMetadata.contentType = UTType.aliasFile.identifier
            detectedContentType = UTType.aliasFile.identifier
        }

        let parentItemIdentifier = await Enumerator.parentItemIdentifierWithRemoteFallback(
            fromMetadata: updatedMetadata,
            remoteInterface: remoteInterface,
            account: account,
            dbManager: dbManager,
            taskHandler: { cancellation.register(task: $0) },
            isCancelled: { cancellation.isCancelled }
        )
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, operation.error(for: CocoaError(.userCancelled)))
        }
        guard let parentItemIdentifier else {
            logger.error("Could not find parent item id for file.", [.name: metadata.fileName])

            let error = ErrorPolicy.error(for: .awaitingListing)
            fetchErrorDescription = error.localizedDescription
            return (nil, nil, operation.error(for: error))
        }

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: updatedMetadata.contentType)
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, operation.error(for: CocoaError(.userCancelled)))
        }

        let remoteSupportsTrash = await dbManager.offersTrash(on: remoteInterface)
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, nil, operation.error(for: CocoaError(.userCancelled)))
        }
        do {
            if isDirectory {
                updatedMetadata = try dbManager.finishDirectoryDownload(operation, children: childOperations, metadatas: downloadedMetadatas)
                progress.completedUnitCount += 1
            } else {
                updatedMetadata = try dbManager.finishDownload(
                    operation,
                    status: .normal,
                    downloaded: true,
                    contentType: detectedContentType
                )
                dbManager.noteSyncedContents(at: localPath, ofItem: ocId)
            }
        } catch {
            fetchErrorDescription = error.localizedDescription
            // File Provider accepts only Cocoa and File Provider errors.
            let errorDomain = (error as NSError).domain
            let completionError: Error = if errorDomain == NSCocoaErrorDomain || errorDomain == NSFileProviderErrorDomain {
                error
            } else {
                ErrorPolicy.error(for: .database)
            }
            return (nil, nil, operation.error(for: completionError))
        }

        // Refresh ancestor actions after the successful download state has been saved.
        if let domain, let manager = NSFileProviderManager(for: domain) {
            let fileOcIds = isDirectory ? Set(downloadedFileOcIds) : [ocId]
            if !fileOcIds.isEmpty {
                refreshRemoveDownloadVisibility(
                    forAncestorsOfFileOcIds: fileOcIds,
                    domain: domain.identifier,
                    manager: manager,
                    dbManager: dbManager,
                    logger: logger
                )
            }
        }
        let fpItem = Item(
            metadata: updatedMetadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteSupportsTrash,
            log: logger.log
        )

        // The caller owns the contents once we return them, even if cancellation arrives now.
        contentsReturned = true
        return (localPath, fpItem, nil)
    }

    internal func performFetchThumbnail(
        size: CGSize,
        domain: NSFileProviderDomain?,
        progress: Progress,
        cancellation: NetworkOperationCancellation
    ) async -> (Data?, Error?) {
        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, CocoaError(.userCancelled))
        }
        guard let thumbnailUrl = metadata.thumbnailUrl(size: size) else {
            logger.debug("Unknown thumbnail URL.", [.item: itemIdentifier, .name: filename])
            return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
        }

        logger.debug("Fetching thumbnail.", [.name: filename, .url: thumbnailUrl])

        let (_, data, error) = await remoteInterface.downloadThumbnail(
            url: thumbnailUrl, account: account, options: .init(), taskHandler: { task in
                cancellation.register(task: task)
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: self.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard !progress.isCancelled, !Task.isCancelled else {
            return (nil, CocoaError(.userCancelled))
        }
        if error != .success {
            logger.error("Could not acquire thumbnail.", [.item: itemIdentifier, .name: filename, .url: thumbnailUrl, .error: error])
        }

        // The server has no preview of the item, which says nothing about the item.
        let previewIsMissing = error.errorCode == 404
        return previewIsMissing ? (nil, nil) : (data, error.fileProviderError(
            handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier
        ))
    }
}
