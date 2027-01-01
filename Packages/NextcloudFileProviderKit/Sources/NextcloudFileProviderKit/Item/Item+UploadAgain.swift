//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

/// An edit of a file that somebody deleted on the server, alone or with its folder. It waits for the user, who can have it uploaded as a new file.
extension Item {
    // MARK: - Asking

    ///
    /// The answer to an edit that could not be uploaded: that it waits for the user, if the server confirmed that the file is gone.
    ///
    /// - Parameter failure: What macOS is told otherwise, and repeats.
    ///
    func answerUnlessDeletedOnServer(_ failure: any Error, _ request: ModificationRequest, in context: ModificationContext) async -> any Error {
        guard Self.canMeanDeletion(failure), request.changesContents, request.contents != nil, !request.concernsFolder, !request.targetIsInTrash, !context.isCancelled,
              let row = context.dbManager.itemMetadata(ocId: metadata.ocId), !row.deleted, !row.isTrashed, !row.isAtHoldingPath, !row.isLockFile,
              case let .success(destination) = destination(of: request, in: context),
              // While the user allows the upload, macOS repeats it.
              (try? context.dbManager.mayUploadAgain(metadata.ocId)) == false
        else { return failure }
        let copy = row.uploadRecovery?.conflictCopyReceipt
        // Nothing can tell where such a copy is.
        guard !row.mayHaveCreatedConflictCopy || copy?.ocId != nil else { return failure }

        let finding = await findOnServer(row, destination: destination, in: context)
        switch finding {
            case .there, .available, .unknown:
                return failure
            case .replaced:
                // The next listing gives an edit that has no file a name of its own.
                if copy != nil, context.dbManager.uploads.forgetConfirmedCopyWhileModifying(row) {
                    signalUploadReconciliation(for: context.domain)
                }
                return failure
            case let .deleted(what):
                guard keepUntilAnswered(row, in: context.dbManager) else { return ErrorPolicy.error(for: .database) }
                logger.info("Asking what to do with an edit whose file was deleted on the server.", [.item: itemIdentifier, .name: filename])
                return ErrorPolicy.error(for: .deletedOnServer(what))
        }
    }

    /// The same for an edit that is about to be uploaded beside the server's version.
    func requireOnServer(for target: NSFileProviderItem, in context: ModificationContext) async throws {
        let destination = ModificationRequest.Destination(parent: parentItemIdentifier, folderPath: metadata.serverUrl, name: metadata.fileName)
        guard target.parentItemIdentifier != .trashContainer, case let .deleted(what) = await findOnServer(metadata, destination: destination, in: context) else { return }
        guard keepUntilAnswered(metadata, in: context.dbManager) else { throw ErrorPolicy.error(for: .database) }
        throw ErrorPolicy.error(for: .deletedOnServer(what))
    }

    /// No listing can have a file the server never had, so it waits as the new file it is.
    private func keepUntilAnswered(_ row: SendableItemMetadata, in dbManager: FilesDatabaseManager) -> Bool {
        row.isNeverUploaded
            ? dbManager.uploads.becomeNewFileWhileModifying(row, in: row.serverUrl, named: row.fileName) != nil
            : dbManager.uploads.waitForListingWhileModifying(row)
    }

    /// macOS repeats after these errors, and nobody knows why the change failed.
    private static func canMeanDeletion(_ failure: any Error) -> Bool {
        ErrorPolicy.answer(with: failure, to: .init(kind: .modify, item: .rootContainer)) == .failed(.temporary)
    }

    private func findOnServer(_ row: SendableItemMetadata, destination: ModificationRequest.Destination, in context: ModificationContext) async -> ServerFinding {
        let look = ServerLook(account: account, remoteInterface: remoteInterface, dbManager: context.dbManager, progress: context.progress, log: logger.log)
        if let copy = row.uploadRecovery?.conflictCopyReceipt?.ocId {
            return await look.find(copy, at: row.remotePath(), destination: destination)
        }
        // The row of a file that was ignored has its local identifier as the file ID, too.
        return await look.find(row.ocId, fileId: row.isOnServer ? row.fileId : "", at: row.remotePath(), destination: destination)
    }

