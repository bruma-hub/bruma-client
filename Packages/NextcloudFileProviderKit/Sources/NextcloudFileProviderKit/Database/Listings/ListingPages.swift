//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudKit

/// Stores the pages of a listing, and what they prove together.
struct ListingPages: Sendable {
    let account: Account
    let database: MetadataDatabase
    let rows: ItemRows
    let placement: FolderPlacement
    let syncTimeCorrection: SyncTimeCorrection
    let rules: ListingRules
    let logger: FileProviderLogger

    /// Stores a page and its optional target in one transaction, preserving local metadata.
    /// Returns the metadata for the children after commit, or `nil` if the transaction fails.
    ///
    /// `cachedSince` is when the server listed the result set the page is cut from. A child whose row was stored after it is newer than the page: the row stays as it is and is returned as stored, unless it is a tombstone, which is left out.
    ///
    /// - Parameters:
    ///   - expectedDirectory: The directory ID and path that must still match before applying the page.
    ///   - isCancelled: Check before writing and before committing the page.
    ///   - noteDeferredChange: Called once after commit if the page left a change for a complete listing.
    func persistPaginatedMetadata(
        target: SendableItemMetadata?,
        children: [SendableItemMetadata],
        cachedSince: Date? = nil,
        readStartedAt: Date? = nil,
        expectedDirectory: (ocId: String, path: String)? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { false },
        noteDeferredChange: () -> Void = {}
    ) -> [SendableItemMetadata]? {
        var currentItem: SendableItemMetadata?
        var deferred = false
        do {
            let saved = try database.write(durability: .relaxed) { db in
                guard !isCancelled() else { throw CancellationError() }
                if let expectedDirectory {
                    let verifiedFirstTarget = target?.directory == true && target?.ocId == expectedDirectory.ocId
                    try rows.checkLiveListingDirectory(
                        ocId: expectedDirectory.ocId,
                        path: expectedDirectory.path,
                        allowingTombstoneAtReadStart: verifiedFirstTarget ? readStartedAt : nil,
                        in: db
                    )
                }
                // Defer both sightings if the same identifier still has two possible locations.
                let ambiguous = Dictionary(grouping: children, by: \.ocId).values.contains { sightings in
                    Set(sightings.map { $0.remotePath() }).count > 1
                }
                guard !ambiguous else { throw NKError.staleRemoteRead }
                var claimedCopyIds: Set<String>?
                func isClaimedConflictCopy(_ ocId: String) throws -> Bool {
                    let ids = try claimedCopyIds ?? rows.claimedConflictCopyOcIds(account: account.ncKitAccount, in: db)
                    claimedCopyIds = ids
                    return ids.contains(ocId)
                }
                if let target {
                    guard try rows.localTransferOccupyingLocation(of: target, in: db) == nil else { throw NKError.staleRemoteRead }
                    currentItem = target
                    _ = try addItemMetadataPreservingLocalState(
                        target,
                        isTargetDirectory: target.directory,
                        readStartedAt: readStartedAt,
                        in: db
                    )
                }

                let savedChildren = try children.compactMap { child -> SendableItemMetadata? in
                    currentItem = child
                    if let owner = try rows.localTransferOccupyingLocation(of: child, includeDownloads: true, in: db) {
                        deferred = true
                        return owner.metadata
                    }
                    return try addItemMetadataPreservingLocalState(
                        child,
                        cachedSince: cachedSince,
                        readStartedAt: readStartedAt,
                        isClaimedConflictCopy: isClaimedConflictCopy,
                        noteDeferredChange: { deferred = true },
                        in: db
                    )
                }
                guard !isCancelled() else { throw CancellationError() }
                currentItem = nil
                return try rows.withStoredPins(savedChildren, in: db)
            }
            if deferred {
                noteDeferredChange()
            }
            return saved
        } catch {
            logger.error("Failed to persist paginated item metadata.", [
                .item: currentItem?.ocId,
                .name: currentItem?.fileName,
                .url: currentItem?.serverUrl ?? target?.remotePath() ?? children.first?.serverUrl,
                .error: error
            ])
            return nil
        }
    }

