//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

public extension Item {
    private func deletionCancelled(progress: Progress, error: NKError? = nil) -> Bool {
        Task.isCancelled || progress.isCancelled || error?.isCancelledError == true
    }

    /// > Note: The trashing parameter does not affect whether the server will trash this or not.
    /// That's out of our hands. Instead, this is used internally to properly handle the metadata
    /// update automatically when we conduct a move of an item to the trash.
    ///
    /// - Parameter deletedVersion: The content version the user deleted. The server must still have it. Without it, the version of this item counts.
    func delete(
        trashing: Bool = false,
        options: NSFileProviderDeleteItemOptions = [.recursive],
        domain: NSFileProviderDomain? = nil,
        deletedVersion: Data? = nil,
        progress: Progress = Progress(),
        ignoredFiles: IgnoredFilesMatcher? = nil,
        dbManager: FilesDatabaseManager,
        changeNotifier: (any ChangeNotificationInterface)? = nil
    ) async -> Error? {
        let ocId = itemIdentifier.rawValue
        guard dbManager.transfers.beginItemModification(ocId: ocId) else {
            return ErrorPolicy.error(for: .changedMeanwhile)
        }
        defer { dbManager.transfers.endItemModification(ocId: ocId) }
        return await deleteWhileModifying(
            trashing: trashing,
            options: options,
            domain: domain,
            deletedVersion: deletedVersion ?? itemVersion.contentVersion,
            progress: progress,
            ignoredFiles: ignoredFiles,
            dbManager: dbManager,
            changeNotifier: changeNotifier
        )
    }

    /// Delete an item after the caller has reserved it with `beginItemModification`.
    /// A move to the trash already owns that reservation through `modify()`.
    /// For a standalone delete, call `delete()` to acquire and release it.
    internal func deleteWhileModifying(
        trashing: Bool,
        options: NSFileProviderDeleteItemOptions = [.recursive],
        domain: NSFileProviderDomain?,
        deletedVersion: Data,
        progress: Progress = Progress(),
        isStillWanted: () async -> Bool = { true },
        ignoredFiles: IgnoredFilesMatcher? = nil,
        dbManager: FilesDatabaseManager,
        changeNotifier: (any ChangeNotificationInterface)? = nil
    ) async -> Error? {
        if metadata.directory, !trashing, !options.contains(.recursive),
           let refusal = await refusalUnlessEmpty(progress: progress)
        {
            return refusal
        }

        let chunkUploadOwnerIdentifiersToDiscard = chunkUploadItemIdentifiersToDiscard(dbManager: dbManager)
        var deletionCompleted = false
        defer {
            if deletionCompleted {
                discardChunkUploads(
                    forItemIdentifiers: chunkUploadOwnerIdentifiersToDiscard,
                    usingRemoteInterface: remoteInterface,
                    dbManager: dbManager,
                    logger: logger
                )
            }
        }

        let ocId = itemIdentifier.rawValue
        guard let current = dbManager.itemMetadata(ocId: ocId) else {
            return ErrorPolicy.error(for: .database)
        }
        if current.deleted, !current.isAtHoldingPath {
            return dbManager.removeExcludedFromSyncMarker(ocId: ocId) ? nil : ErrorPolicy.error(for: .database)
        }
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: self.itemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }
        func discardLocalEdit() -> Error? {
            do {
                try dbManager.uploads.discardPendingUploadWhileModifying(current)
                deletionCompleted = true
                signalUploadReconciliation(for: domain)
                return nil
            } catch {
                return error
            }
        }

        let isExcludedFromSync: Bool

        do {
            isExcludedFromSync = try dbManager.excludedFromSyncMarkerExists(ocId: ocId)
        } catch {
            // Without the marker it is unknown whether this deletion must stay local, so it is not forwarded to the server.
            logger.error("Could not look up whether the item is excluded from sync. Not deleting.", [.item: itemIdentifier, .name: filename, .error: error])
            return ErrorPolicy.error(for: .database)
        }

        if isExcludedFromSync {
            logger.info("Item deletion follows an exclusion from sync. Will delete from local database with no remote effect.", [.item: itemIdentifier, .name: filename])

            if current.retainsLocalUpload {
                if let error = discardLocalEdit() {
                    return error
                }
            } else {
                guard handleMetadataDeletion() else {
                    return ErrorPolicy.error(for: .database)
                }
            }

            guard dbManager.removeExcludedFromSyncMarker(ocId: ocId) else {
                return ErrorPolicy.error(for: .database)
            }

            deletionCompleted = true
            return nil
        }

