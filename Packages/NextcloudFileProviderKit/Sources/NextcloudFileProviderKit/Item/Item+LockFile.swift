//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudCapabilitiesKit
import NextcloudKit

extension ItemMetadata {
    /// Lock files stay on this Mac. A file the server has is an ordinary one, whatever its name.
    var isLockFile: Bool {
        isLockFileOfLocalOrigin || (!isOnServer && (classFile == "lock" || isLockFileName(fileName)))
    }
}

extension Item {
    ///
    /// Whether the server can lock files. Throws when it did not say.
    ///
    private static func serverSupportsLocking(account: Account, remoteInterface: RemoteInterface, logger: FileProviderLogger) async throws -> Bool {
        let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account)

        guard error == .success, let capabilities else {
            logger.error("Could not read whether the server can lock files.", [.error: error])
            throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }

        guard capabilities.files?.locking != nil else {
            logger.info("The server cannot lock files.")
            return false
        }

        return true
    }

    ///
    /// Create a lock file in the local file provider extension database which is not synchronized to the server, if the server supports file locking.
    /// The lock file itself is not uploaded and no error is reported intentionally.
    ///
    /// - Parameters:
    ///     - basedOn: Passed through as received from the file provider framework.
    ///     - parentItemIdentifier: Passed through as received from the file provider framework.
    ///     - parentItemRemotePath: Passed through as received from the file provider framework.
    ///     - progress: Passed through as received from the file provider framework.
    ///     - domain: File provider domain with which the background network task should be associated with.
    ///     - account: The Nextcloud account to use for interaction with the server.
    ///     - remoteInterface: The server API abstraction to use for calls.
    ///     - dbManager: The database manager to use for managing metadata.
    ///
    /// - Returns: Either the created `item` or an `error` but not both. In either case the other value is `nil`. To be passed to the completion handler provided by the file provider framework.
    ///
    static func createLockFile(
        basedOn itemTemplate: NSFileProviderItem,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        parentItemRemotePath: String,
        progress: Progress,
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        progress.totalUnitCount = 1

        do {
            guard try await serverSupportsLocking(account: account, remoteInterface: remoteInterface, logger: logger) else {
                logger.debug("Excluding lock file from synchronizing due to lack of server-side locking capability.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
                return (nil, NSFileProviderError(.excludedFromSync))
            }
        } catch {
            // Only a server which says that it cannot lock has the file excluded.
            return (nil, error)
        }

        logger.info("Item to create is a lock file. Will attempt to lock the associated file on the server.", [.name: itemTemplate.filename])

        guard let targetFileName = lockFileTargetName(forLockFileName: itemTemplate.filename, parentServerUrl: parentItemRemotePath, dbManager: dbManager),
              let document = dbManager.itemMetadata(rawServerUrl: parentItemRemotePath, rawFileName: targetFileName)
        else {
            logger.error("Will not lock the target file because it could not be determined based on the lock file name.", [.name: itemTemplate.filename])
            return (nil, NSFileProviderError(.excludedFromSync))
        }

        logger.debug("Derived target file name for lock file.", [.name: targetFileName])
        await dbManager.lockRequestTurns.begin(document.ocId)
        defer { dbManager.lockRequestTurns.end(document.ocId) }
        let targetFileRemotePath = parentItemRemotePath + "/" + targetFileName

        // Asked now, because the person can have locked the file on another device. A lock of this Mac would replace that one.
        let destination = await remoteInterface.uploadDestination(at: targetFileRemotePath, account: account, taskHandler: { _ in })
        let currentItem = try? destination.get()?.metadata

        if let currentItem, currentItem.isUserLocked(by: account.id),
           !dbManager.lockFileHoldsPersonsLock(ofDocument: currentItem.ocId, takenAt: currentItem.lockTime)
        {
            logger.info("Not locking a file which the person locked, so that closing it does not unlock it.", [.name: targetFileName])
            do {
                try dbManager.replaceLock(of: currentItem.ocId, with: currentItem)
            } catch {
                logger.error("Could not store the lock of the document.", [.name: targetFileName, .error: error])
            }
            if let domain {
                FileProviderChangeNotificationInterface(domain: domain, log: log).notifyChange()
            }
            return (nil, NSFileProviderError(.excludedFromSync))
        }

        var metadata = SendableItemMetadata(
            ocId: itemTemplate.itemIdentifier.rawValue,
            account: account.ncKitAccount,
            classFile: "lock", // Indicates this metadata is for a locked file
            contentType: itemTemplate.contentType?.preferredMIMEType ?? "",
            creationDate: itemTemplate.creationDate as? Date ?? Date(),
            date: Date(),
            directory: false,
            e2eEncrypted: false,
            etag: "",
            fileId: document.ocId, // See `lockedDocumentIdentifier`
            fileName: itemTemplate.filename,
            fileNameView: itemTemplate.filename,
            hasPreview: false,
            iconName: "lockIcon", // Custom icon for locked items
            isLockfileOfLocalOrigin: true,
            mountType: "",
            ownerId: account.id,
            ownerDisplayName: "",
            path: parentItemRemotePath + "/" + targetFileName,
            serverUrl: parentItemRemotePath,
            size: 0,
            status: Status.normal.rawValue,
            downloaded: true,
            uploaded: false,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id
        )

        dbManager.addItemMetadata(metadata)
        // Without its row the deletion of the lock file would not release the lock.
        guard let stored = dbManager.itemMetadata(ocId: metadata.ocId), !stored.deleted, stored.lockedDocumentIdentifier == document.ocId, !stored.awaitsUnlock else {
            logger.error("Not locking a document because its lock file could not be stored.", [.name: itemTemplate.filename])
            return (nil, ErrorPolicy.error(for: .database))
        }
        var errorToReturn: Error?

        if let currentItem {
            dbManager.ownLocks.willLock(currentItem.ocId, version: currentItem.etag)
        }

        do {
            // Without knowing whose lock is there, none is requested.
            _ = try destination.get()
            let lock = try await remoteInterface.lockUnlockFile(serverUrlFileName: targetFileRemotePath, type: .token, shouldLock: true, account: account, options: .init(), taskHandler: { task in
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: itemTemplate.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            })

            // The server can accept a lock without telling its token.
            metadata.lockToken = lock?.token ?? ""
            metadata.lockTime = lock?.time
            // Only a server without lock types gives a lock file a person's lock. Elsewhere such an answer is the lock the person has.
            if await !NKCapabilities.shared.getCapabilities(for: account.ncKitAccount).filesLockTypes {
                metadata.lockOwnerType = lock?.ownerType.rawValue
            }
            dbManager.addItemMetadata(metadata)

            if let lock {
                logger.info("Locked file and received lock, will update target item.", [.name: targetFileName, .lock: lock])

                let lockedItem = try? await remoteInterface.uploadDestination(at: targetFileRemotePath, account: account, taskHandler: { _ in }).get()?.metadata
                do {
                    if try !dbManager.applyLock(lock, rawServerUrl: parentItemRemotePath, rawFileName: targetFileName, lockedItem: lockedItem) {
                        logger.error("The target item of the acquired lock is not stored.", [.lock: lock])
                    }
                } catch {
                    // Without this lock file in macOS nothing would release the lock.
                    logger.error("Could not store the acquired lock on its document.", [.name: targetFileName, .error: error])
                }
                if let domain {
                    FileProviderChangeNotificationInterface(domain: domain, log: log).notifyChange()
                }
            } else {
                logger.info("Locked file but did not receive lock information.", [.name: targetFileName])
            }
        } catch {
            if let currentItem {
                dbManager.ownLocks.forget(currentItem.ocId)
            }
            logger.error("Failed to lock file \"\(targetFileName)\" which has lock file \"\(itemTemplate.filename)\".", [.error: error])

            if let nkError = error as? NKError {
                // Attempt to map a possible NKError to an NSFileProviderError.
                errorToReturn = nkError.errorKeepingItem
            } else {
                // Return the error as it is.
                errorToReturn = error
            }
        }

        progress.completedUnitCount = 1

        return await (
            Item(
                metadata: metadata,
                parentItemIdentifier: parentItemIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                displayFileActions: false,
                remoteSupportsTrash: dbManager.offersTrash(on: remoteInterface),
                log: log
            ),
            errorToReturn
        )
    }

    func modifyLockFile(
        itemTarget: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion = NSFileProviderItemVersion(),
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest = NSFileProviderRequest(),
        ignoredFiles: IgnoredFilesMatcher? = nil,
        domain: NSFileProviderDomain? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress = .init(),
        dbManager: FilesDatabaseManager
    ) async -> (Item?, Error?) {
        logger.info("System requested modification of lock file. Marking as complete without syncing to server.", [.name: filename])

        if isLockFileName(filename) == false {
            logger.fault("Should not handle non-lock files here.", [.name: filename])
        }

        // macOS keeps the file in the Trash of this Mac and then deletes the item, which releases the document.
        if metadata.isLockFileOfLocalOrigin, changedFields.contains(.parentItemIdentifier), itemTarget.parentItemIdentifier == .trashContainer {
            return (nil, NSFileProviderError(.excludedFromSync))
        }

        guard let modifiedItem = await modifyUnuploaded(
            itemTarget: itemTarget,
            baseVersion: baseVersion,
            changedFields: changedFields,
            contents: newContents,
            options: options,
            request: request,
            ignoredFiles: ignoredFiles,
            domain: domain,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager
        ) else {
            logger.info("Cannot modify lock file because received a nil modified item.", [.name: filename])
            return (nil, ErrorPolicy.error(for: .awaitingListing))
        }

        if !isLockFileName(modifiedItem.filename) {
            logger.info("After modification, lock file: \(filename) is no longer a lock file (it is now named: \(modifiedItem.filename)) Will proceed with creating item on server (if possible).")

            // macOS gets another item for the new file and never deletes the lock file.
            if metadata.isLockFileOfLocalOrigin {
                let changeNotifier = domain.map { FileProviderChangeNotificationInterface(domain: $0, log: logger.log) }
                if let error = await deleteLockFile(domain: domain, dbManager: dbManager, changeNotifier: changeNotifier, keepsRow: true) {
                    return (nil, error)
                }
            }

            let created = await modifiedItem.createUnuploaded(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            )
            if metadata.isLockFileOfLocalOrigin, created.1 == nil {
                dbManager.deleteItemMetadata(ocId: metadata.ocId)
            }
            return created
        }

        return (modifiedItem, nil)
    }

    /// The document to unlock, or `nil` if this Mac has none any more. Throws when that cannot be said now.
    private func documentToUnlock(dbManager: FilesDatabaseManager) throws -> SendableItemMetadata? {
        let document: SendableItemMetadata?

        if let identifier = metadata.lockedDocumentIdentifier {
            guard let stored = dbManager.itemMetadatas(ocIds: [identifier]) else {
                throw ErrorPolicy.error(for: .database)
            }
            document = stored[identifier]
        } else {
            // A row can name only a path, whose folder can have another name by now.
            let recordedName = (metadata.path as NSString).lastPathComponent
            let name = recordedName.isEmpty
                ? lockFileTargetName(forLockFileName: metadata.fileName, parentServerUrl: metadata.serverUrl, dbManager: dbManager)
                : recordedName
            document = name.flatMap { dbManager.itemMetadata(rawServerUrl: metadata.serverUrl, rawFileName: $0) }
        }

        guard let document else { return nil }

        // The server has no path for it until a listing has placed it, or it is restored.
        guard !document.isAtHoldingPath, document.deleted || !document.isTrashed else {
            throw ErrorPolicy.error(for: .awaitingListing)
        }

        return document.deleted ? nil : document
    }

    /// On a server without lock types this lock file got a person's lock, which only its time tells from one the person put there.
    private func gotPersonsLock(_ document: SendableItemMetadata) -> Bool {
        metadata.lockOwnerType == NKLockType.user.rawValue && metadata.lockTime != nil && document.lockTime == metadata.lockTime
    }

    /// Whether the server lists the lock this lock file got. Another device of the same user can have taken a new one. If it took it while ours was held, the server only extended ours, and both share it.
    private func isOwnLock(on document: SendableItemMetadata) -> Bool {
        document.lock
            && (document.lockOwnerType == NKLockType.token.rawValue || gotPersonsLock(document))
            && document.lockOwner == account.id
            && (metadata.lockTime == nil || document.lockTime == metadata.lockTime)
    }

    /// The row of the lock file is kept until its document is unlocked, because macOS repeats a deletion that failed.
    ///
    /// - Parameter keepsRow: Only release the document. The row then says so, and a search never reports the file as deleted.
    func deleteLockFile(domain: NSFileProviderDomain? = nil, dbManager: FilesDatabaseManager, changeNotifier: (any ChangeNotificationInterface)?, keepsRow: Bool = false) async -> Error? {
        func deleteRow() {
            if !keepsRow {
                dbManager.deleteItemMetadata(ocId: metadata.ocId)
            }
        }
        let turn = metadata.lockedDocumentIdentifier ?? metadata.ocId
        await dbManager.lockRequestTurns.begin(turn)
        defer { dbManager.lockRequestTurns.end(turn) }

        let attempt: FilesDatabaseManager.UnlockAttempt
        let document: SendableItemMetadata

        do {
            attempt = try dbManager.beginUnlock(lockFile: metadata.ocId, keepsRow: keepsRow)
        } catch {
            logger.error("Could not record that the lock file is gone.", [.name: metadata.fileName, .error: error])
            return ErrorPolicy.error(for: .database)
        }

        guard attempt != .notNeeded else {
            logger.info("Another lock file still needs the lock of the document.", [.name: metadata.fileName])
            return nil
        }

        do {
            guard try await Self.serverSupportsLocking(account: account, remoteInterface: remoteInterface, logger: logger) else {
                deleteRow()
                return nil
            }

            guard let locked = try documentToUnlock(dbManager: dbManager) else {
                logger.info("There is no document to unlock for this lock file.", [.name: metadata.fileName])
                deleteRow()
                return nil
            }

            document = locked
        } catch {
            logger.error("Could not find out which document to unlock.", [.name: metadata.fileName, .error: error])
            return error
        }

        // Since the last listing the person can have locked the file, and a lock can have ended and somebody else have locked it. The server lets the owner of a file release every lock.
        switch await remoteInterface.uploadDestination(at: document.remotePath(), account: account, taskHandler: { _ in }) {
            case let .failure(error):
                logger.error("Could not read the lock of the document.", [.name: document.fileName, .error: error])
                return error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
            case let .success(current):
                guard let listed = current?.metadata, listed.ocId == document.ocId else {
                    return ErrorPolicy.error(for: .awaitingListing)
                }

                let isPersons = listed.isUserLocked(by: account.id) && !gotPersonsLock(listed)

                // Also a lock somebody else took since ours ended, which the server would let a file's owner release.
                let isOthers = listed.lockOwner.map { !$0.isEmpty && $0 != account.id } ?? false

                // UNLOCK goes to the lock of this Mac, or on the first attempt to another one a program of the person holds.
                if !listed.lock || isOthers || isPersons || (attempt == .repeated && !isOwnLock(on: listed)) {
                    logger.info("Keeping a lock on the document which this lock file did not get.", [.name: document.fileName])
                    do {
                        try dbManager.replaceLock(of: document.ocId, with: listed)
                    } catch {
                        return ErrorPolicy.error(for: .database)
                    }
                    deleteRow()
                    changeNotifier?.notifyChange()
                    return nil
                }
        }

        do {
            let lock = try await remoteInterface.lockUnlockFile(
                serverUrlFileName: document.remotePath(),
                type: .token,
                shouldLock: false,
                account: account,
                options: .init(),
                taskHandler: { task in
                    if let domain {
                        NSFileProviderManager(for: domain)?.register(
                            task,
                            forItemWithIdentifier: self.itemIdentifier,
                            completionHandler: { _ in }
                        )
                    }
                }
            )

            if let lock {
                logger.info("Unlocked file and received lock.", [.name: document.fileName, .lock: lock])
            } else {
                logger.info("Unlocked file but did not receive lock information.", [.name: document.fileName])
            }
        } catch let error as NKError where error.isPreconditionFailedError {
            // files_lock returns 412 when UNLOCK finds no server-side lock. The requested state is
            // therefore already reached, so finish the local cleanup instead of reporting a sync error.
            logger.info("Server reported that the file is already unlocked.", [.name: document.fileName])
        } catch {
            logger.error("Could not unlock item.", [.name: document.fileName, .error: error])
            return (error as? NKError)?.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }

        logger.info("Removing lock from locally stored target item.", [.name: document.fileName])
        deleteRow()

        do {
            if try dbManager.clearLock(rawServerUrl: document.serverUrl, rawFileName: document.fileName) {
                changeNotifier?.notifyChange()
            } else {
                logger.error("Failed to find target item for released lock.", [.name: document.fileName])
            }
        } catch {
            logger.error("Could not remove lock from locally stored target item.", [.name: document.fileName, .error: error])
        }

        return nil
    }
}
