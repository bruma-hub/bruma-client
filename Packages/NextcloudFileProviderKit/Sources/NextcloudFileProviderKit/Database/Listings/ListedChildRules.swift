//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

/// What a complete listing of a folder means for each child, keeping local transfer state until the listing can reconcile it.
struct ListedChildRules {
    struct Decision {
        enum Change {
            case none
            case update(SendableItemMetadata)
            case create
        }

        var change = Change.none
        /// The child is a folder that was stored at another path.
        var movesFolder = false
        /// The listing must report the stored row, not what the server sent.
        var reportsStoredRow = false
        /// The server has something that this listing does not store.
        var hasDeferredChanges = false
    }

    enum UnlistedDecision {
        /// A conflict written after the server read began, which the listing must report as stored.
        case isNewerThanListing
        case staysForUpload
        case isMissing
        /// Stored after the server read began, and the caller does not save deletions.
        case isIgnored
        /// Stored after the server read began, so the listing is out of date.
        case refusesListing
    }

    let rules: ListingRules
    /// When the server read started, used to detect newer transfers and writes.
    let readStartedAt: Date?
    /// Whether a refresh preserves the stored downloaded flag.
    let keepExistingDownloadState: Bool
    /// Whether the caller can report stored upload recovery metadata.
    let presentStoredRecoveryMetadata: Bool
    /// Whether to also report the stored versions of pending uploads.
    let presentsPendingUploadVersions: Bool
    /// Whether a same-path listing may refresh an active download.
    let allowsDownloadRefresh: Bool

    /// A row already marked deleted is missing again, because its deletion stays to be reported until a delivered batch acknowledges it and removes the row.
    ///
    /// - Parameter savesDeletions: Whether what is missing is marked as deleted.
    func decision(forUnlisted existing: ItemMetadataRecord, savesDeletions: Bool) -> UnlistedDecision {
        if rules.isStaleConflictListing(for: existing, readStartedAt: readStartedAt) {
            return .isNewerThanListing
        }
        // A conflict can be refreshed at another path without discarding the local edit.
        guard !existing.hasPendingUpload,
              existing.status != Status.uploadError.rawValue || !existing.uploaded,
              existing.uploadRecovery?.conflictNeedsRefresh != true
        else { return .staysForUpload }
        guard let readStartedAt, existing.syncTime > readStartedAt else { return .isMissing }
        guard savesDeletions else { return .isIgnored }
        return existing.deleted ? .isMissing : .refusesListing
    }

