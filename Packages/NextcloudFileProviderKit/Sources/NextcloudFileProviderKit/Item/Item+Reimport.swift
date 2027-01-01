//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

/// Matching what macOS found on disk with the server, after it lost what it knew or merged two folders.
extension Item {
    ///
    /// Record the server's item at the path of an offered one, so that both are the same from now on.
    ///
    /// Contents which are neither the server's nor what this Mac last shared with it are kept as a conflict copy first.
    ///
    /// - Returns: The server's item. macOS must download it when it is not marked as downloaded.
    ///
    static func adopt(
        _ existing: (metadata: SendableItemMetadata, responseBody: Data?),
        readStartedAt: Date,
        for itemTemplate: NSFileProviderItem,
        contents: URL?,
        domain: NSFileProviderDomain?,
        account: Account,
        remoteInterface: RemoteInterface,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        let ocId = existing.metadata.ocId
        let isFolder = existing.metadata.directory
        let displayFileActions = await typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: existing.metadata.contentType)
        let remoteSupportsTrash = await dbManager.offersTrash(on: remoteInterface)
        func item(_ metadata: SendableItemMetadata) -> Item {
            Item(
                metadata: metadata,
                parentItemIdentifier: itemTemplate.parentItemIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                displayFileActions: displayFileActions,
                remoteSupportsTrash: remoteSupportsTrash,
                log: log
            )
        }

        do {
            var hasServerContents = false
            var keptCopy = false
            if let contents, !isFolder {
                hasServerContents = try await item(existing.metadata).hasServerContents(contents, listing: existing.responseBody, progress: progress)
                if !hasServerContents, !dbManager.isUnchangedSinceSync(contents, ofItem: ocId) {
                    try await item(existing.metadata).uploadConflictCopyIfNeeded(
                        of: contents, itemTarget: itemTemplate, domain: domain, progress: progress, dbManager: dbManager, appProxy: appProxy,
                        situation: .foundDifferent
                    )
                    keptCopy = true
                }
            }
            guard dbManager.transfers.beginItemModification(ocId: ocId) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
            defer { dbManager.transfers.endItemModification(ocId: ocId) }
            guard dbManager.uploads.settleEarlierUpload(ocId: ocId) else { throw ErrorPolicy.error(for: .database) }
            try await record(existing.metadata, readStartedAt: readStartedAt, dbManager: dbManager)
            // macOS can know what is in the folder, so its changes must be looked for.
            dbManager.setMaterializationStates([(ocId: ocId, downloaded: isFolder ? nil : hasServerContents, visitedDirectory: isFolder ? true : nil)])
            guard isFolder || dbManager.noteContents(areAwaited: contents != nil && !hasServerContents, ofItem: ocId) else {
                throw ErrorPolicy.error(for: .database)
            }
            guard let recorded = dbManager.itemMetadata(ocId: ocId), !recorded.deleted, isFolder || recorded.downloaded == hasServerContents else {
                throw ErrorPolicy.error(for: .database)
            }
            // The answer names the version whose contents were compared.
            guard isFolder || recorded.etag == existing.metadata.etag else { throw ErrorPolicy.error(for: .changedMeanwhile) }
            if isFolder {
                dbManager.forgetReconciledAncestors(of: recorded, includingDirectory: true)
            }
            // macOS offers it under another identifier, so only this ends an edit recorded for the server's item. What macOS had of the file is on the server now.
            if !isFolder {
                try dbManager.endAdoptedEdit(ofItem: ocId)
            }
            let adopted = item(recorded)
            if let contents, hasServerContents {
                dbManager.noteSyncedContents(at: contents, ofItem: ocId)
            }
            if keptCopy {
                // macOS learns about the copy from the working set.
                adopted.signalUploadReconciliation(for: domain)
            }
            logger.info("Matched an offered item with the server's.", [.item: ocId, .name: itemTemplate.filename])
            return (adopted, nil)
        } catch {
            logger.error("Could not match an offered item with the server's.", [.item: ocId, .name: itemTemplate.filename, .error: error])
            return (nil, error)
        }
    }

    /// Whether the file has the contents of this item's version on the server, which is downloaded when the checksums do not tell.
    ///
    /// - Parameter listing: The server's answer the version was just read from. Without it, the checksums of the stored version tell, which the server may not have anymore.
    /// - Throws: When this cannot be decided now, also because the server has another version meanwhile.
    func hasServerContents(_ contents: URL, listing: Data?, progress: Progress) async throws -> Bool {
        @Sendable func checkCancellation() throws {
            guard !progress.isCancelled, !Task.isCancelled else { throw CocoaError(.userCancelled) }
        }
        guard let listed = CreateUploadChecksum.listed(metadata: metadata, responseBody: listing) else {
            throw ErrorPolicy.error(for: .unexpectedReply)
        }
        if let matches = try listed.matches(contentsOf: contents, checkCancellation: checkCancellation) {
            return matches
        }

        let download = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: download) }
        let error = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation -> NKError in
            let remotePath = metadata.remotePath()
            let error = await downloadFileContents(
                remotePath: remotePath,
                localPath: download.path,
                itemIdentifier: itemIdentifier,
                domain: nil,
                progress: progress,
                knownETag: metadata.etag,
                cancellation: cancellation,
                progressHandler: { $0.copyCurrentStateToProgress(progress) }
            )
            guard error == .success else { return error }
            // The same version before and after the download is the one that was downloaded.
            let current = await readSourceFile(at: remotePath, cancellation: cancellation, taskHandler: { _ in })
            guard current.error == .success else { return current.error }
            let isSameVersion = current.file?.ocId == metadata.ocId && current.file?.etag == metadata.etag
            return isSameVersion ? .success : .staleRemoteRead
        }
        try checkCancellation()
        if let error = error.errorKeepingItem {
            throw error
        }
        return try CreateUploadChecksum.haveSameContents(contents, download, checkCancellation: checkCancellation)
    }
}
