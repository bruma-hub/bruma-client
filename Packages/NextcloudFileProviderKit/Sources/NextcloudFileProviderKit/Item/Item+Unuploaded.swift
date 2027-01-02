//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider

extension Item {
    /// Creates a file that was previously unuploaded (e.g. a previously ignored/lock file) on server
    func createUnuploaded(
        itemTarget: NSFileProviderItem,
        baseVersion _: NSFileProviderItemVersion = NSFileProviderItemVersion(),
        changedFields _: NSFileProviderItemFields,
        contents newContents: URL?,
        options _: NSFileProviderModifyItemOptions = [],
        request _: NSFileProviderRequest = NSFileProviderRequest(),
        ignoredFiles: IgnoredFilesMatcher? = nil,
        domain: NSFileProviderDomain? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress = .init(),
        dbManager: FilesDatabaseManager
    ) async -> (Item?, Error?) {
        guard newContents != nil || domain != nil else {
            logger.error(
                """
                Unable to upload modified item that was previously unuploaded.
                    filename: \(filename)
                    either the domain is nil, the provided contents are nil, or both.
                """
            )
            return (nil, ErrorPolicy.error(for: .missingContents))
        }
        let modifiedItem = self
        var contentsLocation = newContents
        if contentsLocation == nil {
            // TODO: Find a way to test me
            assert(domain != nil)
            guard let domain, let localUrl = await localUrlForContents(domain: domain) else {
                logger.error(
                    """
                    Unable to upload modified item that was previously unuploaded.
                        filename: \(modifiedItem.filename)
                        local url for contents could not be acquired.
                    """
                )
                return (nil, ErrorPolicy.error(for: .missingContents))
            }
            contentsLocation = localUrl
        }
        let (created, error) = await Self.create(
            basedOn: itemTarget,
            contents: contentsLocation,
            domain: domain,
            account: account,
            remoteInterface: remoteInterface,
            ignoredFiles: ignoredFiles,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            log: logger.log
        )
        return (created, ErrorPolicy.errorForExistingItem(error))
    }

    /// Just modifies metadata
    func modifyUnuploaded(
        itemTarget: NSFileProviderItem,
        baseVersion _: NSFileProviderItemVersion = NSFileProviderItemVersion(),
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options _: NSFileProviderModifyItemOptions = [],
        request _: NSFileProviderRequest = NSFileProviderRequest(),
        ignoredFiles _: IgnoredFilesMatcher? = nil,
        domain _: NSFileProviderDomain? = nil,
        forcedChunkSize _: Int? = nil,
        progress _: Progress = .init(),
        dbManager: FilesDatabaseManager
    ) async -> Item? {
        var modifiedParentItemIdentifier = parentItemIdentifier
        var modifiedMetadata = metadata

        if changedFields.contains(.filename) {
            modifiedMetadata.fileName = itemTarget.filename
            if !isLockFileName(modifiedMetadata.fileName) {
                modifiedMetadata.classFile = ""
                // Do the actual upload at the end, not yet
            }
        }
        if changedFields.contains(.contents),
           let newSize = try? newContents?.resourceValues(forKeys: [.fileSizeKey]).fileSize
        {
            modifiedMetadata.size = Int64(newSize)
        }
        if changedFields.contains(.parentItemIdentifier), itemTarget.parentItemIdentifier == .trashContainer {
            modifiedParentItemIdentifier = .trashContainer
        } else if changedFields.contains(.parentItemIdentifier) {
            guard let parentMetadata = dbManager.itemMetadata(
                ocId: itemTarget.parentItemIdentifier.rawValue
            ) else {
                logger.error(
                    """
                    Unable to find new parent item identifier during unuploaded item modification.
                        Filename: \(filename)
                    """
                )
                return nil
            }
            modifiedMetadata.serverUrl = parentMetadata.serverUrl + "/" + parentMetadata.fileName
            modifiedParentItemIdentifier = .init(parentMetadata.ocId)
        }
        if changedFields.contains(.creationDate),
           let newCreationDate = itemTarget.creationDate,
           let newCreationDate
        {
            modifiedMetadata.creationDate = newCreationDate
        }
        if changedFields.contains(.contentModificationDate),
           let newModificationDate = itemTarget.contentModificationDate,
           let newModificationDate
        {
            modifiedMetadata.date = newModificationDate
        }

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: modifiedMetadata.contentType)

