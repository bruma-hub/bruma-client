//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC

public extension Item {
    /// Apply the fields File Provider changed. A retry of an unresolved edit uses the current server location for any location field File Provider did not change.
    ///
    /// - Parameters:
    ///   - itemTarget: Item with the requested properties.
    ///   - baseVersion: Version File Provider used as the base for the changes.
    ///   - changedFields: Fields File Provider asks to modify.
    ///   - newContents: URL of the replacement contents for a content edit.
    ///   - options: File Provider options for the modification.
    ///   - request: File Provider request, which nothing uses.
    ///   - ignoredFiles: Rules used to detect excluded paths, if supplied.
    ///   - domain: Domain used to register tasks, signal reconciliation and report sync issues, if available.
    ///   - forcedChunkSize: Optional override of the chunk size and upload threshold.
    ///   - progress: Progress for the modification and its cancellation.
    ///   - dbManager: Metadata database that owns the item and transfer state.
    ///   - appProxy: Optional app connection for reporting sync issues.
    ///   - locateItem: Where macOS shows an item. Without it, a new name or folder inside a trashed folder is refused.
    ///   - requestContents: Has macOS send the contents of a file the server's trash no longer has.
    ///   - requestItem: Has macOS send an item of a folder the server's trash no longer has.
    ///   - exclusionMarkerWriter: Optional writer returning whether the exclusion marker was stored. Defaults to the metadata database.
    /// - Returns: The resulting item and any error. A local item may accompany an exclusion error.
    func modify(
        itemTarget: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion = NSFileProviderItemVersion(),
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request _: NSFileProviderRequest = NSFileProviderRequest(),
        ignoredFiles: IgnoredFilesMatcher? = nil,
        domain: NSFileProviderDomain? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress = .init(),
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        locateItem: (@Sendable (NSFileProviderItemIdentifier) async throws -> URL)? = nil,
        requestContents: (@Sendable (NSFileProviderItemIdentifier) async throws -> Void)? = nil,
        requestItem: (@Sendable (NSFileProviderItemIdentifier, _ isFolder: Bool) async throws -> Void)? = nil,
        exclusionMarkerWriter: (@Sendable (String) -> Bool)? = nil
    ) async -> (Item?, Error?) {
        let changesRemoteItem = !changedFields.isDisjoint(with: [.contents, .filename, .parentItemIdentifier])
        if changesRemoteItem, !dbManager.transfers.beginItemModification(ocId: itemIdentifier.rawValue) {
            // File Provider retries this error without waiting for a domain signal.
            return (nil, Self.uploadVerificationRetryError(progress: progress))
        }
        defer {
            if changesRemoteItem {
                dbManager.transfers.endItemModification(ocId: itemIdentifier.rawValue)
            }
        }

        let request = ModificationRequest(
            stored: metadata,
            storedParent: parentItemIdentifier,
            storedMetadataVersion: itemVersion.metadataVersion,
            target: itemTarget,
            targetFolder: dbManager.directoryMetadata(ocId: itemTarget.parentItemIdentifier.rawValue),
            changedFields: changedFields,
            contents: newContents,
            baseVersion: baseVersion,
            options: options
        )
        let context = ModificationContext(
            ignoredFiles: ignoredFiles,
            domain: domain,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy,
            locateItem: locateItem,
            requestContents: requestContents,
            requestItem: requestItem,
            exclusionMarkerWriter: exclusionMarkerWriter
        )
        if request.changesPlace {
            dbManager.noteVacated(metadata, ignoredFiles: ignoredFiles)
        }
        let (item, failure) = await carryOut(request, in: context)
        guard let failure else { return (item, nil) }
        return await (item, answerUnlessDeletedOnServer(failure, request, in: context))
    }

