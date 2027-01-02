//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// Giving an item another name or folder on the server.
extension Item {
    /// Move or rename the item without overwriting the destination. Verify the source before moving a file with an unresolved local edit.
    ///
    /// - Parameters:
    ///   - newFileName: Name at the destination.
    ///   - newParentItemIdentifier: File Provider identifier of the destination parent.
    ///   - newParentItemRemotePath: Server path of the destination parent.
    ///   - verifiedSourceETag: Strong ETag from an earlier verification of the source, if available.
    ///   - contentOptions: File Provider options for a content edit requested with the move.
    ///   - domain: Domain used to register tasks and signal reconciliation, if available.
    ///   - progress: Progress whose cancellation is checked during source verification and move recovery.
    ///   - dbManager: Metadata database that records the move.
    /// - Returns: The resulting item on success or an error if the move could not be completed.
    public func move(
        newFileName: String,
        newParentItemIdentifier: NSFileProviderItemIdentifier,
        newParentItemRemotePath: String,
        verifiedSourceETag: String? = nil,
        contentOptions: NSFileProviderModifyItemOptions? = nil,
        domain: NSFileProviderDomain? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager
    ) async -> (Item?, Error?) {
        let ocId = itemIdentifier.rawValue
        guard dbManager.transfers.beginItemModification(ocId: ocId) else {
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }
        defer { dbManager.transfers.endItemModification(ocId: ocId) }
        return await moveWhileModifying(
            newFileName: newFileName,
            newParentItemIdentifier: newParentItemIdentifier,
            newParentItemRemotePath: newParentItemRemotePath,
            verifiedSourceETag: verifiedSourceETag,
            contentOptions: contentOptions,
            domain: domain,
            progress: progress,
            dbManager: dbManager
        )
    }

    /// The caller must already hold the item reservation from `beginItemModification`.
    /// This lets `modify()` keep the reservation across the move and any following content upload.
    func moveWhileModifying(
        newFileName: String,
        newParentItemIdentifier: NSFileProviderItemIdentifier,
        newParentItemRemotePath: String,
        verifiedSourceETag: String? = nil,
        contentOptions: NSFileProviderModifyItemOptions? = nil,
        domain: NSFileProviderDomain? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager
    ) async -> (Item?, Error?) {
        let ocId = itemIdentifier.rawValue
        guard let current = dbManager.itemMetadata(ocId: ocId),
              !current.deleted,
              current.hasSameLocation(as: metadata),
              !current.isPendingConflictCopy,
              !current.requiresUploadListing
        else { return (nil, CocoaError(.fileWriteUnknown)) }
        if contentOptions != nil, current.awaitsUploadVerification, verifiedSourceETag == nil {
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }
        let oldRemotePath = metadata.remotePath()
        let newRemotePath = newParentItemRemotePath + "/" + newFileName
        let registerTask = taskRegistration(with: domain)
        var sourceETag = etagForConditionalWrite(verifiedSourceETag)
        if sourceETag == nil, current.requiresSourceVerificationForMutation {
            sourceETag = await verifySourceETag(at: oldRemotePath, progress: progress, taskHandler: registerTask).etag
            guard sourceETag != nil else {
                signalUploadReconciliation(for: domain)
                return (nil, Self.uploadVerificationRetryError(progress: progress))
            }
        }
        if let contentOptions,
           metadata.uploadRecovery?.conflictNeedsRefresh != nil,
           sourceETag != etagForConditionalWrite(metadata.etag)
        {
            return (nil, uploadConflictError(domain: domain, nativeFailOnConflict: Self.usesNativeConflictHandling(contentOptions)))
        }
        let (_, _, moveError) = await remoteInterface.move(
            remotePathSource: oldRemotePath,
            remotePathDestination: newRemotePath,
            overwrite: false,
            account: account,
            options: .init(customHeader: sourceETag.map { ["If-Match": "\"\($0)\""] }),
            taskHandler: registerTask
        )

        let newMetadata: SendableItemMetadata
        if moveError.isPreconditionFailedError {
            logger.info(
                "Checking the move after the server reported a precondition failure.",
                [.item: itemIdentifier, .url: newRemotePath, .error: moveError]
            )
            let recovery = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { cancellation -> Result<SendableItemMetadata, Error> in
                do {
                    return try await .success(self.recoverMove(
                        from: oldRemotePath,
                        to: newRemotePath,
                        newFileName: newFileName,
                        newParentItemRemotePath: newParentItemRemotePath,
                        registerTask: registerTask,
                        cancellation: cancellation,
                        dbManager: dbManager
                    ))
                } catch {
                    return .failure(error)
                }
            }

            switch recovery {
                case let .success(recoveredMetadata):
                    logger.info("Reconciled the completed move.", [.item: itemIdentifier, .url: newRemotePath])
                    newMetadata = recoveredMetadata
                case let .failure(error):
                    if sourceETag != nil {
                        signalUploadReconciliation(for: domain)
                        if (error as? CocoaError)?.code == .fileWriteUnknown {
                            return (nil, Self.uploadVerificationRetryError(progress: progress))
                        }
                    }
                    return (nil, error)
            }
        } else {
            guard moveError == .success else {
                // The working set reports whether the item was moved or deleted.
                if moveError.hasNotFoundStatus {
                    signalUploadReconciliation(for: domain)
                    return (nil, Self.uploadVerificationRetryError(progress: progress))
                }
                logger.error(
                    "Could not move the item.",
                    [.item: itemIdentifier, .url: newRemotePath, .error: moveError]
                )
                return await (nil, moveError.fileProviderError(
                    handlingCollisionAgainstItemInRemotePath: newRemotePath,
                    dbManager: dbManager,
                    remoteInterface: remoteInterface,
                    log: logger.log
                ))
            }

            if contentType.conforms(to: .directory) {
                _ = dbManager.renameDirectoryAndPropagateToChildren(
                    ocId: ocId,
                    newServerUrl: newParentItemRemotePath,
                    newFileName: newFileName
                )
            } else {
                dbManager.renameItemMetadata(
                    ocId: ocId,
                    newServerUrl: newParentItemRemotePath,
                    newFileName: newFileName
                )
            }

            guard let storedMetadata = dbManager.itemMetadata(ocId: ocId) else {
                logger.error("Could not acquire the moved item's metadata.", [.item: itemIdentifier])
                return (nil, ErrorPolicy.error(for: .database))
            }
            newMetadata = storedMetadata
        }

        signalUploadReconciliation(for: domain)
        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)

