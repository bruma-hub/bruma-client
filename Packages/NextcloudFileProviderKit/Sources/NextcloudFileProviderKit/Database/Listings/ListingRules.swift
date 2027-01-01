//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

/// What the server lists for an item may replace in its row, and when.
struct ListingRules: Sendable {
    /// What a page means for an item that has a row.
    enum PageDecision {
        /// Only a complete listing can tell where the item belongs.
        case waitsForCompleteListing
        /// The row is newer, and is deleted or in another folder now.
        case isOutdated
        case staysAsStored
        case refreshesRejectedUpload(SendableItemMetadata)
        case merges
    }

    private let transfers: TransferOwnership
    private let ownLocks: OwnLocks

    init(transfers: TransferOwnership, ownLocks: OwnLocks) {
        self.transfers = transfers
        self.ownLocks = ownLocks
    }

    func isBeingModified(_ ocId: String) -> Bool {
        transfers.hasActiveItemModification(ocId: ocId)
    }

    /// See ``OwnLocks``.
    func lockedVersion(of ocId: String) -> String? {
        ownLocks.lockedVersion(of: ocId)
    }

    func isStaleFileListing(
        _ stored: ItemMetadataRecord,
        incoming: SendableItemMetadata,
        readStartedAt: Date?
    ) -> Bool {
        guard !stored.directory, let readStartedAt, stored.syncTime > readStartedAt else { return false }

        return stored.deleted
            || (stored.status == Status.uploadError.rawValue && stored.uploaded)
            || !stored.etag.utf8.elementsEqual(incoming.etag.utf8)
            || !stored.hasSameLocation(as: incoming)
    }

    func isStaleConflictListing(for existing: ItemMetadataRecord, readStartedAt: Date?) -> Bool {
        guard let readStartedAt, readStartedAt < existing.syncTime else { return false }
        return existing.uploadRecovery?.conflictNeedsRefresh != nil
    }

    /// Follow a server rename so a failed upload can retry at the new address.
    ///
    /// - Parameters:
    ///   - movingAcceptedConflictCopy: Follow the server file identified by the copy's receipt and keep that receipt for verification.
    ///   - allowsAbandonedUpload: Treat an unfinished upload as failed after the listing has confirmed that the item moved.
    func relocatedFailedUpload(
        _ existing: ItemMetadataRecord,
        to incoming: SendableItemMetadata,
        readStartedAt: Date? = nil,
        movingAcceptedConflictCopy: Bool = false,
        allowsAbandonedUpload: Bool = false
    ) -> SendableItemMetadata? {
        if let readStartedAt, existing.syncTime > readStartedAt {
            return nil
        }

        guard existing.hasPendingUpload,
              existing.account == incoming.account,
              !existing.directory,
              !incoming.directory,
              !existing.hasSameLocation(as: incoming)
        else { return nil }

        var relocated = existing
        if movingAcceptedConflictCopy {
            guard readStartedAt != nil,
                  !isLockFileName(incoming.fileName),
                  let recovery = existing.uploadRecovery,
                  !isBeingModified(existing.ocId)
            else { return nil }
            relocated.session = recovery.makeSessionIdentifier()
        } else {
            let abandonedUpload = allowsAbandonedUpload && existing.isUpload && !existing.isPendingConflictCopy
            if existing.uploadRecovery?.editReceipt != nil {
                guard !isBeingModified(existing.ocId) else { return nil }
            } else if existing.status != Status.uploadError.rawValue, !abandonedUpload {
                return nil
            }
            relocated.status = Status.uploadError.rawValue
            relocated.uploaded = false
        }
        relocated.updateLocation(serverUrl: incoming.serverUrl, fileName: incoming.fileName)
        relocated.fileNameView = incoming.fileNameView
        relocated.name = incoming.name
        relocated.path = incoming.path
        relocated.lockToken = nil
        relocated.syncTime = Date()
        return relocated.metadata
    }