    // MARK: - Uploading again

    ///
    /// Upload an edit as a new file, if the user allowed that for exactly these contents. A file the server never had needs that only while its folder is missing.
    ///
    /// Every step can be repeated: a folder or file an interrupted attempt created is found again.
    ///
    /// - Returns: Nil if neither holds, or the server has the file again. The edit is uploaded the usual way then.
    ///
    func uploadAgainIfAllowed(_ request: ModificationRequest, in context: ModificationContext) async -> (Item?, Error?)? {
        let dbManager = context.dbManager
        do {
            guard request.changesContents, let contents = request.contents else { return nil }
            if !request.targetIsInTrash, let kept = try await copyOfInterruptedAttempt(with: contents, in: context) { return (kept, nil) }
            let isAllowed = try dbManager.mayUploadAgain(itemIdentifier.rawValue)
            guard isAllowed || (metadata.waitsAsNewFile && !request.targetIsInTrash) else { return nil }
            guard var row = dbManager.itemMetadata(ocId: metadata.ocId) else { throw ErrorPolicy.error(for: .database) }
            let place = destination(of: request, in: context)
            // Moved to a folder that is not known yet, it is uploaded where it is, and macOS then moves it.
            if !isAllowed, case .failure = place { return nil }
            let destination = try place.get()

            if row.mayHaveCreatedConflictCopy {
                row = try await copy(with: row).settlingInterruptedUpload(of: contents, progress: context.progress, dbManager: dbManager)
                if row.uploadRecovery?.conflictCopyReceipt != nil {
                    // What the user allowed is done. If somebody deleted the file since, that is another question.
                    try dbManager.endPermission(ofItem: itemIdentifier.rawValue)
                    return await copy(with: row).modifyContents(request, at: row.remotePath(), in: context)
                }
            }
            switch await findOnServer(row, destination: destination, in: context) {
                case .unknown:
                    throw Self.uploadVerificationRetryError(progress: context.progress)
                case .there where !isAllowed:
                    return nil
                case .there:
                    let becameNewFile = row.isPendingConflictCopy
                    if becameNewFile {
                        // As one it would be a second file beside the one that is back.
                        try await takeOverFolder(ofItemBackAt: destination, in: context)
                        guard let current = dbManager.itemMetadata(ocId: metadata.ocId), dbManager.uploads.waitForListingWhileModifying(current) else {
                            throw ErrorPolicy.error(for: .database)
                        }
                    }
                    try dbManager.endPermission(ofItem: itemIdentifier.rawValue)
                    signalUploadReconciliation(for: context.domain)
                    if becameNewFile { throw Self.uploadVerificationRetryError(progress: context.progress) }
                    return nil
                case .replaced where !isAllowed:
                    // The next listing gives it a name of its own. A copy sent here would be a second one after that.
                    if row.isPendingConflictCopy { return nil }
                    guard keepUntilAnswered(row, in: dbManager) else { throw ErrorPolicy.error(for: .database) }
                    signalUploadReconciliation(for: context.domain)
                    throw Self.uploadVerificationRetryError(progress: context.progress)
                case .replaced:
                    return try await (keepBesideReplacement(contents, row: row, at: destination, request, in: context), nil)
                case let .deleted(what) where !isAllowed:
                    guard keepUntilAnswered(row, in: dbManager) else { throw ErrorPolicy.error(for: .database) }
                    throw ErrorPolicy.error(for: .deletedOnServer(what))
                case .deleted, .available:
                    break
            }

            let folder = try await FolderCreation(account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: context.progress, log: logger.log)
                .folder(destination.parent, at: destination.folderPath, createsMissing: isAllowed)
            // Creating the folder changed the row, and nothing else can meanwhile.
            guard let moved = dbManager.itemMetadata(ocId: metadata.ocId),
                  let new = dbManager.uploads.becomeNewFileWhileModifying(moved, in: destination.folderPath, named: destination.name) else {
                throw ErrorPolicy.error(for: .changedMeanwhile)
            }
            let item = Item(
                metadata: new, parentItemIdentifier: folder, account: account, remoteInterface: remoteInterface, dbManager: dbManager,
                displayFileActions: displayFileActions, remoteSupportsTrash: remoteSupportsTrash, log: logger.log
            )
            logger.info("Uploading an edit as a new file.", [.item: itemIdentifier, .name: destination.name])
            defer { signalUploadReconciliation(for: context.domain) }
            return await item.modifyContents(request, at: new.remotePath(), in: context)
        } catch {
            logger.error("Could not upload an edit again.", [.item: itemIdentifier, .name: filename, .error: error])
            return (nil, error)
        }
    }