    /// - Parameters:
    ///   - listed: A listed child the merge plan can apply.
    ///   - storedHere: Its row, when that is in the listed folder.
    ///   - storedElsewhere: Its row, when that is in another place.
    ///   - hasPlannedMove: Whether the merge plan moves it.
    ///   - hadNoRowBeforeRead: Whether it had no row during the mount check. A concurrent write may have placed it elsewhere.
    /// - Throws: `NKError.staleRemoteRead` if a newer write makes a listed file unsafe to refresh.
    func decision(
        for listed: SendableItemMetadata,
        storedHere: ItemMetadataRecord?,
        storedElsewhere: ItemMetadataRecord?,
        hasPlannedMove: Bool,
        hadNoRowBeforeRead: Bool
    ) throws -> Decision {
        var decision = Decision()
        guard let stored = storedHere ?? storedElsewhere else {
            decision.change = .create
            return decision
        }

        decision.reportsStoredRow = presentStoredRecoveryMetadata
            && (stored.uploadRecovery != nil || (presentsPendingUploadVersions && stored.hasPendingUpload))
        if rules.isStaleConflictListing(for: stored, readStartedAt: readStartedAt) {
            decision.reportsStoredRow = true
            decision.hasDeferredChanges = true
            return decision
        }
        if stored.hasPendingUpload {
            let refreshed = refreshedUpload(stored, listed: listed, hasPlannedMove: hasPlannedMove) ?? relockedUpload(stored, listed: listed)
            if let refreshed {
                decision.change = .update(refreshed)
            }
            let retained = refreshed ?? stored.metadata
            decision.hasDeferredChanges = !retained.hasSameLocation(as: listed)
                || !retained.isInSameDatabaseStoreableRemoteState(listed)
            return decision
        }
        if rules.isStaleFileListing(stored, incoming: listed, readStartedAt: readStartedAt) {
            throw NKError.staleRemoteRead
        }

        // Another listing stored this folder after this one checked for a second mount.
        if storedHere == nil, hadNoRowBeforeRead, !stored.deleted {
            decision.hasDeferredChanges = true
            return decision
        }

        let pathChanged = !stored.hasSameLocation(as: listed)
        guard storedHere != nil || pathChanged else {
            decision.change = .create
            return decision
        }

        // Placing a folder can park its children after the listing plan was built.
        let returnsFromHoldingPath = storedHere == nil && pathChanged && stored.isAtHoldingPath
        let needsConflictRefresh = stored.uploadRecovery?.conflictNeedsRefresh == true
        let remoteStateChanged = !stored.isInSameDatabaseStoreableRemoteState(listed)
        let canRefresh = (!stored.isDownload || allowsDownloadRefresh || pathChanged)
            && rules.canRefreshFromListing(stored, readStartedAt: readStartedAt)
        let restoresFailedDownload = hasPlannedMove && rules.canMoveFailedDownload(stored, readStartedAt: readStartedAt)
        guard returnsFromHoldingPath || restoresFailedDownload || (canRefresh && (needsConflictRefresh || pathChanged || remoteStateChanged)) else {
            return decision
        }

        var updated = stored.mergingRemoteMetadata(
            listed,
            preserveVisitedDirectory: true,
            preserveDownloadState: keepExistingDownloadState,
            lock: pathChanged ? .clear : .preserveLocal,
            lockedVersion: rules.lockedVersion(of: stored.ocId)
        )
        if stored.isDownload, !pathChanged {
            updated.status = stored.status
        }
        decision.change = .update(updated)
        decision.movesFolder = listed.directory && pathChanged
        return decision
    }

    /// A refused edit keeps what it was made from, but who has locked the file is what the server lists now.
    private func relockedUpload(_ stored: ItemMetadataRecord, listed: SendableItemMetadata) -> SendableItemMetadata? {
        guard stored.status == Status.uploadError.rawValue, stored.ocId == listed.ocId, stored.hasSameLocation(as: listed),
              readStartedAt.map({ stored.syncTime <= $0 }) != false,
              stored.lock != listed.lock || stored.lockOwner != listed.lockOwner || stored.lockOwnerType != listed.lockOwnerType
              || stored.lockTimeOut != listed.lockTimeOut
        else { return nil }
        var relocked = stored.metadata
        relocked.lock = listed.lock
        relocked.lockOwner = listed.lockOwner
        relocked.lockOwnerDisplayName = listed.lockOwnerDisplayName
        relocked.lockOwnerEditor = listed.lockOwnerEditor
        relocked.lockOwnerType = listed.lockOwnerType
        relocked.lockTime = listed.lockTime
        relocked.lockTimeOut = listed.lockTimeOut
        relocked.syncTime = Date()
        return relocked
    }

    private func refreshedUpload(_ stored: ItemMetadataRecord, listed: SendableItemMetadata, hasPlannedMove: Bool) -> SendableItemMetadata? {
        guard hasPlannedMove || stored.hasSameLocation(as: listed) else { return nil }
        return rules.reconcileRejectedUpload(
            stored,
            to: listed,
            keepExistingDownloadState: keepExistingDownloadState,
            readStartedAt: readStartedAt
        ) ?? rules.relocatedFailedUpload(
            stored,
            to: listed,
            readStartedAt: readStartedAt,
            allowsAbandonedUpload: hasPlannedMove
        )
    }
}