    /// Reconcile a rejected upload after a fresh read identifies the same server file.
    /// Follow its new path when it moved. A read at its old path can refresh the server version while preserving the rejected edit.
    ///
    /// - Parameters:
    ///   - existing: The record awaiting reconciliation.
    ///   - incoming: The metadata returned for the same file ID.
    ///   - keepExistingDownloadState: Whether to preserve the downloaded flag when refreshing the same path.
    ///   - readStartedAt: The start of the server read. The read must be at least as recent as the rejection.
    /// - Returns: Failed-upload metadata for the confirmed location, or `nil` if the read cannot reconcile it.
    func reconcileRejectedUpload(
        _ existing: ItemMetadataRecord,
        to incoming: SendableItemMetadata,
        keepExistingDownloadState: Bool,
        readStartedAt: Date?
    ) -> SendableItemMetadata? {
        guard existing.requiresUploadListing,
              existing.hasPendingUpload,
              let readStartedAt,
              existing.syncTime <= readStartedAt,
              existing.ocId == incoming.ocId,
              existing.account == incoming.account,
              !existing.directory,
              !incoming.directory
        else { return nil }

        var failed = existing
        failed.status = Status.uploadError.rawValue
        if let relocated = relocatedFailedUpload(failed, to: incoming, readStartedAt: readStartedAt) {
            return relocated
        }
        guard incoming.uploaded, !incoming.etag.isEmpty else { return nil }
        var refreshed = existing.mergingRemoteMetadata(
            incoming,
            preserveVisitedDirectory: true,
            preserveDownloadState: keepExistingDownloadState,
            lock: .preserveLocal,
            lockedVersion: lockedVersion(of: existing.ocId)
        )
        refreshed.status = Status.uploadError.rawValue
        refreshed.sessionError = existing.sessionError
        if refreshed.etag.utf8.elementsEqual(existing.etag.utf8) {
            refreshed.chunkUploadId = existing.chunkUploadId
        }
        return refreshed
    }

    func canMoveFailedDownload(_ item: ItemMetadataRecord, readStartedAt: Date?) -> Bool {
        item.status == Status.downloadError.rawValue && readStartedAt.map { item.syncTime <= $0 } == true
    }

    func canRefreshFromListing(_ item: ItemMetadataRecord, readStartedAt: Date?) -> Bool {
        if item.isDownload {
            // A dated server read can invalidate an active fetch.
            return readStartedAt.map { item.syncTime <= $0 } == true
        }
        return item.status == Status.normal.rawValue || (item.status == Status.uploadError.rawValue && item.uploaded)
    }

    /// - Parameter cachedSince: When the server listed the result set the page is cut from.
    func pageDecision(for listed: SendableItemMetadata, stored: ItemMetadataRecord, cachedSince: Date?, readStartedAt: Date?) -> PageDecision {
        if stored.isPendingConflictCopy, !stored.deleted {
            return .waitsForCompleteListing
        }
        // Keep the existing identity at its recorded address until a complete listing can reconcile the transfer.
        let awaitsCompleteListing = stored.isDownload
            || stored.status == Status.downloadError.rawValue
            || (stored.status == Status.uploadError.rawValue && stored.uploaded)
        if !stored.deleted,
           awaitsCompleteListing,
           !stored.hasSameLocation(as: listed)
        {
            return .waitsForCompleteListing
        }
        let newerThanCachedPage = cachedSince.map { stored.syncTime > $0 } ?? false
        if newerThanCachedPage
            || isStaleConflictListing(for: stored, readStartedAt: readStartedAt)
            || isStaleFileListing(stored, incoming: listed, readStartedAt: readStartedAt)
        {
            guard !stored.deleted else { return .isOutdated }
            if !stored.directory,
               stored.serverUrl.precomposedStringWithCanonicalMapping != listed.serverUrl.precomposedStringWithCanonicalMapping
            {
                return .isOutdated
            }
            return .staysAsStored
        }

        // A page cannot prove that the local name can be vacated, even when it finds the ID elsewhere.
        if stored.hasPendingUpload {
            guard stored.hasSameLocation(as: listed) else { return .waitsForCompleteListing }
            if let refreshed = reconcileRejectedUpload(
                stored,
                to: listed,
                keepExistingDownloadState: true,
                readStartedAt: readStartedAt
            ) {
                return .refreshesRejectedUpload(refreshed)
            }
            return .staysAsStored
        }
        return .merges
    }
}