    /// No listing replaces the folder an attempt created, because the edit still waits in it.
    private func takeOverFolder(ofItemBackAt destination: ModificationRequest.Destination, in context: ModificationContext) async throws {
        guard case let .success(found?) = await remoteInterface.uploadDestination(at: destination.remotePath, account: account, taskHandler: { _ in }), found.metadata.ocId == metadata.ocId else { return }
        _ = try await FolderCreation(account: account, remoteInterface: remoteInterface, dbManager: context.dbManager, progress: context.progress, log: logger.log)
            .folder(destination.parent, at: destination.folderPath)
    }

    /// Another file has the name now. Both are kept, and the user is asked about them as after any conflict.
    private func keepBesideReplacement(
        _ contents: URL, row: SendableItemMetadata, at destination: ModificationRequest.Destination, _ request: ModificationRequest, in context: ModificationContext
    ) async throws -> Item {
        let dbManager = context.dbManager
        let retryError = Self.uploadVerificationRetryError(progress: context.progress)
        guard case let .success(found?) = await remoteInterface.uploadDestination(at: destination.remotePath, account: account, taskHandler: { _ in }),
              let digest = try? Self.uploadDigest(at: contents, isCancelled: { context.isCancelled }).digest
        else { throw retryError }
        guard !found.metadata.directory else { throw ErrorPolicy.error(for: .nameTaken) }
        let other = Item(
            metadata: found.metadata, parentItemIdentifier: destination.parent, account: account, remoteInterface: remoteInterface, dbManager: dbManager,
            displayFileActions: displayFileActions, remoteSupportsTrash: remoteSupportsTrash, log: logger.log
        )
        return try await other.keepingBeside(contents, digest: digest, listing: found.responseBody, inPlaceOf: row, for: request.target, in: context)
    }

    /// An attempt can end after it kept the edit beside another file. The listing then gives this item another name, under which the edit would be sent again.
    private func copyOfInterruptedAttempt(with contents: URL, in context: ModificationContext) async throws -> Item? {
        let dbManager = context.dbManager
        guard metadata.isPendingConflictCopy || metadata.requiresUploadListing, !metadata.mayHaveCreatedConflictCopy, metadata.uploadRecovery?.conflictCopyReceipt == nil,
              let row = dbManager.itemMetadata(ocId: metadata.ocId) else { return nil }
        let questions = try dbManager.versionQuestions(aboutCopiesLike: row)
        guard !questions.isEmpty else { return nil }
        let retryError = Self.uploadVerificationRetryError(progress: context.progress)
        guard let digest = try? Self.uploadDigest(at: contents, isCancelled: { context.isCancelled }).digest else { throw retryError }
        guard let kept = try await findEdit(contents, digest: digest, inCopiesOf: questions, progress: context.progress, dbManager: dbManager)?.copy else { return nil }
        guard let recorded = dbManager.uploads.retireWhileModifying(row, keptAs: kept, digest: digest) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
        signalUploadReconciliation(for: context.domain)
        return copy(with: recorded)
    }

