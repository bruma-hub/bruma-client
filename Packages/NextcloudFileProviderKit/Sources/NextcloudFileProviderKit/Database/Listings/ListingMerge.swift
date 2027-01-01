//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudKit

/// Stores a complete listing of a folder. ``ListingMergePlanner`` and ``ListedChildRules`` decide what it means for the rows.
struct ListingMerge: Sendable {
    /// What is listed and how it is applied. The parameters of ``reconcileDepth1Read(account:serverUrl:updatedMetadatas:keepExistingDownloadState:preserveDeletedTarget:recordVisit:listedWithoutStoredRow:storedAtListingStart:readStartedAt:persistDeletions:confirmedFinderDirectory:isCancelled:)`` describe the fields.
    private struct Listing {
        let account: String
        let serverUrl: String
        let keepExistingDownloadState: Bool
        let preserveDeletedTarget: Bool
        let recordVisit: Bool
        let readStartedAt: Date?
        let persistDeletions: Bool

        /// Folder fetches preserve deleted package members and publish the listed metadata after downloading.
        var fetchesDirectoryContents: Bool {
            preserveDeletedTarget && persistDeletions
        }

        var parentPath: String {
            ListingMergePlan.parentPath(of: serverUrl)
        }
    }

    private struct ChildChanges {
        var created: [SendableItemMetadata] = []
        var updated: [SendableItemMetadata] = []
        var movedFolders: [SendableItemMetadata] = []
        var hasDeferredRemoteChanges = false
        /// The children the listing must report as they are stored.
        var reportedAsStored = Set<String>()
    }

    private struct Omissions {
        var deletions: [SendableItemMetadata] = []
        var deletionTime = Date()
        /// Folders that stay because an upload is pending below them.
        var retained = Set<String>()
        var alreadyDeleted = Set<String>()
        var newerThanListing = Set<String>()
    }

    let account: Account
    let database: MetadataDatabase
    let rows: ItemRows
    let placement: FolderPlacement
    let rules: ListingRules
    let logger: FileProviderLogger

