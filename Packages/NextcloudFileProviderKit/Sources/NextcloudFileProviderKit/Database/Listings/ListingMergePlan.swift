//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// Which rows a complete listing moves, and what waits for another listing.
struct ListingMergePlan {
    let movingOcIds: Set<String>
    /// For each item, the items that must leave its place first.
    let predecessors: [String: Set<String>]
    let hasPendingUploads: Bool
    let withheldIncomingOcIds: Set<String>
    let discardedOriginalIds: Set<String>
    let localCopyIdsByServerId: [String: String]
    let conflictCopies: [SendableItemMetadata]

    /// The moves that must reach the system in order, because a pending upload takes part in them.
    func pendingMovePredecessors(movedUploads pendingIds: Set<String>) -> [String: Set<String>] {
        var pendingMovePredecessors: [String: Set<String>] = [:]
        var relatedMoves = predecessors.compactMap { ocId, preceding in
            pendingIds.contains(ocId) || !pendingIds.isDisjoint(with: preceding) ? ocId : nil
        }
        while let ocId = relatedMoves.popLast() {
            guard pendingMovePredecessors[ocId] == nil,
                  let preceding = predecessors[ocId]
            else { continue }
            pendingMovePredecessors[ocId] = preceding
            relatedMoves.append(contentsOf: preceding)
        }
        return pendingMovePredecessors
    }

    /// Keep the synthetic item visible until the receipt's bytes are verified.
    static func listingMetadata(_ received: SendableItemMetadata, localCopyIdsByServerId: [String: String]) -> SendableItemMetadata {
        guard !received.directory, let localCopyId = localCopyIdsByServerId[received.ocId] else { return received }
        var metadata = received
        metadata.ocId = localCopyId
        return metadata
    }

    static func parentPath(of serverUrl: String) -> String {
        serverUrl.last == "/" ? String(serverUrl.dropLast()) : serverUrl
    }
}

/// Plans moves and deferrals for a complete listing. At a verified collision, schedules the local
/// conflict-copy rename ahead of the replacement that takes its name.
struct ListingMergePlanner {
    /// The rows that take part in the merge, read in the transaction that applies the plan.
    struct StoredRows {
        /// Live rows in the listed folder, without the lock files of this Mac.
        let siblings: [ItemMetadataRecord]
        let listed: [String: ItemMetadataRecord]
        /// Local conflict copies, by the server file their receipt names.
        let conflictCopiesByServerId: [String: ItemMetadataRecord]
        let atTarget: ItemMetadataRecord?
        let hasPendingUploads: Bool
        /// Whether an upload is pending below a path, asked for each folder another item would replace.
        let hasPendingUploadBelow: (String) throws -> Bool
        /// Listed files that are left out, as if they were not there yet.
        var heldBack = Set<String>()
    }

    private let listing: [SendableItemMetadata]
    private let listingWithLocalCopyIds: [SendableItemMetadata]
    private let target: SendableItemMetadata?
    private let parentPath: String
    private let accountIdentifier: String
    private let account: Account
    private let stored: StoredRows
    private let readStartedAt: Date?
    private let fetchingDirectoryContents: Bool
    private let presentsDownloadRenames: Bool
    private let rules: ListingRules
    private let localCopyIdsByServerId: [String: String]
    private let existingById: [String: ItemMetadataRecord]

    private var storedItemsByPath: [String: ItemMetadataRecord]
    private var listedItemsById: [String: SendableItemMetadata] = [:]
    private var listedIdsByPath: [String: String] = [:]
    private var discardedOriginalIds: Set<String>
    private var withheld = Set<String>()
    private var copies: [String: SendableItemMetadata] = [:]
    private var predecessors: [String: Set<String>] = [:]
    private var moves = Set<String>()