    /// Preserves local pin, download and lock state, and visit state for child directories only.
    ///
    /// - Parameters:
    ///   - isClaimedConflictCopy: Checks whether a local copy's upload receipt already identifies this server item.
    ///   - noteDeferredChange: Records that this item needs a complete listing to reconcile.
    private func addItemMetadataPreservingLocalState(
        _ metadata: SendableItemMetadata,
        isTargetDirectory: Bool = false,
        cachedSince: Date? = nil,
        readStartedAt: Date?,
        isClaimedConflictCopy: (String) throws -> Bool = { _ in false },
        noteDeferredChange: () -> Void = {},
        in db: Database
    ) throws -> SendableItemMetadata? {
        var toWrite = metadata
        var unchangedSince: Int64?

        let existing = try rows.itemMetadata(ocId: metadata.ocId, in: db)
        if existing?.deleted != false, try isClaimedConflictCopy(metadata.ocId) || rows.isCopyOfUnansweredCreation(metadata, in: db) {
            noteDeferredChange()
            return nil
        }
        if let existing {
            switch rules.pageDecision(for: metadata, stored: existing, cachedSince: cachedSince, readStartedAt: readStartedAt) {
                case .waitsForCompleteListing:
                    noteDeferredChange()
                    return nil
                case .isOutdated:
                    return nil
                case .staysAsStored:
                    return existing.metadata
                case let .refreshesRejectedUpload(refreshed):
                    try rows.insertItemMetadata(refreshed, in: db)
                    return refreshed
                case .merges:
                    break
            }

            toWrite = existing.mergingRemoteMetadata(
                metadata,
                preserveVisitedDirectory: !isTargetDirectory,
                preserveDownloadState: true,
                lock: .preserveLocal,
                lockedVersion: rules.lockedVersion(of: existing.ocId)
            )
            if isTargetDirectory {
                toWrite.keepPermissionsListedByParent(from: existing)
            }

            // The remote state the system already received is unchanged. A write which
            // happens anyway, to record a visit, must carry the reported mark past its
            // new stamp, or the row comes back as a working-set change.
            let remoteStateUnchanged = !existing.deleted
                && existing.status == toWrite.status
                && existing.uploadRecovery?.conflictNeedsRefresh != true
                && existing.hasSameLocation(as: toWrite)
                && existing.isInSameDatabaseStoreableRemoteState(toWrite)

            if remoteStateUnchanged {
                // An ocId lookup can find a moved or deleted row, so check location and deletion state.
                // Compare visitedDirectory separately because it is local-only.
                if existing.visitedDirectory == toWrite.visitedDirectory {
                    logger.debug("Skipping item metadata write; database already holds this remote state.", [.item: toWrite.ocId, .name: toWrite.fileName])

                    // The row is not rewritten, but it was listed: a listing concludes about the
                    // children it did not return by the stamp of the ones it did, so the stamp moves
                    // on its own, and the reported mark moves with it.
                    let unchangedRevision = try ReportedMark.revision(ocId: toWrite.ocId, in: db)
                    try ItemMetadataRecord
                        .filter(key: toWrite.ocId)
                        .updateAll(db, ItemMetadataRecord.Columns.syncTime.set(to: max(toWrite.syncTime, existing.syncTime).timeIntervalSinceReferenceDate))
                    toWrite.syncTime = max(toWrite.syncTime, existing.syncTime)
                    if let unchangedRevision {
                        try ReportedMark.carry(ocId: toWrite.ocId, unchangedSince: unchangedRevision, in: db)
                    }
                    return toWrite
                }

                unchangedSince = try ReportedMark.revision(ocId: existing.ocId, in: db)
            }
        } else {
            // Another item can have this path, for example when an application saves by replacing the file. "Always keep downloaded" was chosen for the name, so it stays. The contents on this Mac and the lock belong to the item that is replaced.
            // With several items at the path it is unknown which one is replaced.
            let logicalCandidates = try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasLocation(serverUrl: metadata.serverUrl, fileName: metadata.fileName)
                        && ItemMetadataRecord.Columns.deleted == false
                        && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == false
                )
                .fetchRecords(db, logger: logger)

            if logicalCandidates.count == 1, let replaced = logicalCandidates.first {
                toWrite.keepDownloaded = replaced.keepDownloaded
            } else {
                // No prior row at this ocId or logical address: this is a
                // genuinely new item. Inherit the parent's "Always keep
                // downloaded" flag so a file surfacing here via remote
                // enumeration acquires the same pin as its already-pinned
                // siblings.
                toWrite.keepDownloaded = try rows.inheritedKeepDownloaded(for: metadata, in: db)
            }
        }

        _ = try placement.placeDirectory(toWrite, in: db)
        try rows.insertItemMetadata(toWrite, in: db)
        try ReportedMark.setUnseen(toWrite, replacing: existing, in: db)

        // The rewrite raises the revision although nothing the system sees changed: the remote state is the same and the local flags were carried over. A row the system already had therefore stays reported. The container of a paginated listing depends on this, it is rewritten on every visit but never handed over.
        if let unchangedSince {
            try ReportedMark.carry(ocId: toWrite.ocId, unchangedSince: unchangedSince, in: db)
        }