    /// Merge a complete directory listing in one transaction, protecting transfers and changes newer than the read.
    ///
    /// - Parameters:
    ///   - account: The account whose directory is listed.
    ///   - serverUrl: The URL of the listed directory.
    ///   - updatedMetadatas: The server metadata, with the directory first and its direct children after it.
    ///   - keepExistingDownloadState: Whether to preserve the stored downloaded flag when metadata changes.
    ///   - preserveDeletedTarget: Keep a soft-deleted target deleted until a directory download succeeds. With `persistDeletions`, return listed versions for a directory download.
    ///   - recordVisit: Record a directory visit when File Provider requested the listing.
    ///   - listedWithoutStoredRow: IDs missing locally during mount checks. Keep an item at another path if a concurrent listing saved it there in the meantime.
    ///   - storedAtListingStart: The earlier snapshot time and paths used to detect items moved by a concurrent write.
    ///   - readStartedAt: When the server read started. Conflict recovery uses it to check the stored directory and pending upload are older than the listing.
    ///   - persistDeletions: Save missing entries as soft-deleted. File Provider item enumeration leaves that decision to change enumeration.
    ///   - confirmedFinderDirectory: The expected directory ID and path for a direct File Provider listing.
    ///   - isCancelled: A cancellation check used before the merge and before committing.
    /// - Returns: Metadata to report and the change set, including deferred changes. A directory download receives the listed versions used to fetch the files.
    /// - Throws: `NKError.staleRemoteRead` if the listing cannot be applied safely, `CancellationError` on cancellation, or a database error.
    func reconcileDepth1Read(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        preserveDeletedTarget: Bool,
        recordVisit: Bool,
        listedWithoutStoredRow: Set<String>,
        storedAtListingStart: (time: Date, paths: [String: String])?,
        readStartedAt: Date?,
        persistDeletions: Bool = true,
        confirmedFinderDirectory: (ocId: String, path: String)? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { false }
    ) throws -> (metadatas: [SendableItemMetadata], changes: ChangeSet) {
        let listing = Listing(
            account: account,
            serverUrl: serverUrl,
            keepExistingDownloadState: keepExistingDownloadState,
            preserveDeletedTarget: preserveDeletedTarget,
            recordVisit: recordVisit,
            readStartedAt: readStartedAt,
            persistDeletions: persistDeletions
        )

        return try database.write(durability: .relaxed) { db in
            if let confirmedFinderDirectory {
                try rows.checkLiveListingDirectory(
                    ocId: confirmedFinderDirectory.ocId,
                    path: confirmedFinderDirectory.path,
                    allowingTombstoneAtReadStart: readStartedAt,
                    in: db
                )
            }
            if let storedAtListingStart {
                try refuseMovingBack(updatedMetadatas, storedAtListingStart: storedAtListingStart, serverUrl: serverUrl, in: db)
            }

            guard !isCancelled() else { throw CancellationError() }
            let plan = try plan(for: updatedMetadatas, of: listing, in: db)
            if listing.fetchesDirectoryContents, updatedMetadatas.contains(where: { plan.localCopyIdsByServerId[$0.ocId] != nil }) {
                throw NKError.staleRemoteRead
            }
            let updatedMetadatas = updatedMetadatas
                .filter { !plan.discardedOriginalIds.contains($0.ocId) }
                .map { ListingMergePlan.listingMetadata($0, localCopyIdsByServerId: plan.localCopyIdsByServerId) }

            let readTarget = updatedMetadatas.first
            let listedChildren = updatedMetadatas.dropFirst(readTarget?.directory == true ? 1 : 0)
            let withheldChildPaths: Set<String> = plan.withheldIncomingOcIds.isEmpty
                ? []
                : Set(listedChildren.lazy.filter { plan.withheldIncomingOcIds.contains($0.ocId) }.map { $0.remotePath() })
            let childrenToMerge = withheldChildPaths.isEmpty
                ? listedChildren
                : listedChildren.filter { !plan.withheldIncomingOcIds.contains($0.ocId) }[...]
            let placedTarget = try readTarget.flatMap { target in
                try target.directory && (!preserveDeletedTarget || rows.itemMetadata(ocId: target.ocId, in: db)?.deleted != true) ? target : nil
            }

            // Keep a displaced folder's children separate before comparing the listed folder's children.
            if let placedTarget {
                try placement.parkDirectories(
                    at: placedTarget.serverUrl,
                    fileName: placedTarget.fileName,
                    otherThan: placedTarget.ocId,
                    in: db
                )
            }

            let storedChildren = try uploadedChildren(of: listing, in: db)
            let childRules = ListedChildRules(
                rules: rules,
                readStartedAt: readStartedAt,
                keepExistingDownloadState: keepExistingDownloadState,
                presentStoredRecoveryMetadata: !listing.fetchesDirectoryContents,
                presentsPendingUploadVersions: !persistDeletions,
                allowsDownloadRefresh: !recordVisit
            )
            let omissions = try omissions(
                from: updatedMetadatas,
                storedChildren: storedChildren,
                replacementFolderPaths: Set(childrenToMerge.lazy.filter(\.directory).map { $0.remotePath() }),
                plan: plan,
                childRules: childRules,
                of: listing,
                in: db
            )
            var children = try childChanges(
                from: childrenToMerge,
                storedChildren: storedChildren,
                listedWithoutStoredRow: listedWithoutStoredRow,
                plan: plan,
                childRules: childRules,
                in: db
            )
            children.reportedAsStored.formUnion(omissions.newerThanListing)

            // Recursive downloads publish the version from the listing that supplies their child paths.
            if listing.fetchesDirectoryContents, !children.reportedAsStored.isEmpty {
                throw NKError.staleRemoteRead
            }

            // Its placement moves the stored row of the folder read, so whether that row moves is taken first to report the move.
            let targetMoved = try placedTarget.map { target in
                try target.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue && rows.directoryMetadata(ocId: target.ocId, in: db).map { !$0.hasSameLocation(as: target) } == true
            } == true

            children.updated += plan.conflictCopies
            children.updated += try placeFolders(
                [placedTarget].compactMap(\.self) + children.movedFolders + children.created.filter(\.directory),
                reportedOtherwise: Set(childrenToMerge.map(\.ocId) + omissions.deletions.map(\.ocId)),
                in: db
            )

            var visitToRecord: String?
            if let readTarget {
                visitToRecord = try mergeTarget(readTarget, moved: targetMoved, of: listing, into: &children, in: db)
            }

            try store(children, omissions: omissions, plan: plan, of: listing, in: db)

            if let visitToRecord {
                try ItemMetadataRecord
                    .filter(key: visitToRecord)
                    .updateAll(db, ItemMetadataRecord.Columns.visitedDirectory.set(to: true))
            }

            // Use the stored locations so a deferred deletion keeps a parked folder at its holding name.
            let storedDeletions = try rows.itemMetadatas(ocIds: omissions.deletions.map(\.ocId), in: db)
            var changes = ChangeSet(
                created: children.created,
                updated: children.updated,
                deleted: omissions.deletions.map { candidate in
                    var metadata = storedDeletions[candidate.ocId]?.metadata ?? candidate
                    metadata.deleted = true
                    return metadata
                },
                alreadyDeletedOcIds: omissions.alreadyDeleted
            )
            changes.pendingMovePredecessors = plan.pendingMovePredecessors(movedUploads: Set(children.updated.lazy.filter(\.hasPendingUpload).map(\.ocId)))
            guard !isCancelled() else { throw CancellationError() }

            let retainedChildren = omissions.retained.union(storedChildren.lazy.filter {
                plan.withheldIncomingOcIds.contains($0.ocId) || withheldChildPaths.contains($0.remotePath())
            }.map(\.ocId))
            let hasUnpersistedOmissions = !persistDeletions
                && storedDeletions.values.contains { !$0.deleted && !$0.isLockFileOfLocalOrigin }
            let hasDeferredDeletions = !retainedChildren.isEmpty
                || !withheldChildPaths.isEmpty
                || !plan.discardedOriginalIds.isEmpty
                || hasUnpersistedOmissions
            let listedIds = Set(updatedMetadatas.map(\.ocId))
            changes.hasDeferredRemoteChanges = hasDeferredDeletions
                || children.hasDeferredRemoteChanges
                || storedChildren.contains { existing in
                    existing.hasPendingUpload && !listedIds.contains(existing.ocId) && !plan.movingOcIds.contains(existing.ocId)
                }
            changes.created = try rows.withStoredPins(changes.created, in: db)
            changes.updated = try rows.withStoredPins(changes.updated, in: db)
            guard !listing.fetchesDirectoryContents else { return try (rows.withStoredPins(updatedMetadatas, in: db), changes) }

            let reported = try reportedListing(
                updatedMetadatas,
                // An omitted child can still belong to this folder until its possible move is confirmed.
                reportedAsStored: children.reportedAsStored.union(retainedChildren),
                plan: plan,
                of: listing,
                in: db
            )
            guard !isCancelled() else { throw CancellationError() }
            return try (rows.withStoredPins(reported, in: db), changes)
        }
    }

