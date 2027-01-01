//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

extension Item {
    /// Note: When handling trashing, the server handles filename conflicts for us
    ///
    /// - Parameter isStillInTrash: Asked right before the deletion. If not, nothing is deleted and the request is repeated.
    static func trash(
        _ modifiedItem: Item,
        account: Account,
        dbManager: FilesDatabaseManager,
        domain: NSFileProviderDomain?,
        deletedVersion: Data,
        progress: Progress = Progress(),
        isStillInTrash: () async -> Bool = { true },
        log: any FileProviderLogging
    ) async -> (Item, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        let changedContents = await modifiedItem.contentsChangedOnServer(deletedVersion: deletedVersion, progress: progress)
        let deleteError = await modifiedItem.deleteWhileModifying(trashing: true, domain: domain, deletedVersion: deletedVersion, progress: progress, isStillWanted: isStillInTrash, dbManager: dbManager)

        guard deleteError == nil else {
            logger.error("Error attempting to move item into trash.", [.name: modifiedItem.filename, .error: deleteError])
            return (modifiedItem, deleteError)
        }

        let ocId = modifiedItem.itemIdentifier.rawValue

        guard var dirtyMetadata = dbManager.itemMetadata(ocId: ocId) else {
            logger.error("Could not correctly process trashing results, dirty metadata not found.", [.item: ocId, .name: modifiedItem.filename])
            return (modifiedItem, ErrorPolicy.error(for: .database))
        }

        // The server confirmed that it deleted this version. With another one, macOS downloads the contents again, and the checksum says nothing about them.
        let knownVersion = dirtyMetadata.fileProviderContentVersion ?? dirtyMetadata.etag
        let isKnownVersion = !knownVersion.isEmpty && deletedVersion == Data(knownVersion.utf8)
        if !isKnownVersion, !dirtyMetadata.checksums.isEmpty {
            dirtyMetadata.checksums = ""
            dbManager.addItemMetadata(dirtyMetadata)
        }

        let dirtyChildren = dbManager.childItems(directoryMetadata: dirtyMetadata)
        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: modifiedItem.remoteInterface, candidate: dirtyMetadata.contentType)

        let dirtyItem = await Item(
            metadata: dirtyMetadata,
            parentItemIdentifier: .trashContainer,
            account: account,
            remoteInterface: modifiedItem.remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: dbManager.offersTrash(on: modifiedItem.remoteInterface),
            log: log
        )

