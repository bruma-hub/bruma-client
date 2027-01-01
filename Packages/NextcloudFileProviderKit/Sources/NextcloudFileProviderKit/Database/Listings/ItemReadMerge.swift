//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import GRDB
import NextcloudKit

/// Stores a single item read from the server.
struct ItemReadMerge: Sendable {
    let database: MetadataDatabase
    let rows: ItemRows
    let placement: FolderPlacement
    let rules: ListingRules
    let logger: FileProviderLogger

    /// Reconcile a single server item against the current row in the same transaction as the write.
    ///
    /// - Parameters:
    ///   - existingLocationOnly: Refresh only a downloaded file at its stored path, if its transfer state permits it.
    ///   - isAskedFor: macOS offered or named this item itself, so it cannot appear beside itself.
    func reconcileItemMetadataFromRemoteRead(
        _ received: SendableItemMetadata,
        readStartedAt: Date,
        existingLocationOnly: Bool = false,
        isAskedFor: Bool = false,
        isCancelled: @Sendable @escaping () -> Bool
    ) async throws -> (metadata: SendableItemMetadata, changes: ChangeSet) {
        // GRDB's async writer handles Swift task cancellation while waiting for the writer.
        try await database.writer.writeWithoutTransaction { db in
            var prepared: (metadata: SendableItemMetadata, changes: ChangeSet)?
            do {
                return try database.writeTransaction(in: db, durability: .full) { db in
                    guard !isCancelled() else { throw CancellationError() }

                    if try rows.localTransferOccupyingLocation(of: received, in: db) != nil {
                        throw NKError.staleRemoteRead
                    }
                    let existing = try rows.itemMetadata(ocId: received.ocId, in: db)
                    if let existing, existing.isPendingConflictCopy, !existing.deleted {
                        throw NKError.staleRemoteRead
                    }
                    if existingLocationOnly {
                        guard let existing,
                              !existing.deleted,
                              !existing.directory,
                              existing.downloaded,
                              rules.canRefreshFromListing(existing, readStartedAt: readStartedAt),
                              existing.hasSameLocation(as: received)
                        else { throw NKError.staleRemoteRead }
                    }
                    if !received.directory, existing?.deleted != false {
                        let claimedCopyIds = try rows.claimedConflictCopyOcIds(account: received.account, in: db)
                        if try claimedCopyIds.contains(received.ocId) || (!isAskedFor && rows.isCopyOfUnansweredCreation(received, in: db)) {
                            throw NKError.staleRemoteRead
                        }
                    }

                    let metadata: SendableItemMetadata
                    let changes: ChangeSet
                    if let existing {
                        let relocated = rules.relocatedFailedUpload(existing, to: received, readStartedAt: readStartedAt)
                        if existing.hasPendingUpload, relocated == nil {
                            return (existing.metadata, ChangeSet())
                        }
                        // An upload or lock change can finish while PROPFIND is in flight.
                        guard existing.syncTime <= readStartedAt else {
                            throw NKError.staleRemoteRead
                        }
                        if existingLocationOnly,
                           existing.uploadRecovery?.conflictNeedsRefresh != true,
                           existing.isInSameDatabaseStoreableRemoteState(received)
                        {
                            return (existing.metadata, ChangeSet())
                        }
                        var refreshed = relocated ?? existing.mergingRemoteMetadata(
                            received,
                            preserveVisitedDirectory: true,
                            preserveDownloadState: true,
                            lock: .preserveLocal,
                            lockedVersion: rules.lockedVersion(of: existing.ocId)
                        )
                        if existingLocationOnly, existing.isDownload {
                            refreshed.status = existing.status
                        }
                        metadata = refreshed
                        changes = ChangeSet(updated: [metadata])
                    } else {
                        var newMetadata = received
                        // "Always keep downloaded" was chosen for the name, which a new item can take over.
                        let atLocation = try ItemMetadataRecord
                            .filter(
                                ItemMetadataRecord.hasLocation(serverUrl: received.serverUrl, fileName: received.fileName)
                                    && ItemMetadataRecord.Columns.deleted == false
                                    && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == false
                            )
                            .fetchRecords(db, logger: logger)
                        newMetadata.keepDownloaded = if atLocation.count == 1, let replaced = atLocation.first {
                            replaced.keepDownloaded
                        } else {
                            try rows.inheritedKeepDownloaded(for: received, in: db)
                        }
                        metadata = newMetadata
                        changes = ChangeSet(created: [metadata])
                    }

                    if existingLocationOnly {
                        try ItemMetadataRecord(metadata).upsertRow(db)
                    } else {
                        // File Provider can retry a failed upload at the reported address once it is persisted.
                        if !metadata.hasPendingUpload {
                            prepared = (metadata, changes)
                        }
                        _ = try placement.placeDirectory(metadata, in: db)
                        try rows.insertItemMetadata(metadata, in: db)
                    }
                    try ReportedMark.setUnseen(metadata, replacing: existing, in: db)
                    // Progress can be cancelled before its handler cancels the Swift task.
                    guard !isCancelled() else { throw CancellationError() }
                    var reported = changes
                    reported.created = try rows.withStoredPins(changes.created, in: db)
                    reported.updated = try rows.withStoredPins(changes.updated, in: db)
                    return try (rows.withStoredPins([metadata], in: db)[0], reported)
                }
            } catch {
                if error is CancellationError || isCancelled() {
                    throw CancellationError()
                }
                guard let prepared else { throw error }
                // A single-item lookup can still return the reconciled result if caching fails.
                logger.error("Could not persist remote item metadata.", [.item: received.ocId, .error: error])
                return prepared
            }
        }
    }
}
