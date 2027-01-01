//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// The changes of place macOS asks for, with new contents at the new place.
extension Item {
    /// Take the item out of the Trash if it is there, give it the requested name and folder, and upload its new contents there.
    func relocate(_ request: ModificationRequest, to destination: ModificationRequest.Destination, in context: ModificationContext) async -> (Item?, Error?) {
        var item = self
        if parentItemIdentifier != destination.parent, parentItemIdentifier == .trashContainer, metadata.isTrashed {
            let (restoredItem, restoreError) = await Self.restoreFromTrash(
                self,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: context.dbManager,
                domain: context.domain,
                log: logger.log
            )
            if let restoreError {
                return await createAgainIfMissing(after: restoreError, request, in: context)
            }
            item = restoredItem
        }

        // The restore can have completed the change.
        let renamesItem = request.changesName && item.filename != destination.name
        let movesItem = request.changesFolder && item.parentItemIdentifier != destination.parent
        var verifiedContents: UploadContents?
        if renamesItem || movesItem {
            let source: (etag: String?, contents: UploadContents?)
            do {
                source = try await item.verifiedSourceOfMove(for: request, in: context)
            } catch {
                return (nil, error)
            }
            verifiedContents = source.contents
            let (movedItem, moveError) = await item.moveWhileModifying(
                newFileName: destination.name,
                newParentItemIdentifier: destination.parent,
                newParentItemRemotePath: destination.folderPath,
                verifiedSourceETag: source.etag,
                contentOptions: request.changesContents ? request.options : nil,
                domain: context.domain,
                progress: context.progress,
                dbManager: context.dbManager
            )
            if let moveError, item.metadata.isTrashed {
                return await item.createAgainIfMissing(after: moveError, request, in: context)
            }
            guard moveError == nil, let movedItem else {
                return (nil, moveError)
            }
            item = movedItem
        }

        guard request.uploadsContents(to: destination) else { return (item, nil) }
        return await item.modifyContents(request, at: destination.remotePath, verifiedContents: verifiedContents, in: context)
    }

    ///
    /// Check before a move for an edit that the server has the version the edit replaces.
    ///
    /// - Returns: The ETag the move depends on, if it had to be checked, and the edit, if it was read for that.
    ///
    private func verifiedSourceOfMove(for request: ModificationRequest, in context: ModificationContext) async throws -> (etag: String?, contents: UploadContents?) {
        if request.changesContents, metadata.awaitsUploadVerification {
            guard let contents = request.contents else { throw Self.uploadVerificationRetryError(progress: context.progress) }
            let local: UploadContents
            do {
                local = try Self.uploadDigest(at: contents, isCancelled: { context.isCancelled })
            } catch {
                logger.error("Could not read an edit before moving its file.", [.item: itemIdentifier, .error: error])
                throw Self.uploadVerificationRetryError(progress: context.progress)
            }
            let version = try await verifiedUploadVersion(for: metadata, at: metadata.remotePath(), local: local, request: request, in: context, taskHandler: { _ in })
            return (version.etag, local)
        }
        guard request.isEditBeforeFirstSync, !request.concernsFolder else { return (nil, nil) }
        guard let etag = await verifySourceETag(at: metadata.remotePath(), progress: context.progress, taskHandler: { _ in }).etag else {
            signalUploadReconciliation(for: context.domain)
            throw Self.uploadVerificationRetryError(progress: context.progress)
        }
        return (etag, nil)
    }

    private func createAgainIfMissing(after failure: any Error, _ request: ModificationRequest, in context: ModificationContext) async -> (Item?, Error?) {
        await createAgainIfMissing(
            after: failure,
            itemTarget: request.target,
            contents: request.changesContents ? request.contents : nil,
            ignoredFiles: context.ignoredFiles,
            domain: context.domain,
            forcedChunkSize: context.forcedChunkSize,
            progress: context.progress,
            dbManager: context.dbManager,
            appProxy: context.appProxy,
            requestContents: context.requestContents,
            requestItem: context.requestItem
        )
    }
}