        let modifiedItem = await Item(
            metadata: newMetadata,
            parentItemIdentifier: newParentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: dbManager.offersTrash(on: remoteInterface),
            log: logger.log
        )
        return (modifiedItem, nil)
    }

    private func recoverMove(
        from sourcePath: String,
        to destinationPath: String,
        newFileName: String,
        newParentItemRemotePath: String,
        registerTask: @Sendable @escaping (URLSessionTask) -> Void,
        cancellation: NetworkOperationCancellation,
        dbManager: FilesDatabaseManager
    ) async throws -> SendableItemMetadata {
        func identifier(at remotePath: String) async throws -> String? {
            try cancellation.checkCancellation()
            let (_, files, _, error) = await remoteInterface.enumerate(
                remotePath: remotePath,
                depth: .target,
                showHiddenFiles: true,
                includeHiddenFiles: [],
                requestBody: nil,
                account: account,
                options: .init(createProperties: [.id, .resourcetype]),
                taskHandler: { task in
                    cancellation.register(task: task)
                    registerTask(task)
                }
            )
            try cancellation.checkCancellation()
            if error.isCancelledError {
                throw CocoaError(.userCancelled)
            }
            if error.isNotFoundError {
                return nil
            }
            guard error == .success else {
                logger.error("Could not look up the move path.", [.item: itemIdentifier, .url: remotePath, .error: error])
                // A failed PROPFIND provides no evidence of a filename collision.
                throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
            }
            guard files.count == 1,
                  let file = files.first,
                  file.fullUrlMatches(remotePath)
            else {
                logger.error("The move path lookup did not return exactly the requested item.", [.item: itemIdentifier, .url: remotePath])
                throw ErrorPolicy.error(for: .changedMeanwhile)
            }

            let ocId = file.ocId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ocId.isEmpty else {
                logger.error("The move path lookup returned an empty item identifier.", [.item: itemIdentifier, .url: remotePath])
                throw ErrorPolicy.error(for: .changedMeanwhile)
            }
            return ocId
        }

        guard let destinationId = try await identifier(at: destinationPath) else {
            logger.error("The move destination was missing during recovery.", [.item: itemIdentifier, .url: destinationPath])
            throw ErrorPolicy.error(for: .changedMeanwhile)
        }
        let sourceId = try await identifier(at: sourcePath)
        let ocId = itemIdentifier.rawValue

        if sourceId == ocId, destinationId != ocId {
            logger.info("Confirmed the move destination is occupied by another item.", [.item: itemIdentifier, .url: destinationPath])
            throw NSFileProviderError(.filenameCollision)
        }
        // A shared item can have the same identifier at both locations.
        guard destinationId == ocId, sourceId != ocId else {
            logger.error("The server paths did not confirm a completed move.", [.item: itemIdentifier, .url: destinationPath])
            throw ErrorPolicy.error(for: .changedMeanwhile)
        }

        do {
            return try await dbManager.reconcileCompletedMove(
                ocId: ocId,
                sourcePath: sourcePath,
                newServerUrl: newParentItemRemotePath,
                newFileName: newFileName,
                isCancelled: { cancellation.isCancelled }
            )
        } catch is CancellationError {
            throw CocoaError(.userCancelled)
        } catch {
            logger.error("Could not reconcile the completed move.", [.item: itemIdentifier, .url: destinationPath, .error: error])
            throw ErrorPolicy.error(for: .changedMeanwhile)
        }
    }
}