    private func carryOut(_ request: ModificationRequest, in context: ModificationContext) async -> (Item?, Error?) {
        if let answer = await answerDiscardedEdit(of: request.target, contents: request.changesContents ? request.contents : nil, in: context) { return answer }
        if let answer = await uploadAgainIfAllowed(request, in: context) { return answer }
        switch request.kind(
            isIgnored: staysIgnored(request, in: context),
            // Unknown is taken for excluded.
            isExcludedFromSync: (try? context.dbManager.excludedFromSyncMarkerExists(ocId: metadata.ocId)) != false
        ) {
            case .editOfOutdatedVersion:
                return (nil, uploadConflictError(domain: context.domain, nativeFailOnConflict: request.failsOnConflict))
            case .packageChange:
                return await keepOnThisMac(request, because: .bundle, in: context)
            case .lockFileChange:
                return await modifyLockFile(
                    itemTarget: request.target,
                    changedFields: request.fields,
                    contents: request.contents,
                    ignoredFiles: context.ignoredFiles,
                    domain: context.domain,
                    forcedChunkSize: context.forcedChunkSize,
                    progress: context.progress,
                    dbManager: context.dbManager
                )
            case let .editInTrash(places):
                return await answerEditInTrash(request, shownIn: places, in: context)
            case .conflictCopyUpload:
                return await modifyContents(request, at: metadata.remotePath(), in: context)
            case .conflictCopyUse:
                return (self, nil)
            case .unsupportedConflictCopyChange:
                return (nil, CocoaError(.fileWriteUnknown))
            case .ignoredItemChange:
                return await keepOnThisMac(request, because: .ignored, in: context)
            case .changeBelowParkedFolder:
                logger.info("Not modifying an item whose folder waits to be placed again by a listing.", [.item: itemIdentifier, .name: filename])
                return (nil, ErrorPolicy.error(for: .awaitingListing))
            case .requestForAnotherItem:
                logger.error("Could not modify item, different identifier to the item the modification was targeting (\(request.target.itemIdentifier.rawValue)).", [.item: self])
                return (nil, ErrorPolicy.error(for: .changedMeanwhile))
            case .serverItemChange:
                return await changeOnServer(request, in: context)
        }
    }

    private func isIgnored(_ remotePath: String, in context: ModificationContext) -> Bool {
        account.filesRootRelativePath(for: remotePath).map { context.ignoredFiles?.keepsBack($0, in: context.dbManager) ?? false } ?? false
    }

    /// Whether an item the server never had stays ignored: not if it gets a name or folder that is not, or the place of an item of the server.
    private func staysIgnored(_ request: ModificationRequest, in context: ModificationContext) -> Bool {
        guard isIgnored(metadata.remotePath(), in: context) else { return false }
        guard request.changesPlace, case let .success(destination) = destination(of: request, in: context) else { return true }
        return isIgnored(destination.remotePath, in: context)
    }

    private func changeOnServer(_ request: ModificationRequest, in context: ModificationContext) async -> (Item?, Error?) {
        if request.changesContents, let error = await errorBeforeEditing(request, in: context) {
            return (nil, error)
        }
        if request.options.contains(.mayAlreadyExist) {
            // TODO: This needs to be properly handled with a check in the db
            logger.info("Modification for item may already exist.", [.item: self])
        }
        let destination: ModificationRequest.Destination
        switch self.destination(of: request, in: context) {
            case let .success(found): destination = found
            case let .failure(error): return (nil, error)
        }

        let change = request.serverChange(to: destination, trashPath: account.trashUrl, isIgnored: isIgnored(destination.remotePath, in: context))
        switch change {
            case .moveToIgnoredPlace:
                return await keepOnThisMac(request, because: .excludedDestination, in: context)
            case .creation:
                return await createUnuploaded(
                    itemTarget: request.target,
                    changedFields: request.fields,
                    contents: request.contents,
                    ignoredFiles: context.ignoredFiles,
                    domain: context.domain,
                    forcedChunkSize: context.forcedChunkSize,
                    progress: context.progress,
                    dbManager: context.dbManager
                )
            case .conflictBeforeFirstSync:
                return (nil, uploadConflictError(domain: context.domain, nativeFailOnConflict: true))
            case let .changeInTrash(places):
                guard await areShownInTrash(places, in: context) else { return (nil, ErrorPolicy.error(for: .awaitingListing)) }
                // An error would make macOS repeat the change after the restore, also when it chose the name itself.
                logger.info("Keeping the name and folder of an item in the Trash.", [.item: itemIdentifier, .name: filename])
                return (self, nil)
            case .editOvertakenByTrash:
                return (nil, ErrorPolicy.error(for: .awaitingListing))
            case let .trashing(folder):
                guard await areShownInTrash(folder.map { [$0] } ?? [], in: context) else { return (nil, ErrorPolicy.error(for: .awaitingListing)) }
                return await moveToTrash(request, into: folder, in: context)
            case .relocation:
                return await relocate(request, to: destination, in: context)
            case .edit:
                return await modifyContents(request, at: destination.remotePath, in: context)
            case .nothing:
                return (self, nil)
        }
    }