    ///
    /// Keep an edit beside this file, unless it has the same contents, and ask the user about both.
    ///
    /// - Parameters:
    ///   - listing: The server's answer this file was just read from.
    ///   - row: The item macOS sent the edit for, if that is another one.
    /// - Returns: The item with the edit, which macOS gets in place of that one.
    ///
    func keepingBeside(
        _ contents: URL, digest: String, listing: Data?, inPlaceOf row: SendableItemMetadata?, for target: NSFileProviderItem, in context: ModificationContext
    ) async throws -> Item {
        let dbManager = context.dbManager
        let kept: SendableItemMetadata
        if try await isEdit(contents, digest: digest, listing: listing, progress: context.progress, dbManager: dbManager) {
            kept = metadata
        } else {
            let copy = try await uploadConflictCopyIfNeeded(
                of: contents, itemTarget: target, domain: context.domain, progress: context.progress, dbManager: dbManager, appProxy: context.appProxy
            )
            // Saved over since, it does not have the edit anymore, which gets another copy when macOS repeats it.
            guard case let .current(current) = try await findEdit(contents, digest: digest, inFile: copy.ocId, recordedAs: copy.etag, progress: context.progress, dbManager: dbManager) else {
                throw Self.uploadVerificationRetryError(progress: context.progress)
            }
            kept = current
        }
        guard let recorded = dbManager.uploads.retireWhileModifying(row, keptAs: kept, digest: digest) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
        signalUploadReconciliation(for: context.domain)
        return copy(with: recorded)
    }
}

/// Creates the folders that are missing on the server above an item.
struct FolderCreation {
    let account: Account
    let remoteInterface: any RemoteInterface
    let dbManager: FilesDatabaseManager
    let progress: Progress
    let log: any FileProviderLogging

    ///
    /// The folder at a path, created if there is none. One that somebody created meanwhile is used.
    ///
    /// - Parameters:
    ///   - identifier: The folder macOS knows there.
    ///   - createsMissing: Whether the user allowed that. Otherwise a folder that is gone again is an error.
    /// - Returns: The identifier of the folder, which is another one if it was created.
    ///
    func folder(_ identifier: NSFileProviderItemIdentifier, at path: String, createsMissing: Bool = true) async throws -> NSFileProviderItemIdentifier {
        guard identifier != .rootContainer, path != account.davFilesUrl else { return .rootContainer }
        guard !progress.isCancelled, !Task.isCancelled else { throw CocoaError(.userCancelled) }
        switch await remoteInterface.uploadDestination(at: path, account: account, taskHandler: { _ in }) {
            case let .failure(error):
                throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
            case let .success(existing?):
                // A file has the name of the folder.
                guard existing.metadata.directory else { throw ErrorPolicy.error(for: .permanent) }
                if let row = dbManager.itemMetadata(ocId: existing.metadata.ocId), !row.deleted, row.hasSameLocation(as: existing.metadata) {
                    return .init(row.ocId)
                }
            case .success(nil):
                guard createsMissing else { throw ErrorPolicy.error(for: .awaitingListing) }
        }
        let name = path.lastIndex(of: "/").map { path[$0...].dropFirst() } ?? ""
        let parentPath = String(path.dropLast(name.count + 1))
        let known = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: path)
        let knownParent = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: parentPath)
        let parent = try await folder(.init(knownParent?.ocId ?? ""), at: parentPath)
        let (created, error) = await Item.createNewFolder(
            itemTemplate: nil, remotePath: path, parentItemIdentifier: parent, parentKeepDownloaded: known?.keepDownloaded ?? knownParent?.keepDownloaded ?? false,
            account: account, remoteInterface: remoteInterface, progress: progress, dbManager: dbManager, log: log
        )
        guard let created, error == nil else { throw error ?? ErrorPolicy.error(for: .unexpectedReply) }
        return created.itemIdentifier
    }
}
