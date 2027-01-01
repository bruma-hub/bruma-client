//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// Comparing what the user deletes with what the server has.
extension Item {
    /// The most folders one attempt lists. The next attempt continues where it stopped.
    static let deletionCheckListingLimit = 64

    ///
    /// Confirm that the server has the version macOS deletes.
    ///
    /// - Parameters:
    ///   - deletedVersion: The content version of the item the user deleted.
    ///   - path: Where the item is on the server.
    /// - Returns: The ETag a file must still have when it is deleted, none for a folder, or why the item could not be read.
    /// - Throws: `deletionRejected` with the server's current item when it holds something else or may not be deleted, or an error macOS retries when that cannot be decided.
    ///
    func verifyDeletion(
        of deletedVersion: Data,
        at path: String,
        progress: Progress,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async throws -> (etag: String?, error: NKError) {
        // Asked before the folder is read, so that no other request falls between the last check and the deletion. `false` also when the capabilities are unknown.
        let canBeUndone = metadata.directory ? await remoteInterface.supportsTrash(account: account) : false
        let readStartedAt = Date()
        let (server, error) = await readServerItem(at: path, progress: progress, taskHandler: taskHandler)
        guard let server else { return (nil, error) }
        guard let stored = dbManager.itemMetadata(ocId: metadata.ocId), !stored.deleted else {
            throw ErrorPolicy.error(for: .database)
        }

        // Checked before an item is renamed for the Trash.
        guard !server.lacksRightToDelete else {
            throw await rejectDeletion(of: stored, server: server, readStartedAt: readStartedAt, isForbidden: true)
        }

        if metadata.directory {
            switch try await checkFolder(server, stored: stored, deletedVersion: deletedVersion, canBeUndone: canBeUndone, at: path, progress: progress, taskHandler: taskHandler) {
                case .deletable: return (nil, .success)
                case .changed: throw await rejectDeletion(of: stored, server: server, readStartedAt: readStartedAt, asksUser: true)
                case .undecided: throw await rejectDeletion(of: stored, server: server, readStartedAt: readStartedAt)
            }
        }

        guard let etag = etagForConditionalWrite(server.etag) else { return (nil, .staleRemoteRead) }
        let systemHasStoredVersion = !stored.awaitsContents && deletedVersion == Data((stored.fileProviderContentVersion ?? stored.etag).utf8)
        let serverHasStoredContents = stored.etag.utf8.elementsEqual(server.etag.utf8)
            || stored.hasSameContents(as: server, lockedVersion: dbManager.ownLocks.lockedVersion(of: stored.ocId))
            || stored.uploadRecovery?.editReceipt.map { server.lists(digest: $0.digest) } == true
        // An upload stores its ETag as the content version. The user knows it, also when macOS asks before it received the answer.
        let isOwnUpload = stored.fileProviderContentVersion?.utf8.elementsEqual(stored.etag.utf8) == true
        guard deletedVersion == Data(etag.utf8) || ((systemHasStoredVersion || isOwnUpload) && serverHasStoredContents) else {
            throw await rejectDeletion(of: stored, server: server, readStartedAt: readStartedAt, asksUser: true)
        }
        return (etag, .success)
    }

    func readServerItem(
        at path: String,
        progress: Progress,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> (item: SendableItemMetadata?, error: NKError) {
        let source = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            await readSourceFile(at: path, cancellation: cancellation, taskHandler: taskHandler)
        }
        guard source.error == .success else { return (nil, source.error) }
        guard let server = source.file?.toItemMetadata(),
              server.ocId.utf8.elementsEqual(metadata.ocId.utf8),
              server.directory == metadata.directory,
              !server.etag.isEmpty
        else { return (nil, .staleRemoteRead) }
        return (server, .success)
    }

    /// What macOS gets when the server refuses a deletion for good. Nil when the server's item cannot be read.
    func rejectionOfForbiddenDeletion(at path: String, progress: Progress, taskHandler: @escaping @Sendable (URLSessionTask) -> Void) async -> (any Error)? {
        let readStartedAt = Date()
        guard let server = await readServerItem(at: path, progress: progress, taskHandler: taskHandler).item,
              let stored = dbManager.itemMetadata(ocId: metadata.ocId), !stored.deleted
        else { return nil }
        return await rejectDeletion(of: stored, server: server, readStartedAt: readStartedAt, isForbidden: true)
    }

    ///
    /// Record what the server has, so that macOS restores that and a new deletion names it.
    ///
    /// A pending edit of the deleted file goes with it: the user gave it up, and it would keep the server's version out of the database.
    ///
    /// - Parameter asksUser: Whether the user can delete the item all the same.
    ///
    private func rejectDeletion(of stored: SendableItemMetadata, server: SendableItemMetadata, readStartedAt: Date, isForbidden: Bool = false, asksUser: Bool = false) async -> any Error {
        var server = server
        server.serverUrl = stored.serverUrl
        server.fileName = stored.fileName
        let lacksRight = server.lacksRightToDelete
        server.keepPermissionsListedByParent(from: stored)
        if lacksRight {
            server.permissions.removeAll { $0.uppercased() == "D" }
        }
        var readStartedAt = readStartedAt

        do {
            if stored.retainsLocalUpload {
                try dbManager.uploads.discardPendingUploadWhileModifying(stored)
                discardChunkUploads(forItemIdentifiers: [stored.ocId], usingRemoteInterface: remoteInterface, dbManager: dbManager, logger: logger)
                readStartedAt = Date()
            }
            // The server keeps the ETag when it withdraws a right.
            if stored.retainsLocalUpload || !stored.etag.utf8.elementsEqual(server.etag.utf8) || stored.permissions != server.permissions {
                _ = try await dbManager.itemReadMerge.reconcileItemMetadataFromRemoteRead(server, readStartedAt: readStartedAt, isCancelled: { false })
            }
            let current = try await Self.resolveStoredItem(
                identifier: itemIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                includeDeleted: false,
                log: logger.log
            )
            guard current.metadata.etag.utf8.elementsEqual(server.etag.utf8) else {
                return ErrorPolicy.error(for: .changedMeanwhile)
            }
            if asksUser {
                try dbManager.askAboutRefusedDeletion(of: current.metadata)
            }
            dbManager.folderDeletionChecks.forget(stored.ocId)
            logger.info(isForbidden ? "Refusing a deletion the server forbids." : "Refusing a deletion because the server has something the user did not see.", [.item: stored.ocId, .name: stored.fileName])
            return NSError.fileProviderErrorForRejectedDeletion(of: current)
        } catch {
            logger.error("Could not record the server's version of an item whose deletion is refused.", [.item: stored.ocId, .error: error])
            return ErrorPolicy.error(for: .changedMeanwhile)
        }
    }

    // MARK: - Folders

    private enum FolderCheck {
        case deletable
        /// The server has something the user did not see.
        case changed
        /// The server has another version, which nothing can compare.
        case undecided
    }

    ///
    /// Why a folder that macOS wants to delete only while it is empty must stay.
    ///
    /// A DELETE always takes the contents along, so the server's listing decides, and not only what this Mac knows. After `directoryNotEmpty`, macOS restores the folder with its contents and does not repeat the deletion.
    ///
    func refusalUnlessEmpty(progress: Progress) async -> (any Error)? {
        // It is nil for a folder nobody has listed, whose contents are unknown.
        guard childItemCount == 0 else { return NSFileProviderError(.directoryNotEmpty) }
        guard !metadata.isTrashed else { return await refusalUnlessEmptyInTrash() }

        let (server, error) = await readServerItem(at: metadata.remotePath(), progress: progress, taskHandler: { _ in })
        guard let server else {
            // The deletion itself handles a folder that is gone.
            return error.isNotFoundError ? nil : retryableError(for: error)
        }
        do {
            let listings = try await listChildren(of: [server], progress: progress, taskHandler: { _ in })
            return listings.allSatisfy(\.children.isEmpty) ? nil : NSFileProviderError(.directoryNotEmpty)
        } catch {
            return error
        }
    }

    /// The folder can have gone to the server's trash with something this Mac had not listed yet.
    private func refusalUnlessEmptyInTrash() async -> (any Error)? {
        switch await resolveTrashbinItemRemotePath(taskHandler: { _ in }) {
            case .alreadyGone:
                return nil
            case let .unresolved(error):
                return retryableError(for: error)
            case let .resolved(path):
                let (identifiers, error) = await Enumerator.listedIdentifiers(at: path, depth: .targetAndDirectChildren, account: account, remoteInterface: remoteInterface)
                guard error == .success, !identifiers.contains("") else { return retryableError(for: error == .success ? .invalidData : error) }
                // The folder is one of them.
                return identifiers.count == 1 ? nil : NSFileProviderError(.directoryNotEmpty)
        }
    }

    ///
    /// Decide from the server's state whether a folder can be deleted.
    ///
    /// The version macOS names is enough, except with external storage: the server notices changes there only when a folder is read, so it is listed first. See ``ScanDescentDecision``.
    ///
    /// Any other version can only be deleted when the server has a trash, because the user may not have noticed what changed. This Mac's own uploads change the version too, so then what changed is listed, and everything the server has must be in the database and must have been there for the user, see ``FilesDatabaseManager/holdsUnseenChange(below:)``.
    ///
    private func checkFolder(
        _ server: SendableItemMetadata,
        stored: SendableItemMetadata,
        deletedVersion: Data,
        canBeUndone: Bool,
        at path: String,
        progress: Progress,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async throws -> FolderCheck {
        let isNamedVersion = deletedVersion == Data(server.etag.utf8)
        let needsListing = try FilesDatabaseManager.externalMountTypes.contains(server.mountType) || holdsExternalStorage(stored)
        if isNamedVersion, !needsListing {
            return .deletable
        }
        guard isNamedVersion || canBeUndone else { return .undecided }
        // Nobody here changed what is in a folder that is not open, or in a package.
        guard isNamedVersion || (stored.visitedDirectory && !isBundleOrPackage) else { return .changed }
        // On external storage the version macOS names does not tell when the user deleted the folder.
        func holdsOnlyWhatTheUserSaw() throws -> Bool {
            guard !isNamedVersion else { return true }
            guard let holdsUnseenChange = dbManager.holdsUnseenChange(below: stored) else { throw ErrorPolicy.error(for: .database) }
            return !holdsUnseenChange
        }
        if !needsListing, try isReconciled(stored, at: server.etag) {
            return try holdsOnlyWhatTheUserSaw() ? .deletable : .changed
        }

        let checks = dbManager.folderDeletionChecks
        var checkedFolders = checks.checkedFolders(below: stored.ocId)
        var externalFolders: Set<String> = []
        var remainingListings = Self.deletionCheckListingLimit
        var level = [server]
        while !level.isEmpty {
            let unchecked = level.filter { checkedFolders[$0.ocId]?.etag != $0.etag }
            // Listed in every attempt and not remembered, because there the ETag does not prove that the comparison still holds.
            let external = unchecked.filter { FilesDatabaseManager.externalMountTypes.contains($0.mountType) }
            let internalFolders = unchecked.filter { !FilesDatabaseManager.externalMountTypes.contains($0.mountType) }
            let listed = Array(internalFolders.prefix(remainingListings))
            remainingListings -= listed.count

            for (folder, children) in try await listChildren(of: external + listed, progress: progress, taskHandler: taskHandler) {
                // Without any change found by the listing, a folder never opened here is as macOS shows it.
                if canBeUndone, let row = dbManager.itemMetadata(ocId: folder.ocId), !row.deleted, !row.visitedDirectory, row.etag.utf8.elementsEqual(folder.etag.utf8) {
                    checkedFolders[folder.ocId] = .init(etag: folder.etag, subfolders: [])
                    continue
                }
                guard try areKnown(children) else { return .changed }
                checkedFolders[folder.ocId] = .init(etag: folder.etag, subfolders: children.filter(\.directory))
            }
            externalFolders.formUnion(external.map(\.ocId))
            checks.remember(checkedFolders.filter { !externalFolders.contains($0.key) }, below: stored.ocId)
            guard listed.count == internalFolders.count else {
                logger.info("Checking the rest of a deleted folder with the next attempt.", [.item: stored.ocId, .name: stored.fileName])
                throw ErrorPolicy.error(for: .changedMeanwhile)
            }

            let subfolders = level.flatMap { checkedFolders[$0.ocId]?.subfolders ?? [] }
            guard let rows = dbManager.itemMetadatas(ocIds: subfolders.map(\.ocId)) else { throw ErrorPolicy.error(for: .database) }
            level = try subfolders.filter { subfolder in
                guard let row = rows[subfolder.ocId] else { return true }
                return try holdsExternalStorage(row) || !isReconciled(row, at: subfolder.etag)
            }
        }

        guard try holdsOnlyWhatTheUserSaw() else { return .changed }

        // A folder's DELETE cannot carry a condition, so the comparison must still hold right before it.
        let (current, error) = await readServerItem(at: path, progress: progress, taskHandler: taskHandler)
        guard let current, current.etag.utf8.elementsEqual(server.etag.utf8) else {
            throw error == .success ? ErrorPolicy.error(for: .changedMeanwhile) : retryableError(for: error)
        }
        return .deletable
    }

    func holdsExternalStorage(_ folder: SendableItemMetadata) throws -> Bool {
        if FilesDatabaseManager.externalMountTypes.contains(folder.mountType) {
            return true
        }
        guard let isBelow = dbManager.hasExternalStorage(below: folder.remotePath()) else { throw ErrorPolicy.error(for: .database) }
        return isBelow
    }

    /// Whether everything this Mac knows below a folder is what the server had at this ETag.
    func isReconciled(_ folder: SendableItemMetadata, at etag: String) throws -> Bool {
        guard folder.visitedDirectory else {
            return folder.etag.utf8.elementsEqual(etag.utf8)
        }
        guard let states = dbManager.scannedRemoteStates(ocIds: [folder.ocId]) else { throw ErrorPolicy.error(for: .database) }
        return states[folder.ocId]?.hasPrefix(etag + "|") == true
    }

    private func areKnown(_ children: [SendableItemMetadata]) throws -> Bool {
        guard let rows = dbManager.itemMetadatas(ocIds: children.map(\.ocId)) else { throw ErrorPolicy.error(for: .database) }
        return children.allSatisfy { child in
            guard let row = rows[child.ocId], !row.deleted, row.hasSameLocation(as: child) else { return false }
            return child.directory || hasServerContents(row, listed: child)
        }
    }

    func hasServerContents(_ row: SendableItemMetadata, listed: SendableItemMetadata) -> Bool {
        row.etag.utf8.elementsEqual(listed.etag.utf8)
            || row.hasSameContents(as: listed, lockedVersion: dbManager.ownLocks.lockedVersion(of: row.ocId))
            || row.uploadRecovery?.editReceipt.map { listed.lists(digest: $0.digest) } == true
    }

    func listChildren(
        of folders: [SendableItemMetadata],
        progress: Progress,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async throws -> [(folder: SendableItemMetadata, children: [SendableItemMetadata])] {
        try await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation -> Result<[(folder: SendableItemMetadata, children: [SendableItemMetadata])], any Error> in
            do {
                return try await .success(withThrowingTaskGroup(of: (folder: SendableItemMetadata, children: [SendableItemMetadata]).self) { group in
                    var listings: [(folder: SendableItemMetadata, children: [SendableItemMetadata])] = []
                    for (index, folder) in folders.enumerated() {
                        if index >= workingSetScanConcurrency, let listing = try await group.next() {
                            listings.append(listing)
                        }
                        group.addTask { [self] in
                            let (children, error) = await Enumerator.listedChildren(of: folder, account: account, remoteInterface: remoteInterface) { task in
                                cancellation.register(task: task)
                                taskHandler(task)
                            }
                            guard !cancellation.isCancelled else { throw CocoaError(.userCancelled) }
                            guard let children else { throw retryableError(for: error) }
                            return (folder, children)
                        }
                    }
                    for try await listing in group {
                        listings.append(listing)
                    }
                    return listings
                })
            } catch {
                return .failure(error)
            }
        }.get()
    }

    /// A folder which vanished or changed during the check says nothing about the deleted one.
    private func retryableError(for error: NKError) -> any Error {
        if error == .staleRemoteRead || error.isNotFoundError {
            return ErrorPolicy.error(for: .changedMeanwhile)
        }
        return error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
    }
}

extension ItemMetadata {
    /// Whether the server lists permissions, and the one to delete is not among them.
    var lacksRightToDelete: Bool {
        !permissions.isEmpty && !permissions.uppercased().contains("D")
    }

    ///
    /// Whether the server's item has the contents of this row although the ETag is another one, as after somebody locks the file.
    ///
    /// Shares, favorites and tags leave the ETag alone. A lock changes it, but neither the checksum nor the time of the last upload. Size and date only support one of these, because an upload can keep both.
    ///
    /// - Parameter lockedVersion: The ETag the server had right before this Mac locked the file, see ``OwnLocks``. When that is this row's, and the server still lists the lock, the lock explains a new one, so size and date are enough if the server lists nothing better.
    ///
    func hasSameContents(as server: some ItemMetadata, lockedVersion: String? = nil) -> Bool {
        guard !directory, !server.directory, !etag.isEmpty,
              size == server.size,
              date.timeIntervalSince1970.rounded(.towardZero) == server.date.timeIntervalSince1970.rounded(.towardZero)
        else { return false }

        let listed = server.checksumsByAlgorithm
        let shared = checksumsByAlgorithm.filter { listed[$0.key] != nil }
        guard shared.isEmpty else {
            return shared.allSatisfy { listed[$0.key] == $0.value }
        }
        // Without an upload time from the server, the conversion repeats the date.
        if server.checksums.isEmpty, server.uploadDate == server.date, checksums.isEmpty, uploadDate == date {
            return server.lock && server.lockOwner == userId && lockedVersion?.utf8.elementsEqual(etag.utf8) == true
        }
        return uploadDate != date && server.uploadDate != server.date && uploadDate == server.uploadDate
    }

    func lists(digest: String) -> Bool {
        CreateUploadChecksum.header(forBase64Digest: digest).map { checksums.lowercased().split(whereSeparator: \.isWhitespace).contains(Substring($0.lowercased())) } ?? false
    }

    private var checksumsByAlgorithm: [Substring: Substring] {
        let pairs = checksums.lowercased().split(whereSeparator: \.isWhitespace).compactMap { checksum -> (Substring, Substring)? in
            let parts = checksum.split(separator: ":", maxSplits: 1)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }
}