        // The server may have renamed the trashed file so we need to scan the entire trash
        let (_, files, _, error) = await modifiedItem.remoteInterface.listingTrashAsync(
            filename: nil,
            showHiddenFiles: true,
            account: account.ncKitAccount,
            options: .init(),
            taskHandler: { task in
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: modifiedItem.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard error == .success else {
            logger.error("Received error from post-trashing remote scan.", [.error: error])

            return (dirtyItem, error.errorKeepingItem)
        }

        guard let targetItemNKTrash = files?.first(where: { $0.isEntry(of: dirtyMetadata) })
        else {
            logger.error("Did not find trashed item in trash, asking for a rescan.", [.item: modifiedItem])
            return (dirtyItem, NSFileProviderError(.unsyncedEdits))
        }

        var postDeleteMetadata = targetItemNKTrash.toItemMetadata(account: account)
        postDeleteMetadata.ocId = modifiedItem.itemIdentifier.rawValue
        postDeleteMetadata.downloaded = dirtyMetadata.downloaded
        postDeleteMetadata.visitedDirectory = dirtyMetadata.visitedDirectory
        postDeleteMetadata.keepDownloaded = dirtyMetadata.keepDownloaded
        let versionInTrash = postDeleteMetadata.fileProviderContentVersion
        if isKnownVersion {
            postDeleteMetadata.fileProviderContentVersion = knownVersion
            postDeleteMetadata.checksums = dirtyMetadata.checksums
        }

        if postDeleteMetadata.directory {
            _ = dbManager.renameDirectoryAndPropagateToChildren(
                ocId: postDeleteMetadata.ocId,
                newServerUrl: postDeleteMetadata.serverUrl,
                newFileName: postDeleteMetadata.fileName
            )
        }

        dbManager.addItemMetadata(postDeleteMetadata)
        // The trash lists other permissions and versions than the folders had, and restoring a folder does not change its ETag.
        dbManager.forgetScannedRemoteStates(ocIds: Set(([dirtyMetadata] + dirtyChildren).filter(\.directory).map(\.ocId)))

        let postDeleteItem = await Item(
            metadata: postDeleteMetadata,
            parentItemIdentifier: .trashContainer,
            account: account,
            remoteInterface: modifiedItem.remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: dbManager.offersTrash(on: modifiedItem.remoteInterface),
            log: log
        )

        // Now we can directly update info on the child items
        let (_, childFiles, _, childError) = await modifiedItem.remoteInterface.enumerate(
            remotePath: postDeleteMetadata.serverUrl + "/" + postDeleteMetadata.fileName,
            depth: EnumerateDepth.targetAndAllChildren, // Just do it in one go
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { task in
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: modifiedItem.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard childError == .success else {
            logger.error("Received error or files from post-trashing child items remote scan.", [.error: childError])
            return (postDeleteItem, childError.errorKeepingItem)
        }

        // Update state of child files. The first is the target path, already scanned.
        for file in childFiles.dropFirst() {
            var metadata = file.toItemMetadata()

            guard let original = dirtyChildren
                .filter({ $0.ocId == metadata.ocId || $0.fileId == metadata.fileId })
                .first
            else {
                logger.info("Skipping post-trash child item metadata. Could not find matching existing item in database, cannot do ocId correction.", [.name: metadata.fileName])
                continue
            }

            metadata.ocId = original.ocId // Give original id back
            metadata.visitedDirectory = original.visitedDirectory
            metadata.keepDownloaded = original.keepDownloaded
            // The database can be older than the deleted version of the folder. With the version of the trash macOS downloads the contents again.
            let hasContents = !original.directory || original.isPackage
            metadata.fileProviderContentVersion = hasContents && !original.contentVersion.isEmpty && !changedContents.contains(original.ocId) ? original.contentVersion : versionInTrash
            if !metadata.directory {
                // The server gives a restored file its ETag back. The same one then proves that an edit of the version in the trash replaces nothing else.
                metadata.etag = original.etag
            }
            dbManager.addItemMetadata(metadata)
            logger.info("The previous addition was a post-trash child item metadata.")
        }

        return (postDeleteItem, nil)
    }

    /// Note: When restoring from the trash, the server handles filename conflicts for us
    static func restoreFromTrash(
        _ modifiedItem: Item,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        domain _: NSFileProviderDomain?,
        log: any FileProviderLogging
    ) async -> (Item, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        func finaliseRestore(target: NKFile) async -> (Item, Error?) {
            var restoredItemMetadata = target.toItemMetadata()
            restoredItemMetadata.visitedDirectory = modifiedItem.metadata.visitedDirectory
            restoredItemMetadata.keepDownloaded = modifiedItem.metadata.keepDownloaded

            guard let parentItemIdentifier = await Enumerator.parentItemIdentifierWithRemoteFallback(
                fromMetadata: restoredItemMetadata,
                remoteInterface: remoteInterface,
                account: account,
                dbManager: dbManager
            ) else {
                logger.error("Could not find parent item identifier for \(originalLocation)")
                return (modifiedItem, ErrorPolicy.error(for: .awaitingListing))
            }

            if restoredItemMetadata.directory {
                _ = dbManager.renameDirectoryAndPropagateToChildren(
                    ocId: restoredItemMetadata.ocId,
                    newServerUrl: restoredItemMetadata.serverUrl,
                    newFileName: restoredItemMetadata.fileName
                )
            }

            dbManager.addItemMetadata(restoredItemMetadata)
            // The move into a pinned folder pins it.
            restoredItemMetadata.keepDownloaded = dbManager.itemMetadata(ocId: restoredItemMetadata.ocId)?.keepDownloaded ?? restoredItemMetadata.keepDownloaded
            let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: restoredItemMetadata.contentType)

            return await (Item(
                metadata: restoredItemMetadata,
                parentItemIdentifier: parentItemIdentifier,
                account: account,
                remoteInterface: modifiedItem.remoteInterface,
                dbManager: dbManager,
                displayFileActions: displayFileActions,
                remoteSupportsTrash: dbManager.offersTrash(on: modifiedItem.remoteInterface),
                log: log
            ), nil)
        }

        let (_, _, restoreError) = await modifiedItem.remoteInterface.restoreFromTrash(
            filename: modifiedItem.metadata.fileName,
            account: account,
            options: .init(),
            taskHandler: { _ in }
        )

        guard restoreError == .success else {
            logger.error("Could not restore item from trash.", [.name: modifiedItem.filename, .error: restoreError.errorDescription])
            return (modifiedItem, restoreError.errorKeepingItem)
        }

        guard modifiedItem.metadata.trashbinOriginalLocation != "" else {
            logger.error("Could not scan restored item. The trashed file's original location is invalid.", [.name: modifiedItem.filename])
            return (modifiedItem, NSFileProviderError(.unsyncedEdits))
        }

        let originalLocation = account.davFilesUrl + "/" + modifiedItem.metadata.trashbinOriginalLocation

        let (_, files, _, enumerateError) = await modifiedItem.remoteInterface.enumerate(
            remotePath: originalLocation,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { _ in }
        )

        guard enumerateError == .success, !files.isEmpty, let target = files.first else {
            logger.error(
                """
                Could not scan restored state of file \(originalLocation)
                Received error: \(enumerateError.errorDescription)
                Files: \(files.count)
                """
            )

            return (modifiedItem, NSFileProviderError(.unsyncedEdits))
        }

        guard target.ocId == modifiedItem.itemIdentifier.rawValue else {
            logger.info("Restored item at location does not match name (it is likely that when restoring from the trash, there was another identical item).", [.name: modifiedItem.filename, .url: originalLocation])

            guard let finalSlashIndex = originalLocation.lastIndex(of: "/") else {
                return (modifiedItem, ErrorPolicy.error(for: .awaitingListing))
            }

            var parentDirectoryRemotePath = originalLocation
            parentDirectoryRemotePath.removeSubrange(finalSlashIndex ..< originalLocation.endIndex)

            logger.info("Scanning parent folder at \(parentDirectoryRemotePath) for current state of item restored from trash.")

            let (_, files, _, folderScanError) = await modifiedItem.remoteInterface.enumerate(
                remotePath: parentDirectoryRemotePath,
                depth: .targetAndDirectChildren,
                showHiddenFiles: true,
                includeHiddenFiles: [],
                requestBody: nil,
                account: account,
                options: .init(),
                taskHandler: { _ in }
            )

            guard folderScanError == .success else {
                logger.error(
                    """
                    Scanning parent folder at \(parentDirectoryRemotePath)
                    returned error: \(folderScanError.errorDescription)
                    """
                )
                return (modifiedItem, ErrorPolicy.error(for: .awaitingListing))
            }

            guard let actualTarget = files.first(
                where: { $0.ocId == modifiedItem.itemIdentifier.rawValue }
            ) else {
                logger.error(
                    """
                    Scanning parent folder at \(parentDirectoryRemotePath)
                    finished successfully but the target item restored from trash not found.
                    """
                )
                return (modifiedItem, ErrorPolicy.error(for: .awaitingListing))
            }

            return await finaliseRestore(target: actualTarget)
        }

        return await finaliseRestore(target: target)
    }
}