    /// - Parameters:
    ///   - listing: The complete server listing, including the directory metadata when available.
    ///   - serverUrl: The URL of the listed directory.
    ///   - accountIdentifier: The account whose directory is listed.
    ///   - readStartedAt: When the server read started. A newer local write takes precedence over the listing.
    ///   - fetchingDirectoryContents: Use the server's versions for a directory download and leave conflict recovery to enumeration.
    ///   - presentsDownloadRenames: Allow item enumeration to report a same-directory rename after a failed download without moving the stored item when the old name is free.
    init(
        listing: [SendableItemMetadata],
        serverUrl: String,
        accountIdentifier: String,
        account: Account,
        stored: StoredRows,
        readStartedAt: Date?,
        fetchingDirectoryContents: Bool,
        presentsDownloadRenames: Bool,
        rules: ListingRules
    ) {
        self.listing = listing
        self.accountIdentifier = accountIdentifier
        self.account = account
        self.stored = stored
        self.readStartedAt = readStartedAt
        self.fetchingDirectoryContents = fetchingDirectoryContents
        self.presentsDownloadRenames = presentsDownloadRenames
        self.rules = rules
        parentPath = ListingMergePlan.parentPath(of: serverUrl)
        target = Self.target(of: listing, at: parentPath)
        let localCopyIdsByServerId = stored.conflictCopiesByServerId.mapValues(\.ocId)
        self.localCopyIdsByServerId = localCopyIdsByServerId
        listingWithLocalCopyIds = listing.map { ListingMergePlan.listingMetadata($0, localCopyIdsByServerId: localCopyIdsByServerId) }
        var existingById = stored.listed
        for copy in stored.conflictCopiesByServerId.values {
            existingById[copy.ocId] = copy
        }
        self.existingById = existingById
        storedItemsByPath = Dictionary(
            stored.siblings.map { ($0.remotePath().precomposedStringWithCanonicalMapping, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // The original ID belongs to the local copy until File Provider receives the new ID.
        discardedOriginalIds = Set(listing.compactMap { incoming -> String? in
            guard let stored = existingById[incoming.ocId],
                  stored.account == accountIdentifier,
                  stored.isPendingConflictCopy,
                  !stored.deleted
            else { return nil }
            return incoming.ocId
        })
    }

    /// - Throws: `NKError.staleRemoteRead` when the listing contains conflicting identities or locations that cannot be safely reconciled, or an error of looking for pending uploads.
    mutating func plan() throws -> ListingMergePlan {
        try indexListing()
        withheld.formUnion(stored.heldBack)
        planConflictCopies()
        try planMoves()
        try planReplacements()
        try deferDependents()
        return ListingMergePlan(
            movingOcIds: moves,
            predecessors: predecessors,
            hasPendingUploads: stored.hasPendingUploads,
            withheldIncomingOcIds: withheld,
            discardedOriginalIds: discardedOriginalIds,
            localCopyIdsByServerId: localCopyIdsByServerId,
            conflictCopies: copies.values.filter { moves.contains($0.ocId) }
        )
    }

    // MARK: - What to read

    static func target(of listing: [SendableItemMetadata], at parentPath: String) -> SendableItemMetadata? {
        listing.first.flatMap { $0.directory && $0.hasSameRemotePath(as: parentPath) ? $0 : nil }
    }

    /// The listed files that can belong to a local conflict copy, because no live row has their identifier.
    static func serverIdsWithoutLiveRow(in listing: [SendableItemMetadata], listed: [String: ItemMetadataRecord]) -> Set<String> {
        Set(listing.lazy.filter { !$0.directory && listed[$0.ocId]?.deleted != false }.map(\.ocId))
    }

    // MARK: - Steps

    private mutating func indexListing() throws {
        for (incoming, received) in zip(listingWithLocalCopyIds, listing) where !discardedOriginalIds.contains(received.ocId) {
            if let previous = listedItemsById[incoming.ocId], !previous.hasSameLocation(as: incoming) {
                throw NKError.staleRemoteRead
            }
            let path = incoming.remotePath().precomposedStringWithCanonicalMapping
            if let occupant = listedIdsByPath[path], occupant != incoming.ocId {
                throw NKError.staleRemoteRead
            }
            listedItemsById[incoming.ocId] = incoming
            listedIdsByPath[path] = incoming.ocId
        }
    }

    private var canCreateConflictCopy: Bool {
        guard let target,
              !fetchingDirectoryContents,
              let readStartedAt,
              target.account == accountIdentifier
        else { return false }

        if target.ocId == NSFileProviderItemIdentifier.rootContainer.rawValue {
            return target.hasSameRemotePath(as: account.davFilesUrl)
                || account.matchesDAVResponsePath(parentPath, to: account.davFilesUrl, sourceMetadata: target)
        }
        guard let cached = existingById[target.ocId] else { return false }
        return cached.directory
            && !cached.deleted
            && cached.hasSameLocation(as: target)
            && cached.syncTime <= readStartedAt
    }

    private mutating func planConflictCopies() {
        let canCreateConflictCopy = canCreateConflictCopy
        let children = target == nil ? listing[...] : listing.dropFirst()
        var reservedNames = Set<String>()
        for (incoming, received) in zip(listingWithLocalCopyIds, listing) {
            let path = incoming.remotePath().precomposedStringWithCanonicalMapping
            guard let storedAtPath = storedItemsByPath[path] else { continue }
            // A hidden original still occupies the server name it shares with its local copy.
            let originalOccupiesCopyName = storedAtPath.isPendingConflictCopy && received.ocId == storedAtPath.ocId
            let differentItem = incoming.ocId != storedAtPath.ocId && !discardedOriginalIds.contains(received.ocId)
            guard originalOccupiesCopyName || differentItem,
                  storedAtPath.hasPendingUpload || storedAtPath.status == Status.uploadError.rawValue,
                  canCreateConflictCopy,
                  let readStartedAt,
                  incoming.serverUrl.precomposedStringWithCanonicalMapping == parentPath.precomposedStringWithCanonicalMapping,
                  !received.ocId.isEmpty,
                  !storedAtPath.directory,
                  !storedAtPath.isUpload || storedAtPath.uploadRecovery?.editReceipt != nil,
                  !rules.isBeingModified(storedAtPath.ocId),
                  !rules.isStaleConflictListing(for: storedAtPath, readStartedAt: readStartedAt),
                  storedAtPath.syncTime <= readStartedAt,
                  storedAtPath.isWorkingSetUploadLocation(of: account)
            else { continue }

            if reservedNames.isEmpty {
                reservedNames = Set((stored.siblings.map(\.fileName) + children.map(\.fileName)).map(ConflictCopyName.key))
            }
            let name = ConflictCopyName.make(storedAtPath.fileName, reserving: reservedNames)
            reservedNames.insert(ConflictCopyName.key(name))
            var copy = storedAtPath
            copy.becomeConflictCopy(named: name, at: Date())
            copies[storedAtPath.ocId] = copy.metadata
            if differentItem {
                predecessors[incoming.ocId, default: []].insert(storedAtPath.ocId)
            }
            if listedItemsById.removeValue(forKey: storedAtPath.ocId) != nil {
                discardedOriginalIds.insert(storedAtPath.ocId)
            }
        }
        moves = Set(copies.keys)
    }

    private mutating func planMoves() throws {
        for (ocId, incoming) in listedItemsById where !withheld.contains(ocId) {
            guard let existing = existingById[ocId], existing.account == accountIdentifier else { continue }
            let failedBeforeListing = rules.canMoveFailedDownload(existing, readStartedAt: readStartedAt)
            if existing.deleted {
                // A source listing may have tombstoned the failed download before this folder listed its new address.
                if failedBeforeListing, !fetchingDirectoryContents {
                    moves.insert(ocId)
                }
                continue
            }
            guard !existing.hasSameLocation(as: incoming) else { continue }
            let previousPath = existing.remotePath().precomposedStringWithCanonicalMapping
            storedItemsByPath[previousPath] = existing
            if rules.isStaleConflictListing(for: existing, readStartedAt: readStartedAt) {
                continue
            }
            if existing.hasPendingUpload {
                planMove(ofPendingUpload: existing, to: incoming)
            } else {
                if failedBeforeListing {
                    let sameFolder = existing.serverUrl == incoming.serverUrl
                    let oldNameStillFree = listedIdsByPath[previousPath] == nil
                    if sameFolder, fetchingDirectoryContents || (presentsDownloadRenames && oldNameStillFree) {
                        continue
                    }
                    guard !fetchingDirectoryContents else { throw NKError.staleRemoteRead }
                } else {
                    guard rules.canRefreshFromListing(existing, readStartedAt: readStartedAt),
                          readStartedAt.map({ existing.syncTime <= $0 }) != false
                    else { throw NKError.staleRemoteRead }
                }
                moves.insert(ocId)
            }
        }
    }

    private mutating func planMove(ofPendingUpload existing: ItemMetadataRecord, to incoming: SendableItemMetadata) {
        let ocId = existing.ocId
        if existing.isPendingConflictCopy {
            if let relocated = rules.relocatedFailedUpload(existing, to: incoming, readStartedAt: readStartedAt, movingAcceptedConflictCopy: true) {
                copies[ocId] = relocated
                moves.insert(ocId)
            } else {
                withheld.insert(ocId)
            }
        } else {
            let allowsAbandonedUpload = existing.isUpload
                && target != nil
                && readStartedAt != nil
                && !fetchingDirectoryContents
                && !rules.isBeingModified(ocId)
            let moved = rules.reconcileRejectedUpload(existing, to: incoming, keepExistingDownloadState: true, readStartedAt: readStartedAt)
                ?? rules.relocatedFailedUpload(
                    existing,
                    to: incoming,
                    readStartedAt: readStartedAt,
                    allowsAbandonedUpload: allowsAbandonedUpload
                )
            if moved != nil {
                moves.insert(ocId)
            } else {
                withheld.insert(ocId)
            }
        }
    }

    private mutating func planReplacements() throws {
        for (ocId, incoming) in listedItemsById where !withheld.contains(ocId) {
            let path = incoming.remotePath().precomposedStringWithCanonicalMapping
            let storedAtPath = storedItemsByPath[path] ?? (target?.ocId == ocId ? stored.atTarget : nil)
            guard let storedAtPath, storedAtPath.ocId != ocId, !storedAtPath.deleted, storedAtPath.account == accountIdentifier else { continue }
            if moves.contains(storedAtPath.ocId) {
                predecessors[ocId, default: []].insert(storedAtPath.ocId)
                continue
            }
            let protectsDescendant = try storedAtPath.directory && stored.hasPendingUploadBelow(path)
            if storedAtPath.hasPendingUpload || storedAtPath.status == Status.uploadError.rawValue || protectsDescendant {
                if target?.ocId == ocId {
                    throw NKError.staleRemoteRead
                }
                withheld.insert(ocId)
            } else if withheld.contains(storedAtPath.ocId) || !storedAtPath.directory || !incoming.directory {
                if storedAtPath.status != Status.normal.rawValue {
                    guard !fetchingDirectoryContents, rules.canMoveFailedDownload(storedAtPath, readStartedAt: readStartedAt) else {
                        throw NKError.staleRemoteRead
                    }
                }
            }
        }
    }

    /// An item whose move was deferred still occupies its old path. Defer items that need that path.
    private mutating func deferDependents() throws {
        var pending = Array(withheld.subtracting(copies.keys))
        while let id = pending.popLast() {
            moves.remove(id)
            for (dependent, required) in predecessors where required.contains(id) && withheld.insert(dependent).inserted {
                pending.append(dependent)
            }
        }
        if let target, withheld.contains(target.ocId) {
            throw NKError.staleRemoteRead
        }
    }
}
