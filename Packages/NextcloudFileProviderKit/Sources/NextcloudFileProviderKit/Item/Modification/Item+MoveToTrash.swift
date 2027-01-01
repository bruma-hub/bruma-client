//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// Moving an item to the server's trash, which takes only what is deleted, with what else macOS changes in the same request.
extension Item {
    /// - Parameter folder: The trashed folder macOS moved the item into, if it is not directly in the Trash.
    func moveToTrash(_ request: ModificationRequest, into folder: NSFileProviderItemIdentifier?, in context: ModificationContext) async -> (Item?, Error?) {
        if let error = await errorWithoutTrash() {
            return (nil, error)
        }
        if folder == nil, let trashed = await trashedOnThisMac(request, in: context) {
            return (trashed, nil)
        }

        var item = self
        var deletedVersion = request.baseVersion.contentVersion
        if request.changesContents, !request.concernsFolder {
            // In the trash the server takes no contents.
            let (editedItem, editError) = await modifyContents(request, at: metadata.remotePath(), in: context)
            guard editError == nil, let editedItem else {
                logger.error("Could not upload an edit before moving the item to the trash.", [.item: self, .error: editError])
                return (nil, editError)
            }
            item = editedItem
            deletedVersion = editedItem.itemVersion.contentVersion
        }

        let nameBeforeTrashing = item.filename
        // An earlier attempt can have given it the name.
        if request.changesName, item.filename != request.target.filename {
            do {
                item = try await item.renamedForTrash(to: request.target.filename, deletedVersion: deletedVersion, in: context)
            } catch {
                if let current = Self.itemGivenBack(by: error) {
                    return (current, nil)
                }
                return (nil, error)
            }
        }

        let (trashedItem, trashingError) = await Self.trash(
            item,
            account: account,
            dbManager: context.dbManager,
            domain: context.domain,
            deletedVersion: deletedVersion,
            progress: context.progress,
            // The folder can be taken out of the Trash during a long upload, with the item in it.
            isStillInTrash: { if let folder { await context.isShownInTrash(folder) } else { true } },
            log: logger.log
        )
        guard let trashingError else { return (trashedItem, nil) }
        if let current = Self.itemGivenBack(by: trashingError) {
            return await (current.takingBackName(nameBeforeTrashing, domain: context.domain, progress: context.progress, dbManager: context.dbManager), nil)
        }
        return (item, trashingError)
    }

    private func errorWithoutTrash() async -> (any Error)? {
        let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account)
        guard let capabilities, error == .success else {
            logger.error("Could not acquire capabilities during item move to trash, won't proceed.", [.item: self, .error: error])
            return error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }
        guard capabilities.files?.undelete == true else {
            logger.error("Cannot delete item as server does not support trashing.", [.item: self])
            return NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
        }
        return nil
    }

    ///
    /// The server's trash has the item under the name it had, so the item gets the new one before.
    ///
    /// - Returns: The renamed item, or this one when the user may only delete it.
    ///
    private func renamedForTrash(to name: String, deletedVersion: Data, in context: ModificationContext) async throws -> Item {
        // Trashing checks again, but a refusal should not leave the item renamed.
        let check = try await verifyDeletion(of: deletedVersion, at: metadata.remotePath(), progress: context.progress, taskHandler: { _ in })
        guard check.error == .success else {
            signalUploadReconciliation(for: context.domain)
            throw check.error == .staleRemoteRead || check.error.isNotFoundError
                ? Self.uploadVerificationRetryError(progress: context.progress)
                : check.error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }
        let (renamedItem, renameError) = await moveWhileModifying(
            newFileName: name,
            newParentItemIdentifier: parentItemIdentifier,
            newParentItemRemotePath: metadata.serverUrl,
            domain: context.domain,
            progress: context.progress,
            dbManager: context.dbManager
        )
        if let renamedItem, renameError == nil {
            return renamedItem
        }
        logger.error("Could not rename pre-trash item.", [.item: itemIdentifier, .error: renameError])
        guard let renameError, !ErrorPolicy.isForbidden(renameError) else { return self }
        throw renameError
    }
}