    // MARK: - Reading what is stored

    /// - Throws: `NKError.staleRemoteRead` when another write moved a listed item since the listing was requested.
    private func refuseMovingBack(_ listed: [SendableItemMetadata], storedAtListingStart: (time: Date, paths: [String: String]), serverUrl: String, in db: Database) throws {
        let listedByOcId = Dictionary(
            listed.filter { storedAtListingStart.paths[$0.ocId] != nil }.map { ($0.ocId, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for chunk in Array(listedByOcId.keys).chunked(into: MetadataDatabase.inClauseChunkSize) {
            let writtenSince = try ItemMetadataRecord
                .filter(keys: chunk)
                .filter(
                    ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                        && ItemMetadataRecord.Columns.deleted == false
                        && !ItemMetadataRecord.syncedBefore(storedAtListingStart.time)
                )
                .fetchRecords(db, logger: logger)

            let movedAway = writtenSince.first { stored in
                guard let listed = listedByOcId[stored.ocId], let pathAtListingStart = storedAtListingStart.paths[stored.ocId] else {
                    return false
                }

                return !stored.hasSameRemotePath(as: pathAtListingStart) && !stored.hasSameLocation(as: listed)
            }

            if let movedAway {
                logger.info("Not writing a listing which would move back an item another write moved since the listing was requested.", [.item: movedAway.ocId, .url: serverUrl])
                throw NKError.staleRemoteRead
            }
        }
    }

    private func plan(for listed: [SendableItemMetadata], of listing: Listing, in db: Database) throws -> ListingMergePlan {
        let columns = ItemMetadataRecord.Columns.self
        let siblings = try ItemMetadataRecord
            .filter(
                columns.account == listing.account
                    && ItemMetadataRecord.hasServerUrl(equalTo: listing.parentPath, includingDescendants: false)
                    && columns.deleted == false
                    && columns.isLockFileOfLocalOrigin == false
            )
            .fetchRecords(db, logger: logger)
        let listedRows = try rows.itemMetadatas(ocIds: listed.map(\.ocId), in: db)
        let serverIds = ListingMergePlanner.serverIdsWithoutLiveRow(in: listed, listed: listedRows)

        let rowAtTarget = try ListingMergePlanner.target(of: listed, at: listing.parentPath).flatMap { target in
            try rows.itemMetadata(account: listing.account, locatedAtRemoteUrl: target.remotePath().precomposedStringWithCanonicalMapping, in: db)
        }

        let unansweredCreations = try listed.filter { try serverIds.contains($0.ocId) && rows.isCopyOfUnansweredCreation($0, in: db) }

        var planner = try ListingMergePlanner(
            listing: listed,
            serverUrl: listing.serverUrl,
            accountIdentifier: listing.account,
            account: account,
            stored: .init(
                siblings: siblings,
                listed: listedRows,
                conflictCopiesByServerId: rows.pendingConflictCopiesByServerId(account: listing.account, for: serverIds, in: db),
                atTarget: rowAtTarget,
                hasPendingUploads: rows.containsPendingUpload(below: listing.parentPath, account: listing.account, in: db),
                hasPendingUploadBelow: { try rows.containsPendingUpload(below: $0, account: listing.account, in: db) },
                heldBack: Set(unansweredCreations.map(\.ocId))
            ),
            readStartedAt: listing.readStartedAt,
            fetchingDirectoryContents: listing.fetchesDirectoryContents,
            presentsDownloadRenames: !listing.persistDeletions,
            rules: rules
        )
        return try planner.plan()
    }

    private func uploadedChildren(of listing: Listing, in db: Database) throws -> [ItemMetadataRecord] {
        try ItemMetadataRecord
            .filter(
                ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                    && ItemMetadataRecord.hasServerUrl(equalTo: listing.parentPath, includingDescendants: false)
                    && ItemMetadataRecord.Columns.account == listing.account
                    && ItemMetadataRecord.Columns.uploaded == true
            )
            .fetchRecords(db, logger: logger)
    }

    // MARK: - Deriving the changes

    /// The stored children which the listing no longer contains.
    private func omissions(
        from listed: [SendableItemMetadata],
        storedChildren: [ItemMetadataRecord],
        replacementFolderPaths: Set<String>,
        plan: ListingMergePlan,
        childRules: ListedChildRules,
        of listing: Listing,
        in db: Database
    ) throws -> Omissions {
        var omissions = Omissions()
        let listedIds = Set(listed.map(\.ocId))
        var missing: [ItemMetadataRecord] = []

        for stored in storedChildren where !listedIds.contains(stored.ocId) {
            switch childRules.decision(forUnlisted: stored, savesDeletions: listing.persistDeletions) {
                case .isNewerThanListing:
                    omissions.newerThanListing.insert(stored.ocId)
                case .staysForUpload, .isIgnored:
                    break
                case .refusesListing:
                    throw NKError.staleRemoteRead
                case .isMissing:
                    missing.append(stored)
                    logger.debug("Deleting item metadata during update.", [.item: stored.ocId])
            }
        }

        omissions.alreadyDeleted = Set(missing.filter(\.deleted).map(\.ocId))
        omissions.deletionTime = Date()
        for stored in missing {
            if plan.hasPendingUploads,
               stored.directory,
               !replacementFolderPaths.contains(stored.remotePath()),
               try rows.containsPendingUpload(below: stored.remotePath(), account: stored.account, in: db)
            {
                omissions.retained.insert(stored.ocId)
                continue
            }
            var metadata = stored.metadata
            metadata.deleted = true
            metadata.syncTime = omissions.deletionTime
            omissions.deletions.append(metadata)
        }
        return omissions
    }

    /// - Parameter listedWithoutStoredRow: IDs absent during the mount check. A concurrent write may have placed them elsewhere.
    /// - Throws: `NKError.staleRemoteRead` if a newer write makes a listed file unsafe to refresh, or a database error.
    private func childChanges(
        from listedChildren: ArraySlice<SendableItemMetadata>,
        storedChildren: [ItemMetadataRecord],
        listedWithoutStoredRow: Set<String>,
        plan: ListingMergePlan,
        childRules: ListedChildRules,
        in db: Database
    ) throws -> ChildChanges {
        var changes = ChildChanges()
        let storedHereByOcId = Dictionary(storedChildren.map { ($0.ocId, $0) }, uniquingKeysWith: { first, _ in first })

        // `inheritedKeepDownloaded` depends on the item only through (account, parent serverUrl); every
        // child of a folder shares one serverUrl, so cache per serverUrl to collapse N parent lookups
        // (each a DB query) to one per distinct parent.
        var inheritedKeepDownloadedByServerUrl: [String: Bool] = [:]

        // Rows of listed items stored outside the listed folder, fetched in one pass instead of once per item.
        let storedElsewhereByOcId = try rows.itemMetadatas(ocIds: listedChildren.map(\.ocId).filter { storedHereByOcId[$0] == nil }, in: db)

        for listed in listedChildren {
            let decision = try childRules.decision(
                for: listed,
                storedHere: storedHereByOcId[listed.ocId],
                storedElsewhere: storedElsewhereByOcId[listed.ocId],
                hasPlannedMove: plan.movingOcIds.contains(listed.ocId),
                hadNoRowBeforeRead: listedWithoutStoredRow.contains(listed.ocId)
            )
            if decision.reportsStoredRow {
                changes.reportedAsStored.insert(listed.ocId)
            }
            changes.hasDeferredRemoteChanges = changes.hasDeferredRemoteChanges || decision.hasDeferredChanges
            if decision.movesFolder {
                changes.movedFolders.append(listed)
            }

            switch decision.change {
                case .none:
                    logger.debug("Skipping item metadata update; same as existing, or still in transit.", [
                        .item: listed.ocId,
                        .eTag: listed.etag,
                        .name: listed.fileName,
                        .syncTime: listed.syncTime.description
                    ])
                case let .update(updated):
                    changes.updated.append(updated)
                    logger.debug("Updated existing item metadata.", [
                        .item: updated.ocId,
                        .eTag: updated.etag,
                        .name: updated.fileName,
                        .syncTime: updated.syncTime.description
                    ])
                case .create:
                    // Inherit the parent's "Always keep downloaded" flag so a file surfacing here via remote enumeration acquires the same pin as its already-pinned siblings.
                    var created = listed
                    if let cached = inheritedKeepDownloadedByServerUrl[listed.serverUrl] {
                        created.keepDownloaded = cached
                    } else {
                        let inherited = try rows.inheritedKeepDownloaded(for: listed, in: db)
                        inheritedKeepDownloadedByServerUrl[listed.serverUrl] = inherited
                        created.keepDownloaded = inherited
                    }
                    changes.created.append(created)
                    logger.debug("Created new item metadata during update.", [.item: listed.ocId])
            }
        }
        return changes
    }

    /// Merge the listed folder itself into the changes.
    ///
    /// - Parameter moved: Whether its stored row was at another path before the folders were placed.
    /// - Returns: The folder whose visit remains to be recorded.
    private func mergeTarget(_ listed: SendableItemMetadata, moved: Bool, of listing: Listing, into changes: inout ChildChanges, in db: Database) throws -> String? {
        var target = listed
        if target.directory, listing.recordVisit {
            target.visitedDirectory = true
        }

        guard let existing = try rows.itemMetadata(ocId: target.ocId, in: db) else {
            logger.info("Depth 1 read target is new.", [.item: target.ocId])
            target.keepDownloaded = try rows.inheritedKeepDownloaded(for: target, in: db)
            changes.created.insert(target, at: 0)
            return nil
        }

        // A folder fetch publishes a deleted directory only after its downloads succeed.
        let canUpdateTarget = !listing.preserveDeletedTarget || !existing.deleted

        if target.directory, !listing.recordVisit {
            target.visitedDirectory = existing.visitedDirectory
        }

        // `visitedDirectory` is local-only, so it takes no part in the remote-state
        // comparison and is recorded separately from the updates, which are also
        // the change set handed to the framework.
        let recordsVisit = canUpdateTarget && target.directory && listing.recordVisit && !existing.visitedDirectory

        target.keepPermissionsListedByParent(from: existing)

        if canUpdateTarget,
           existing.status == Status.normal.rawValue,
           moved || (!listing.persistDeletions && existing.deleted) || !existing.isInSameDatabaseStoreableRemoteState(target)
        {
            logger.info("Depth 1 read target changed.", [.item: target.ocId])
            changes.updated.insert(existing.mergingRemoteMetadata(
                target,
                preserveVisitedDirectory: false,
                preserveDownloadState: listing.keepExistingDownloadState,
                lock: .useIncoming,
                lockedVersion: rules.lockedVersion(of: existing.ocId)
            ), at: 0)
        }
        return recordsVisit ? target.ocId : nil
    }

    // MARK: - Writing

    /// Place the folders in order: the folder read first, so its own descendants are below it before its listed subfolders are placed. A moved folder takes its own descendants along, and a folder moved or created here first parks any other folder stored at its path.
    ///
    /// - Parameter reportedOtherwise: What is written as listed or deleted.
    /// - Returns: The moved descendants as stored once every folder is placed, unless one is reported otherwise or moved on by a later placement.
    private func placeFolders(_ folders: [SendableItemMetadata], reportedOtherwise: Set<String>, in db: Database) throws -> [SendableItemMetadata] {
        var movedDescendants: [SendableItemMetadata] = []
        for folder in folders {
            movedDescendants += try placement.placeDirectory(folder, in: db)
        }

        var reportedOcIds = reportedOtherwise
        let storedDescendants = try rows.itemMetadatas(ocIds: movedDescendants.map(\.ocId), in: db)
        return movedDescendants.compactMap { moved in
            storedDescendants[moved.ocId].flatMap { stored in
                !stored.deleted && stored.hasSameLocation(as: moved) && reportedOcIds.insert(moved.ocId).inserted ? stored.metadata : nil
            }
        }
    }

    private func store(_ changes: ChildChanges, omissions: Omissions, plan: ListingMergePlan, of listing: Listing, in db: Database) throws {
        // Evict any logical-address duplicates before persisting fresh
        // payloads, so an ocId rotation (or rename whose target collides
        // with a third row) does not leave two non-deleted siblings at
        // the same `(account, serverUrl, fileName)`.
        for metadata in changes.created + changes.updated {
            try rows.evictLogicalDuplicates(
                of: metadata,
                in: db,
                preservingOcIds: plan.movingOcIds,
                rejectInFlightEvictions: true,
                failedDownloadsReadStartedAt: listing.fetchesDirectoryContents ? nil : listing.readStartedAt
            )
        }

        // A working-set scan reconciles missing children after checking the other folders.
        if listing.persistDeletions {
            for chunk in omissions.deletions.map(\.ocId).chunked(into: MetadataDatabase.inClauseChunkSize) {
                try ItemMetadataRecord
                    .filter(keys: chunk)
                    .updateAll(
                        db,
                        ItemMetadataRecord.Columns.deleted.set(to: true),
                        ItemMetadataRecord.Columns.syncTime.set(to: omissions.deletionTime.timeIntervalSinceReferenceDate)
                    )
            }
        }

        for metadata in changes.updated + changes.created {
            let previous = try rows.itemMetadata(ocId: metadata.ocId, in: db)
            try ItemMetadataRecord(metadata).upsertRow(db)
            try ReportedMark.setUnseen(metadata, replacing: previous, in: db)
        }
    }

    // MARK: - Reporting

    /// The listing as File Provider gets it: without what waits, and with the stored rows in place of the listed ones where an upload is involved.
    private func reportedListing(
        _ listed: [SendableItemMetadata],
        reportedAsStored: Set<String>,
        plan: ListingMergePlan,
        of listing: Listing,
        in db: Database
    ) throws -> [SendableItemMetadata] {
        let listingParent = listing.parentPath.precomposedStringWithCanonicalMapping
        var storedChildren = try rows.itemMetadatas(ocIds: Array(reportedAsStored), in: db).filter { _, row in
            !row.deleted && row.serverUrl.precomposedStringWithCanonicalMapping == listingParent
        }
        var reported = listed.compactMap { item -> SendableItemMetadata? in
            guard !plan.withheldIncomingOcIds.contains(item.ocId) else { return nil }
            if reportedAsStored.contains(item.ocId) {
                return storedChildren.removeValue(forKey: item.ocId)?.metadata
            }
            return item
        }
        reported += storedChildren.values.map(\.metadata)

        // A refreshed rejection can become a pending copy during this merge.
        guard listed.first?.directory == true, plan.hasPendingUploads || !plan.conflictCopies.isEmpty else { return reported }

        let reportedIds = Set(reported.map(\.ocId))
        let localCopies = try ItemMetadataRecord
            .filter(
                ItemMetadataRecord.Columns.account == listing.account
                    && ItemMetadataRecord.hasServerUrl(equalTo: listing.parentPath, includingDescendants: false)
                    && ItemMetadataRecord.Columns.status == Status.uploadConflictCopy.rawValue
                    && ItemMetadataRecord.Columns.deleted == false
            )
            .order(ItemMetadataRecord.Columns.fileName)
            .fetchRecords(db, logger: logger)
            .filter { !reportedIds.contains($0.ocId) }
            .map(\.metadata)
        // Keep the target first and report pending renames before the server children.
        return Array(reported.prefix(1)) + localCopies + reported.dropFirst()
    }
}