    /// Why an edit cannot go on, checked before anything moves for it.
    private func errorBeforeEditing(_ request: ModificationRequest, in context: ModificationContext) async -> (any Error)? {
        guard request.changesPlace || metadata.status == Status.uploadAwaitingReconciliation.rawValue else { return nil }
        do {
            try context.dbManager.uploads.checkMoveBeforeContentUpload(
                metadata,
                baseVersion: request.baseVersion.contentVersion,
                allowsFirstSyncUpload: !request.failsOnConflict
            )
            return nil
        } catch let error as UploadReconciliationError {
            return uploadReconciliationError(error, options: request.options, domain: context.domain, progress: context.progress)
        } catch {
            return ErrorPolicy.error(for: .changedMeanwhile)
        }
    }

    internal func destination(of request: ModificationRequest, in context: ModificationContext) -> Result<ModificationRequest.Destination, any Error> {
        let parent = request.destinationParent
        let folderPath: String
        switch parent {
            case .rootContainer:
                folderPath = account.davFilesUrl
            case .trashContainer:
                folderPath = account.trashUrl
            default:
                // macOS only names folders it received from here, so the row should exist.
                guard let folder = context.dbManager.directoryMetadata(ocId: parent.rawValue) else {
                    if context.dbManager.isKeptBackFolder(parent.rawValue) {
                        logger.info("Not moving an item into a folder that an ignored pattern keeps on this Mac.", [.item: itemIdentifier, .name: request.target.filename])
                        return .failure(ErrorPolicy.intoKeptBackFolder)
                    }
                    logger.error("Not modifying item, could not find metadata for target parentItemIdentifier \"\(parent.rawValue)\"!", [.item: self])
                    // Reporting the item as missing would make macOS delete it, although only its folder is unknown.
                    return .failure(ErrorPolicy.error(for: .awaitingListing))
                }
                guard !folder.isAtHoldingPath || !request.changesFolder else {
                    logger.info("Not modifying an item whose target folder waits to be placed again by a listing.", [.item: itemIdentifier, .name: request.target.filename])
                    return .failure(ErrorPolicy.error(for: .awaitingListing))
                }
                folderPath = folder.serverUrl + "/" + folder.fileName
        }
        return .success(.init(parent: parent, folderPath: folderPath, name: request.destinationName))
    }

    /// macOS can send a change inside the Trash before it asks for a restore, for example of the folder.
    internal func areShownInTrash(_ places: Set<NSFileProviderItemIdentifier>, in context: ModificationContext) async -> Bool {
        for place in places {
            guard await context.isShownInTrash(place) else {
                logger.info("Not changing an item that is not yet restored on the server, or whose folder is not.", [.item: itemIdentifier, .name: filename])
                return false
            }
        }
        return true
    }
}