        return await Item(
            metadata: modifiedMetadata,
            parentItemIdentifier: modifiedParentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: dbManager.offersTrash(on: remoteInterface),
            log: logger.log
        )
    }

    /// Why an item cannot take an ignored place where the server has something. An app that saves can delete that next.
    private func collisionWithServerItem(at destination: ModificationRequest.Destination, in context: ModificationContext) async -> (any Error)? {
        let folder = context.dbManager.directoryMetadata(ocId: destination.parent.rawValue)
        switch await Self.synchronizedItem(at: destination.remotePath, parentItemMetadata: folder, account: account, remoteInterface: remoteInterface, dbManager: context.dbManager) {
            case .success(nil):
                return nil
            case let .success(existing?):
                if let relativePath = account.filesRootRelativePath(for: destination.remotePath) {
                    context.dbManager.noteKeptBack(relativePath, ignoredFiles: context.ignoredFiles)
                }
                return NSFileProviderError.collision(with: existing, parentItemIdentifier: destination.parent, dbManager: context.dbManager, remoteInterface: remoteInterface, log: logger.log)
            case let .failure(error):
                return error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }
    }

    ///
    /// Apply a change only on this Mac and have macOS exclude the item from sync. The app shows the reason.
    ///
    /// The server can have the item, for example a package that was edited here. The deletion macOS then asks for must not reach it, so the exclusion is recorded, also for an ignored item: the list can change before that deletion.
    ///
    func keepOnThisMac(_ request: ModificationRequest, because reason: ItemExclusionReporter.Reason, in context: ModificationContext) async -> (Item?, Error?) {
        logger.info("Not synchronizing a change (\(reason)).", [.item: itemIdentifier, .name: filename])
        if reason != .bundle, request.changesPlace, case let .success(destination) = destination(of: request, in: context) {
            if let refusal = await collisionWithServerItem(at: destination, in: context) {
                return (nil, refusal)
            }
        }
        guard let modified = await modifyUnuploaded(itemTarget: request.target, changedFields: request.fields, contents: request.contents, dbManager: context.dbManager) else {
            logger.error("Unable to modify an item that stays on this Mac.", [.item: itemIdentifier, .name: filename])
            return (nil, ErrorPolicy.error(for: .awaitingListing))
        }
        guard context.exclusionMarkerWriter?(metadata.ocId) ?? context.dbManager.markItemAsExcludedFromSync(ocId: metadata.ocId) else {
            logger.error("Unable to record that an item is excluded.", [.item: itemIdentifier, .name: filename])
            return (nil, ErrorPolicy.error(for: .database))
        }
        if reason != .bundle {
            if let relativePath = account.filesRootRelativePath(for: modified.metadata.remotePath()) {
                context.dbManager.noteKeptBack(relativePath, ignoredFiles: context.ignoredFiles, offeredWithDate: modified.metadata.date)
            }
            if modified.metadata.directory { context.dbManager.noteKeptBackFolder(metadata.ocId) }
        }
        if let domain = context.domain, let relativePath = account.filesRootRelativePath(for: modified.metadata.remotePath()) {
            ItemExclusionReporter.report(relativePath: "/" + relativePath, fileName: modified.filename, reason: reason, domainIdentifier: domain.identifier, appProxy: context.appProxy, log: logger.log)
        }
        return (modified, NSFileProviderError(.excludedFromSync))
    }
}