        if current.isPendingConflictCopy || current.requiresUploadListing {
            guard !trashing else { return CocoaError(.fileWriteUnknown) }
            if !current.isPendingConflictCopy {
                guard !current.directory,
                      !current.isAtHoldingPath,
                      current.hasSameLocation(as: metadata)
                else { return CocoaError(.fileWriteUnknown) }

                let source = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
                    await readSourceFile(at: current.remotePath(), cancellation: cancellation, taskHandler: registerTask)
                }
                guard !deletionCancelled(progress: progress, error: source.error) else { return CocoaError(.userCancelled) }
                guard source.error.isNotFoundError else { return CocoaError(.fileWriteUnknown) }
            }

            return discardLocalEdit()
        }
        guard current.hasSameLocation(as: metadata) else { return CocoaError(.fileWriteUnknown) }

        let relativePath = account.filesRootRelativePath(for: metadata.remotePath(), sourceMetadata: metadata)
        let isExcluded = relativePath.map { ignoredFiles?.isExcluded($0) ?? false } ?? false

        let refusalAtHoldingPath = { [self] () -> Error in
            logger.info("Not deleting an item whose folder waits to be placed again by a listing.", [.item: ocId, .name: filename])
            return ErrorPolicy.error(for: .awaitingListing)
        }

        guard metadata.isLockFileOfLocalOrigin == false else {
            guard !metadata.isAtHoldingPath else {
                return refusalAtHoldingPath()
            }

            return await deleteLockFile(domain: domain, dbManager: dbManager, changeNotifier: changeNotifier)
        }

        guard !isExcluded || metadata.isOnServer else {
            logger.info("File is in the ignore list. Will delete from local database with no remote effect.", [.item: itemIdentifier, .name: filename])
            deletionCompleted = true
            dbManager.deleteItemMetadata(ocId: ocId)
            return nil
        }

        guard !metadata.isAtHoldingPath else {
            return refusalAtHoldingPath()
        }

        // An app that saves can keep the new file back under an ignored pattern and then delete the old one.
        let keptBack = trashing ? [:] : dbManager.keptBackNames(for: metadata, ignoredFiles: ignoredFiles)
        if !keptBack.isEmpty {
            logger.info("Not deleting an item whose replacement an ignored pattern keeps on this Mac.", [.item: ocId, .name: filename])
            do {
                try dbManager.askAboutRefusedDeletion(of: metadata, situation: .deletedHereKeptBack)
            } catch {
                logger.error("Could not record why an item is not deleted.", [.item: ocId, .error: error])
                return ErrorPolicy.error(for: .database)
            }
            // Only once the question is stored: until then the repeated deletion must be refused too.
            dbManager.forgetKeptBack(keptBack)
            return NSError.fileProviderErrorForRejectedDeletion(of: self)
        }
        dbManager.noteVacated(metadata, ignoredFiles: ignoredFiles)

        var serverFileNameUrl = metadata.remotePath()

        guard serverFileNameUrl != "" else {
            return NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
        }

        guard !metadata.isLockFile else {
            return await deleteLockFile(domain: domain, dbManager: dbManager, changeNotifier: changeNotifier)
        }

        func finishMissingDeletion() -> Error? {
            logger.info("The item was not found at the delete path.", [.item: ocId, .url: serverFileNameUrl])
            guard handleMetadataDeletion() else {
                return ErrorPolicy.error(for: .database)
            }
            deletionCompleted = true
            return nil
        }

        // Trash entries may have a server-assigned name after a filename collision. Resolve the
        // current name before permanently deleting the item.
        let isTrashbinPurge = !trashing && serverFileNameUrl.utf8.starts(with: (account.trashUrl + "/").utf8)
        guard hasValidDeletionSource(relativePath: relativePath, isTrashbinPurge: isTrashbinPurge) else {
            signalUploadReconciliation(for: domain)
            return CocoaError(.fileWriteUnknown)
        }
        if isTrashbinPurge {
            let resolution = await resolveTrashbinItemRemotePath(taskHandler: registerTask)
            guard !deletionCancelled(progress: progress) else { return CocoaError(.userCancelled) }
            switch resolution {
                case let .resolved(resolvedUrl):
                    serverFileNameUrl = resolvedUrl
                case .alreadyGone:
                    return finishMissingDeletion()
                case let .unresolved(error):
                    if error.isNotFoundError || error == .invalidData || error == .xmlError {
                        return CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: error])
                    }
                    return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
            }
        }

        let error: NKError
        do {
            error = try await deleteDAVItem(
                at: serverFileNameUrl,
                isTrashbinPurge: isTrashbinPurge,
                pendingEdit: current.requiresSourceVerificationForMutation,
                deletedVersion: deletedVersion,
                domain: domain,
                progress: progress,
                isStillWanted: isStillWanted,
                taskHandler: registerTask
            )
        } catch {
            return error
        }

        if error.isNotFoundError {
            if current.status == Status.uploadError.rawValue || current.awaitsUploadVerification,
               !trashing,
               !isTrashbinPurge,
               !current.directory
            {
                return discardLocalEdit()
            }
            if current.requiresSourceVerificationForMutation {
                signalUploadReconciliation(for: domain)
                return CocoaError(.fileWriteUnknown)
            }
            return finishMissingDeletion()
        }
        guard error == .success else {
            logger.error("Could not delete item.", [.item: ocId, .url: serverFileNameUrl, .error: error])
            return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
        }

        logger.info("Successfully deleted item.", [.item: ocId, .url: serverFileNameUrl])
        deletionCompleted = true
        dbManager.folderDeletionChecks.forget(ocId)

        guard trashing else {
            handleMetadataDeletion()
            return nil
        }

        return handleMetadataTrashModification()
    }

    /// Delete the item once the server is known to have the version the user deleted. Throw when it is not, or cannot be read.
    /// A missing source at lookup is left to the caller's pending-edit policy.
    internal func deleteDAVItem(
        at path: String,
        isTrashbinPurge: Bool,
        pendingEdit: Bool,
        deletedVersion: Data,
        domain: NSFileProviderDomain?,
        progress: Progress,
        isStillWanted: () async -> Bool,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async throws -> NKError {
        var headers: [String: String]?
        // The fresh trash listing already verified the entry using its trash identifiers.
        if !isTrashbinPurge {
            let source = try await verifyDeletion(of: deletedVersion, at: path, progress: progress, taskHandler: taskHandler)
            guard !deletionCancelled(progress: progress, error: source.error) else {
                throw CocoaError(.userCancelled)
            }
            if source.error.isNotFoundError {
                return source.error
            }
            guard source.error == .success else {
                signalUploadReconciliation(for: domain)
                if !pendingEdit,
                   source.error != .staleRemoteRead,
                   !source.error.isPreconditionFailedError,
                   let error = source.error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
                {
                    throw error
                }
                throw CocoaError(.fileWriteUnknown)
            }
            headers = source.etag.map { ["If-Match": "\"\($0)\""] }
        }
        guard await isStillWanted() else {
            logger.info("Not deleting an item whose folder is no longer in the Trash.", [.item: itemIdentifier, .name: filename])
            throw ErrorPolicy.error(for: .awaitingListing)
        }
        guard !deletionCancelled(progress: progress) else { throw CocoaError(.userCancelled) }
        let (_, _, error) = await remoteInterface.delete(
            remotePath: path,
            account: account,
            options: .init(customHeader: headers),
            taskHandler: taskHandler
        )
        if error.isCancelledError {
            throw CocoaError(.userCancelled)
        }
        let lostPendingEditSource = pendingEdit && error.isNotFoundError
        if lostPendingEditSource || error.isPreconditionFailedError {
            signalUploadReconciliation(for: domain)
            throw CocoaError(.fileWriteUnknown)
        }
        if !isTrashbinPurge, ErrorPolicy.outcome(of: .server(error)) == .needsAction(.askForPermission),
           let rejection = await rejectionOfForbiddenDeletion(at: path, progress: progress, taskHandler: taskHandler)
        {
            throw rejection
        }
        return error
    }

    internal func hasValidDeletionSource(relativePath: String?, isTrashbinPurge: Bool) -> Bool {
        guard metadata.account.utf8.elementsEqual(account.ncKitAccount.utf8),
              metadata.urlBase.utf8.elementsEqual(account.serverUrl.utf8),
              metadata.userId.utf8.elementsEqual(account.id.utf8)
        else { return false }
        if isTrashbinPurge {
            return true
        }
        guard let relativePath, !relativePath.isEmpty else { return false }
        return !relativePath.split(separator: "/").contains("..")
    }

    internal func chunkUploadItemIdentifiersToDiscard(dbManager: FilesDatabaseManager) -> [String] {
        guard metadata.directory else {
            return [metadata.ocId]
        }

        // Keep chunks for in-progress or failed uploads that recursive metadata deletion
        // deliberately preserves.
        return dbManager.descendantFileOcIds(
            underRemotePath: metadata.remotePath(),
            account: metadata.account,
            statusBelow: .inUpload
        )
    }

    @discardableResult
    private func handleMetadataDeletion() -> Bool {
        let ocId = metadata.ocId

        if metadata.directory {
            return dbManager.deleteDirectoryAndSubdirectoriesMetadata(ocId: ocId) != nil
        }

        return dbManager.deleteItemMetadata(ocId: ocId)
    }

    /// NOTE: the trashing metadata modification procedure here is rough. You SHOULD run a rescan of
    /// the trash in order to ensure you are getting a correct picture of the item's current remote
    /// state! This is important particularly for receiving the correct trash bin filename in case of
    /// there being a previous item in the trash with the same name, prompting the server to rename
    /// the newly-trashed target item
    private func handleMetadataTrashModification() -> Error? {
        let ocId = metadata.ocId

        if metadata.directory {
            _ = dbManager.renameDirectoryAndPropagateToChildren(
                ocId: ocId,
                newServerUrl: account.trashUrl,
                newFileName: filename
            )
        } else {
            dbManager.renameItemMetadata(ocId: ocId, newServerUrl: account.trashUrl, newFileName: filename)
        }

        guard var metadata = dbManager.itemMetadata(ocId: ocId) else {
            logger.error("Could not find item metadata! Cannot finish trashing procedure!", [.item: itemIdentifier, .name: filename])
            return ErrorPolicy.error(for: .database)
        }

        metadata.trashbinFileName = filename
        metadata.trashbinDeletionTime = Date()
        metadata.trashbinOriginalLocation = String(self.metadata.serverUrl + "/" + filename).replacingOccurrences(of: account.davFilesUrl + "/", with: "")
        dbManager.addItemMetadata(metadata)

        return nil
    }

    /// Outcome of resolving the true server path for a trashbin item about to be permanently deleted.
    enum TrashbinItemRemotePathResolution: Sendable {
        /// The item was found in the remote trash; the associated URL is the correct DELETE target
        /// (including any server-assigned ".d<deletion-timestamp>" suffix).
        case resolved(String)
        /// The item is no longer present in the remote trash — already permanently removed.
        case alreadyGone
        /// The server did not return a usable trash listing.
        case unresolved(NKError)
    }

    /// Look up the item's current entry in the remote trash and return its URL.
    ///
    /// The database may hold a "rough" plain trashbin filename (see ``handleMetadataTrashModification()``),
    /// but the server can append a deletion timestamp. Match each identifier against its
    /// corresponding field in the fresh listing before using the server-assigned name.
    internal func resolveTrashbinItemRemotePath(
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> TrashbinItemRemotePathResolution {
        let items: [NKTrash]
        switch await listServerTrash(taskHandler: taskHandler) {
            case let .success(listed): items = listed
            case let .failure(error): return .unresolved(error)
        }

        let matches = items.filter { $0.isEntry(of: metadata) }

        guard let match = matches.first else { return .alreadyGone }
        let hasNumericID = !match.ocId.isEmpty && match.ocId.allSatisfy(\.isNumber)
        let conflictingIDs = hasNumericID && !match.fileId.isEmpty && match.ocId != match.fileId
        let differentFileID = !metadata.fileId.isEmpty && !match.fileId.isEmpty && match.fileId != metadata.fileId
        guard matches.count == 1,
              !conflictingIDs,
              !differentFileID,
              match.directory == metadata.directory,
              items.filter({ $0.fileName == match.fileName }).count == 1,
              !match.fileName.isEmpty,
              !match.fileName.contains("/"),
              match.fileName != ".",
              match.fileName != ".."
        else { return .unresolved(.invalidData) }
        return .resolved(account.trashUrl + "/" + match.fileName)
    }

    /// What is directly in the server's trash. A listing that does not say so completely is a failure.
    internal func listServerTrash(taskHandler: @escaping @Sendable (URLSessionTask) -> Void) async -> Result<[NKTrash], NKError> {
        await Self.listServerTrash(account: account, remoteInterface: remoteInterface, taskHandler: taskHandler)
    }

    static func listServerTrash(account: Account, remoteInterface: RemoteInterface, taskHandler: @escaping @Sendable (URLSessionTask) -> Void) async -> Result<[NKTrash], NKError> {
        let (listedAccount, items, _, error) = await remoteInterface.listingTrashAsync(
            filename: nil,
            showHiddenFiles: true,
            account: account.ncKitAccount,
            options: .init(customHeader: ["Cache-Control": "no-cache"]),
            taskHandler: taskHandler
        )

        guard error == .success else {
            return .failure(error)
        }

        let trashRoots = account.davResponseForms(of: account.trashUrl + "/")
        guard listedAccount.utf8.elementsEqual(account.ncKitAccount.utf8),
              let items,
              items.allSatisfy({ item in
                  let hasID = !item.ocId.isEmpty || !item.fileId.isEmpty
                  return hasID && trashRoots.contains { $0.utf8.elementsEqual(item.filePath.utf8) }
              })
        else { return .failure(.invalidData) }
        return .success(items)
    }
}