        return toWrite
    }

    /// Soft-delete eligible children absent from a complete paginated listing.
    ///
    /// When a page returns a child, its database record gets a sync time at or after the listing start.
    /// Only children with an earlier sync time can be marked deleted.
    /// A listing which started later than now concludes nothing: the clock was set back since, and the store sets stamps from the future back to the current time, those of the children the listing returned included.
    /// Neither does a listing during which this manager set stamps back, even once the clock has passed its start again.
    /// Keep a deleted directory's descendants available for a later listing that finds it at its new path.
    /// Report existing tombstones again until change delivery acknowledges them.
    ///
    /// - Parameters:
    ///   - directoryServerUrl: The directory's full remote path.
    ///   - account: The NextcloudKit account identifier that scopes the child lookup.
    ///   - listingStart: When the listing's first page was requested.
    ///   - syncTimeCorrection: The ``SyncTimeCorrection/current`` read before the listing's first page was requested. `nil`, from a listing which did not record one, concludes nothing.
    ///   - expectedDirectoryOcId: The directory ID to validate at that path. `nil` skips the identity check.
    ///   - isCancelled: Reports whether to abandon the write because the listing was cancelled or superseded.
    /// - Returns: The previous state of the tombstoned rows, or `nil` if the listing is stale, cancelled or started later than now, if this manager may have set stamps back since it started, or if the write fails.
    func deleteChildrenNotListed(
        of directoryServerUrl: String,
        account: String,
        since listingStart: Date,
        syncTimeCorrection: UUID?,
        expectedDirectoryOcId: String? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { false }
    ) -> [SendableItemMetadata]? {
        database.write("Could not tombstone the children a paginated listing no longer returns.", [.url: directoryServerUrl], durability: .relaxed) { db -> [SendableItemMetadata]? in
            guard !isCancelled() else { throw CancellationError() }
            guard listingStart <= Date() else {
                logger.info("Concluding no deletion: the clock was set back to before the listing started.", [.url: directoryServerUrl])
                return nil
            }
            guard syncTimeCorrection == self.syncTimeCorrection.current else {
                logger.info("Concluding no deletion: the store may have set stamps back since the listing started.", [.url: directoryServerUrl])
                return nil
            }
            if let expectedDirectoryOcId {
                try rows.checkLiveListingDirectory(ocId: expectedDirectoryOcId, path: directoryServerUrl, in: db)
            }
            let missing = try ItemMetadataRecord
                .filter(ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue)
                .filter(ItemMetadataRecord.hasServerUrl(equalTo: directoryServerUrl, includingDescendants: false))
                .filter(ItemMetadataRecord.Columns.account == account)
                .filter(ItemMetadataRecord.Columns.uploaded == true)
                .filter(ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == false)
                .filter(ItemMetadataRecord.Columns.status == Status.normal.rawValue)
                .filter(ItemMetadataRecord.syncedBefore(listingStart))
                .fetchRecords(db, logger: logger)

            let deletionTime = Date()
            var deleted: [SendableItemMetadata] = []

            for var row in missing {
                if row.directory,
                   try rows.containsPendingUpload(below: row.remotePath(), account: account, in: db),
                   try !rows.isRecreated(row, in: db)
                {
                    continue
                }
                deleted.append(row.metadata)
                row.deleted = true
                row.syncTime = deletionTime
                try row.upsertRow(db)
                logger.debug("Tombstoned a child a paginated listing did not return.", [.item: row.ocId, .name: row.fileName])
            }

            guard !isCancelled() else { throw CancellationError() }
            return deleted
        } ?? nil
    }

    /// Read the next batch of local conflict copies for File Provider's paginated folder listing.
    /// Report them before the DAV entries so a server item can take a conflict copy's old name.
    ///
    /// A live copy updated since the listing started can invalidate an earlier page that already
    /// returned that ID. Check for those updates even when the caller asks for zero rows.
    ///
    /// - Parameter lastCopyOcId: The last copy's `ocId` on the previous page. Sort by `ocId` so
    ///   the next page starts after that copy. Use an empty string for the first page.
    func pendingConflictCopiesForEnumeration(
        of ocId: String,
        at path: String,
        after lastCopyOcId: String,
        listingStartedAt: Date,
        limit: Int
    ) throws -> [SendableItemMetadata] {
        try database.reading { db in
            try rows.checkLiveListingDirectory(ocId: ocId, path: path, in: db)
            let columns = ItemMetadataRecord.Columns.self
            let paths = account.davResponseForms(of: path).map(\.precomposedStringWithCanonicalMapping)
            let copies = ItemMetadataRecord.filter(
                columns.account == account.ncKitAccount
                    && paths.contains(columns.normalizedServerUrl)
                    && columns.status == Status.uploadConflictCopy.rawValue
                    && columns.deleted == false
            )
            guard try copies.filter(ItemMetadataRecord.syncedAfter(listingStartedAt)).isEmpty(db) else {
                throw NKError.staleRemoteRead
            }
            return try copies
                .filter(columns.ocId > lastCopyOcId)
                .order(columns.ocId)
                .limit(limit)
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        }
    }
}
