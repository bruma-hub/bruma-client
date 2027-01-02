//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit
import os
import UniformTypeIdentifiers

public extension Item {
    private static let activeFileCreates = OSAllocatedUnfairLock(initialState: [String: Set<NSFileProviderItemIdentifier>]())

    ///
    /// Create a new folder on the server.
    ///
    internal static func createNewFolder(
        itemTemplate: NSFileProviderItem?,
        remotePath: String,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        parentKeepDownloaded: Bool,
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        progress _: Progress,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        // Note: when a parent folder is renamed on another client and an editor has a file open
        // inside it, the editor may recreate the old folder here, producing a server-side duplicate.
        // NSFilePresenter callbacks are only delivered when the writer uses NSFileCoordinator.
        // It is not confirmed whether the File Provider daemon already does this internally when
        // processing didUpdate renames. If it does not, wrapping rename propagation in an
        // NSFileCoordinator coordinated write would notify registered presenters.
        let (_, _, _, createError) = await remoteInterface.createFolder(
            remotePath: remotePath, account: account, options: .init(), taskHandler: { task in
                if let domain, let itemTemplate {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: itemTemplate.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        // A folder already on the server is adopted: returning its identifier makes the system merge both folders.
        if createError.matchesCollisionError {
            logger.info("Folder exists on the server already.", [.url: remotePath])
        } else if createError != .success {
            logger.error(
                """
                Could not create new folder at: \(remotePath),
                    received error: \(createError.errorCode)
                    \(createError.errorDescription)
                """
            )
            return await (nil, createError.fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }

        // Read contents after creation
        let (_, files, _, readError) = await remoteInterface.enumerate(
            remotePath: remotePath,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { task in
                if let domain, let itemTemplate {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: itemTemplate.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard readError == .success else {
            logger.error(
                """
                Could not read new folder at: \(remotePath),
                    received error: \(readError.errorCode)
                    \(readError.errorDescription)
                """
            )
            return await (nil, readError.fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }

        guard var (directory, _, _) = await files.toSendableDirectoryMetadata(account: account, directoryToRead: remotePath) else {
            if createError.matchesCollisionError {
                return await (nil, createError.fileProviderError(handlingCollisionAgainstItemInRemotePath: remotePath, dbManager: dbManager, remoteInterface: remoteInterface, log: log))
            }
            logger.error("Failed to resolve directory metadata on item conversion!")
            return (nil, ErrorPolicy.error(for: .unexpectedReply))
        }

        guard !directory.ocId.isEmpty else {
            logger.error("Refusing to return created folder with empty ocId.", [.url: remotePath])
            return (nil, ErrorPolicy.error(for: .unexpectedReply))
        }

        directory.downloaded = true
        directory.keepDownloaded = parentKeepDownloaded
        // A folder we just created is already fully enumerated from the framework's point of
        // view, so set `visitedDirectory` to keep future change scans covering it.
        directory.visitedDirectory = true
        if itemTemplate == nil {
            guard dbManager.recordFolderCreatedAgain(directory) else { return (nil, ErrorPolicy.error(for: .database)) }
        } else {
            dbManager.addItemMetadata(directory)
        }
        dbManager.forgetReconciledAncestors(of: directory, includingDirectory: true)

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: directory.contentType)

        let fpItem = await Item(
            metadata: directory,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: dbManager.offersTrash(on: remoteInterface),
            log: log
        )

        return (fpItem, nil)
    }

    internal static func createNewFile(
        remotePath: String,
        localPath: String,
        itemTemplate: NSFileProviderItem,
        parentItemRemotePath: String,
        sourceMetadata: SendableItemMetadata?,
        parentKeepDownloaded: Bool,
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        forcedChunkSize: Int?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        conflict: (item: SendableItemMetadata, digest: String, situation: QuestionSituation)? = nil,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        let itemIdentifier = itemTemplate.itemIdentifier
        let admitted = activeFileCreates.withLock {
            $0[account.ncKitAccount, default: []].insert(itemIdentifier).inserted
        }
        guard admitted else {
            return (nil, NSFileProviderError(.serverUnreachable))
        }
        defer {
            activeFileCreates.withLock { creates in
                creates[account.ncKitAccount]?.remove(itemIdentifier)
                if creates[account.ncKitAccount]?.isEmpty == true {
                    creates.removeValue(forKey: account.ncKitAccount)
                }
            }
        }

        let taskHandler: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: itemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }
        let (ocId, etag, date, size, failure, createAttempt) = await upload(
            fileLocatedAt: localPath,
            toRemotePath: remotePath,
            sourceMetadata: sourceMetadata,
            usingRemoteInterface: remoteInterface,
            withAccount: account,
            inChunksSized: forcedChunkSize,
            forItemWithIdentifier: itemIdentifier.rawValue,
            dbManager: dbManager,
            progress: progress,
            creationDate: itemTemplate.creationDate as? Date,
            modificationDate: itemTemplate.contentModificationDate as? Date,
            creatingNewFile: true,
            log: log,
            taskHandler: taskHandler,
            progressHandler: { progress.showBytes(of: $0) }
        )

        guard failure == nil, let ocId, !ocId.isEmpty else {
            let error = failure?.underlyingError ?? .success
            logger.error(
                """
                Could not upload item with filename: \(itemTemplate.filename),
                    received error: \(error.errorCode)
                    \(error.errorDescription)
                    received ocId: \(ocId ?? "empty")
                """
            )

            // Surface the quota refusal in the main app's activity view (per-item entry +
            // per-folder summary with a "Retry all uploads" button).
            if error.isGoingOverQuotaError {
                let relativePath = remotePath.replacingOccurrences(of: account.davFilesUrl, with: "")
                let fileBytes = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? itemTemplate.documentSize??.int64Value
                InsufficientQuotaReporter.reportItem(relativePath: relativePath, fileName: itemTemplate.filename, fileBytes: fileBytes, availableBytes: nil, domainIdentifier: domain?.identifier, appProxy: appProxy, log: log)
                await InsufficientQuotaReporter.reportSummary(domainIdentifier: domain?.identifier, appProxy: appProxy, log: log)
            }

            if case let .destinationCollision(_, metadata) = failure {
                let collision = NSFileProviderError.collision(
                    with: metadata,
                    parentItemIdentifier: itemTemplate.parentItemIdentifier,
                    dbManager: dbManager,
                    remoteInterface: remoteInterface,
                    log: log
                )
                return (nil, collision)
            }
            // A refused login or permission is said as such; the recorded attempt stays for the next one.
            if case .recoveryUnconfirmed = failure, !error.isRefusedLogin, error.errorCode != 403 {
                return (nil, NSFileProviderError(.serverUnreachable))
            }
            if createAttempt != nil, error.isAmbiguousCreateResponse, !error.isCancelledError, !error.isRefusedLogin {
                return (nil, NSFileProviderError(.serverUnreachable))
            }
            // A taken name was reported above. Here a 405 means that something on the way refuses uploads.
            return (nil, error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply))
        }

        // Re-arm the per-domain dedup so a future quota event can surface a fresh summary.
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domain?.identifier)

        logger.info(
            """
            Successfully uploaded item with identifier: \(ocId)
            filename: \(itemTemplate.filename)
            ocId: \(ocId)
            etag: \(etag ?? "")
            date: \(date ?? Date())
            size: \(Int(size ?? -1)),
            account: \(account.ncKitAccount)
            """
        )

        let contentType: String = if itemTemplate.contentType == .aliasFile {
            UTType.aliasFile.identifier
        } else {
            itemTemplate.contentType?.preferredMIMEType ?? ""
        }

        let newMetadata = SendableItemMetadata(
            ocId: ocId,
            account: account.ncKitAccount,
            checksums: createAttempt?.checksum ?? "",
            classFile: "", // Placeholder as not set in original code
            contentType: contentType,
            // Prefer the locally-known dates the system handed us (and which we
            // just sent to the server) over the second-precision values echoed
            // back in the PUT response. Aligning these with what's on disk keeps
            // NSDocument-style editors from seeing the file as "changed by
            // another application" right after they save it.
            creationDate: (itemTemplate.creationDate as? Date) ?? date ?? Date(),
            date: (itemTemplate.contentModificationDate as? Date) ?? date ?? Date(),
            directory: false,
            e2eEncrypted: false, // Default as not set in original code
            etag: etag ?? "",
            fileProviderContentVersion: etag,
            fileId: "", // Placeholder as not set in original code
            fileName: itemTemplate.filename,
            fileNameView: itemTemplate.filename,
            hasPreview: false, // Default as not set in original code
            iconName: "", // Placeholder as not set in original code
            mountType: "", // Placeholder as not set in original code
            ownerId: "", // Placeholder as not set in original code
            ownerDisplayName: "", // Placeholder as not set in original code
            path: "", // Placeholder as not set in original code
            serverUrl: parentItemRemotePath,
            size: size ?? 0,
            status: Status.normal.rawValue,
            downloaded: true,
            uploaded: true,
            keepDownloaded: parentKeepDownloaded,
            // The time of the upload is not known until the server lists it.
            uploadDate: (itemTemplate.contentModificationDate as? Date) ?? date ?? Date(),
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id
        )

        let isEditOfAnotherItem = conflict == nil && (hasFormOfServer(itemIdentifier) || dbManager.itemMetadata(ocId: itemIdentifier.rawValue) != nil)
        // macOS has no contents for a copy.
        let digest = conflict == nil ? createAttempt.flatMap { CreateUploadChecksum.base64Digest(ofHeader: $0.checksum) } : nil
        let edit = isEditOfAnotherItem ? digest.map { (ocId: itemIdentifier.rawValue, digest: $0) } : nil
        guard dbManager.saveCreatedFile(newMetadata, attempt: createAttempt, conflict: conflict, edit: edit) else {
            return (nil, ErrorPolicy.error(for: .database))
        }
        if let digest {
            dbManager.noteSyncedContents(digest, ofItem: newMetadata.ocId)
        }

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)

        let fpItem = await Item(
            metadata: newMetadata,
            parentItemIdentifier: itemTemplate.parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: dbManager.offersTrash(on: remoteInterface),
            log: log
        )

        return (fpItem, nil)
    }

    /// The server's item at a path where the database knows one, or `nil`. Only a known one costs a request.
    static func synchronizedItem(
        at remotePath: String,
        parentItemMetadata: SendableItemMetadata?,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager
    ) async -> Result<SendableItemMetadata?, NKError> {
        guard let known = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: remotePath), !known.deleted, known.isOnServer else {
            return .success(nil)
        }
        return await remoteInterface.uploadDestination(at: remotePath, account: account, sourceMetadata: parentItemMetadata, taskHandler: { _ in }).map { $0?.metadata }
    }

    static func create(
        basedOn itemTemplate: NSFileProviderItem,
        fields _: NSFileProviderItemFields = NSFileProviderItemFields(),
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request _: NSFileProviderRequest = NSFileProviderRequest(),
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        ignoredFiles: IgnoredFilesMatcher? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        let tempId = itemTemplate.itemIdentifier.rawValue

        let parentItemIdentifier = itemTemplate.parentItemIdentifier
        let isLink = itemTemplate.contentType == .symbolicLink
        // The server does not have the item, so there is nothing to trash. macOS keeps it on this Mac, and offers it again when it is taken out.
        guard parentItemIdentifier != .trashContainer else {
            if let answer = answerInTrashWithoutContents(to: itemTemplate, contents: url, options: options) { return answer }
            logger.info("Not uploading a new item in the Trash.", [.item: tempId, .name: itemTemplate.filename])
            return (nil, NSFileProviderError(.excludedFromSync))
        }
        let parentItemMetadata: SendableItemMetadata?
        var parentItemRemotePath: String
        var parentItemRelativePath: String
        // Inherit the parent's "Always keep downloaded" flag so a newly-created
        // descendant displays the same Finder overlay decoration and exposes the
        // same context-menu actions as the siblings the recursive enable in
        // `Item.set(keepDownloaded:domain:)` already pinned. Checking only the
        // immediate parent is sufficient because that recursive enable sets the
        // flag on every then-known descendant of the pinned ancestor.
        let parentKeepDownloaded: Bool
        var parentIsParked = false

        if parentItemIdentifier == .rootContainer {
            parentItemMetadata = nil
            // Mirrors the lookup `Item.rootContainer(...)` uses to merge persisted
            // per-item toggles onto the synthesised root metadata: the root
            // container can itself be pinned.
            parentKeepDownloaded = dbManager
                .itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)?
                .keepDownloaded ?? false
            parentItemRemotePath = account.davFilesUrl
            parentItemRelativePath = ""
        } else {
            // The folder can have another place on the server than macOS knows.
            do {
                // `noSuchItem` makes macOS create the folder again before the file.
                try await requireRecorded(
                    parentItemIdentifier,
                    includingDeleted: true,
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    progress: progress,
                    log: log
                )
            } catch {
                logger.error("Not creating the item because its folder could not be looked up.", [.item: tempId, .error: error])
                return (nil, error)
            }
            guard let parentMetadata = dbManager.directoryMetadata(ocId: parentItemIdentifier.rawValue) else {
                return (nil, ErrorPolicy.error(for: .database))
            }

            parentItemMetadata = parentMetadata
            parentIsParked = parentMetadata.isAtHoldingPath
            parentKeepDownloaded = parentMetadata.keepDownloaded
            parentItemRemotePath = parentMetadata.remotePath()
            if parentMetadata.isTrashed, let answer = answerInTrashWithoutContents(to: itemTemplate, contents: url, options: options) { return answer }
            // macOS offers these again when the app asks for them, and nothing is wrong with them. An offered item that may be on the server can be there without contents here.
            if parentMetadata.isTrashed,
               isLink || !options.contains(.mayAlreadyExist) && (itemTemplate.isBundleOrPackage || ignoredFiles?.isExcluded("/" + itemTemplate.filename) == true)
            {
                logger.info("Leaving a link, package or ignored item in a trashed folder on this Mac.", [.item: tempId, .name: itemTemplate.filename])
                return (nil, NSFileProviderError(.excludedFromSync))
            }
            guard let relativePath = account.filesRootRelativePath(for: parentItemRemotePath, sourceMetadata: parentMetadata) else {
                logger.error("Not creating an item outside the current account files root.", [.item: tempId, .url: parentItemRemotePath])
                let isFile = itemTemplate.contentType?.conforms(to: .directory) == false
                return (nil, ErrorPolicy.error(for: parentMetadata.isTrashed && isFile ? .newFileInTrashedFolder : .awaitingListing))
            }
            parentItemRelativePath = "/" + relativePath
        }

        let itemTemplateIsFolder = itemTemplate.contentType?.conforms(to: .directory) ?? false
        let relativePath = parentItemRelativePath + "/" + itemTemplate.filename
        let isOnIgnoreList = ignoredFiles?.isExcluded(relativePath) ?? false
        let refusalInParkedFolder = { () -> (Item?, Error?) in
            logger.info("Not creating an item in a folder that waits to be placed again by a listing.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
            return (nil, ErrorPolicy.error(for: .awaitingListing))
        }

        func reportExclusion(_ reason: ItemExclusionReporter.Reason) {
            // The path of a parked folder is not the one the user knows.
            guard let domain, !parentIsParked else { return }
            ItemExclusionReporter.report(relativePath: relativePath, fileName: itemTemplate.filename, reason: reason, domainIdentifier: domain.identifier, appProxy: appProxy, log: log)
        }

        // Excluded now, they would stay unreported, because macOS does not offer them again when the folder is placed.
        guard !parentIsParked || !(isLink || itemTemplate.isBundleOrPackage) else { return refusalInParkedFolder() }

        // Before the server is asked for an item to match: a link never is the server's item.
        guard !isLink else {
            logger.info("Not uploading a symbolic link.", [.item: tempId, .name: itemTemplate.filename])
            reportExclusion(isOnIgnoreList ? .ignored : .symbolicLink)
            return (nil, NSFileProviderError(.excludedFromSync))
        }

        if options.contains(.mayAlreadyExist) {
            guard !parentIsParked else { return refusalInParkedFolder() }
            guard itemTemplate.contentType != nil || url != nil else {
                // It can be a folder with contents. macOS deletes what gets no item, and replaces it when it gets a file.
                logger.error("Not matching an offered item of unknown type.", [.item: tempId, .name: itemTemplate.filename])
                return (nil, ErrorPolicy.error(for: .missingContents))
            }
            let hasNoContents = url == nil && !itemTemplateIsFolder
            let readStartedAt = Date()
            switch await remoteInterface.uploadDestination(at: parentItemRemotePath + "/" + itemTemplate.filename, account: account, sourceMetadata: parentItemMetadata, taskHandler: { _ in }) {
                case let .failure(error):
                    return (nil, error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply))
                case let .success(existing?) where existing.metadata.directory == itemTemplateIsFolder:
                    return await adopt(
                        existing,
                        readStartedAt: readStartedAt,
                        for: itemTemplate,
                        contents: url,
                        domain: domain,
                        account: account,
                        remoteInterface: remoteInterface,
                        progress: progress,
                        dbManager: dbManager,
                        appProxy: appProxy,
                        log: log
                    )
                case .success where hasNoContents:
                    // Without an item macOS removes the file, whose contents were only on the server.
                    logger.info("The server does not have an offered file without contents.", [.item: tempId, .name: itemTemplate.filename])
                    return (nil, nil)
                case .success:
                    break
            }
        }

        // Bundles and packages (`.app`, `.key`, `.pages`, `.fcpbundle`, …) are folders that the
        // system presents as atomic files. WebDAV cannot represent the full bundle layout
        // (symlinks, resource forks, permissions). Until a transport for them exists, refuse bundles at the file provider
        // boundary, route them through the existing `createIgnored` path (which returns
        // `NSFileProviderError(.excludedFromSync)`), and tell the user via the activity view.
        // A package on the ignore list is excluded here too, and reported as ignored.

        if itemTemplate.isBundleOrPackage {
            logger.info("Refusing to sync bundle or package because this is not supported.", [.name: itemTemplate.filename])
            reportExclusion(isOnIgnoreList ? .ignored : .bundle)
            if isOnIgnoreList {
                dbManager.noteKeptBack(relativePath, ignoredFiles: ignoredFiles, offeredWithDate: itemTemplate.contentModificationDate ?? nil)
                if itemTemplateIsFolder { dbManager.noteKeptBackFolder(tempId) }
            }

            return await Item.createIgnored(basedOn: itemTemplate, parentItemRemotePath: parentItemRemotePath, contents: url, account: account, remoteInterface: remoteInterface, progress: progress, dbManager: dbManager, log: log)
        }

        guard !isLockFileName(itemTemplate.filename) || itemTemplateIsFolder else {
            guard !parentIsParked else {
                return refusalInParkedFolder()
            }

            return await Item.createLockFile(
                basedOn: itemTemplate,
                parentItemIdentifier: parentItemIdentifier,
                parentItemRemotePath: parentItemRemotePath,
                progress: progress,
                domain: domain,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: log
            )
        }

        // A pattern does not keep back what takes the place of an item the server had.
        var isExcluded = ignoredFiles?.keepsBack(relativePath, in: dbManager) ?? false
        if isOnIgnoreList, !parentIsParked {
            // The ignore list only keeps new items from being uploaded. What the server already has at this path is synchronized.
            let remotePath = parentItemRemotePath + "/" + itemTemplate.filename
            switch await synchronizedItem(at: remotePath, parentItemMetadata: parentItemMetadata, account: account, remoteInterface: remoteInterface, dbManager: dbManager) {
                case .success(nil):
                    break
                case let .success(existing?) where existing.directory && itemTemplateIsFolder:
                    isExcluded = false
                case let .success(existing?):
                    logger.info("The server already has another item at the path of an ignored one.", [.item: tempId, .url: remotePath])
                    // An app can be saving, and delete the server's file next.
                    dbManager.noteKeptBack(relativePath, ignoredFiles: ignoredFiles)
                    return (nil, NSFileProviderError.collision(with: existing, parentItemIdentifier: parentItemIdentifier, dbManager: dbManager, remoteInterface: remoteInterface, log: log))
                case let .failure(error):
                    return (nil, error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply))
            }
        }

        guard !isExcluded else {
            reportExclusion(.ignored)
            dbManager.noteKeptBack(relativePath, ignoredFiles: ignoredFiles, offeredWithDate: itemTemplate.contentModificationDate ?? nil)
            if itemTemplateIsFolder { dbManager.noteKeptBackFolder(tempId) }

            return await Item.createIgnored(
                basedOn: itemTemplate,
                parentItemRemotePath: parentItemRemotePath,
                contents: url,
                account: account,
                remoteInterface: remoteInterface,
                progress: progress,
                dbManager: dbManager,
                log: log
            )
        }

        guard !parentIsParked else {
            return refusalInParkedFolder()
        }

        let fileNameLocalPath = url?.path ?? ""
        let newServerUrlFileName = parentItemRemotePath + "/" + itemTemplate.filename

        logger.debug(
            """
            About to upload item with identifier: \(tempId)
            of type: \(itemTemplate.contentType?.identifier ?? "UNKNOWN")
            (is folder: \(itemTemplateIsFolder ? "yes" : "no")
            and filename: \(itemTemplate.filename)
            to server url: \(newServerUrlFileName)
            with contents located at: \(fileNameLocalPath)
            """
        )

        guard !itemTemplateIsFolder else {
            // Bundles and packages are filtered out earlier in this function and routed through
            // `Item.createIgnored` (see the bundle-exclusion check above). Anything that still
            // arrives here as a folder is a regular directory.
            return await Self.createNewFolder(
                itemTemplate: itemTemplate,
                remotePath: newServerUrlFileName,
                parentItemIdentifier: parentItemIdentifier,
                parentKeepDownloaded: parentKeepDownloaded,
                domain: domain,
                account: account,
                remoteInterface: remoteInterface,
                progress: progress,
                dbManager: dbManager,
                log: log
            )
        }

        return await Self.createNewFile(
            remotePath: newServerUrlFileName,
            localPath: fileNameLocalPath,
            itemTemplate: itemTemplate,
            parentItemRemotePath: parentItemRemotePath,
            sourceMetadata: parentItemMetadata,
            parentKeepDownloaded: parentKeepDownloaded,
            domain: domain,
            account: account,
            remoteInterface: remoteInterface,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy,
            log: log
        )
    }
}
