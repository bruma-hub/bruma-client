//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
import GRDB

///
/// What the working-set scan remembers between passes and asks while it walks.
///
/// `scannedRemoteState` is the etag and permissions of a directory, as its parent's listing reports them, at the moment the scan had reconciled everything materialized below it. The parent's listing is the view the walk decides by, and it is not the directory's own: the server rewrites a mount point's permissions in the parent's listing (`View::getDirectoryContent()` adds or removes update and delete for mount points), so a state taken from the directory's own listing never matches for shares, group folders and app mounts. The state is written by the scan, and by the item enumeration of a directory below which nothing is left for the scan to descend into; every other writer of a directory's etag (item pages of its parent, action replies, the materialized-item mirror) stores the etag without looking below the directory, so the stored etag cannot stand in for "subtree reconciled". A listing which fails forgets the state of the directory and its ancestors, so the next pass descends there again, and so does the first visit of a directory which its own listing does not reconcile, or a folder macOS creates or offers again, for its ancestors.
///
extension FilesDatabaseManager {
    /// The mount types the server reports for every item on an external storage; one whose credentials are kept in the session reports `external-session`.
    static let externalMountTypes: Set<String> = ["external", "external-session"]

    /// The remote state the working-set scan compares a directory against, built from what its parent's listing reports.
    static func scanRemoteState(of metadata: SendableItemMetadata) -> String {
        "\(metadata.etag)|\(metadata.permissions)"
    }

    /// The remembered states of the given directories, keyed by identifier and leaving out the ones never reconciled, or `nil` when the read fails.
    func scannedRemoteStates(ocIds: [String]) -> [String: String]? {
        database.read("Could not read which of the directories the working-set scan reconciled.") { db in
            var states: [String: String] = [:]
            for chunk in ocIds.chunked(into: MetadataDatabase.inClauseChunkSize) {
                let rows = try Row.fetchCursor(
                    db,
                    ItemMetadataRecord
                        .select(ItemMetadataRecord.Columns.ocId, ItemMetadataRecord.scannedRemoteStateColumn)
                        .filter(chunk.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.scannedRemoteStateColumn != nil)
                )
                while let row = try rows.next() {
                    states[row[0]] = row[1]
                }
            }
            return states
        }
    }

    /// The remembered states of every directory the scan reconciled, keyed by identifier, or `nil` when the read fails.
    func scannedRemoteStates() -> [String: String]? {
        database.read("Could not read which directories the working-set scan reconciled.") { db in
            var states: [String: String] = [:]
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT ocId, scannedRemoteState FROM itemMetadata WHERE directory = 1 AND scannedRemoteState IS NOT NULL"
            )

            while let row = try rows.next() {
                states[row[0]] = row[1]
            }

            return states
        }
    }

    ///
    /// Remember the directories a pass reconciled and forget the ones whose listing failed, in one relaxed write.
    ///
    /// A lost write costs one extra pass over those directories, never state, so the write is relaxed.
    ///
    func recordScannedRemoteStates(_ states: [String: String], forgetting forgottenOcIds: Set<String>) {
        guard !states.isEmpty || !forgottenOcIds.isEmpty else {
            return
        }

        database.write("Could not record which directories the working-set scan reconciled.", durability: .relaxed) {
            try Self.recordScannedRemoteStates(states, forgetting: forgottenOcIds, in: $0)
        }
    }

    /// Forget the states of the given directories, also the ones a running pass has not recorded yet.
    func forgetScannedRemoteStates(ocIds: Set<String>) {
        // Noted first, so that a pass recording in between either leaves them out or is overwritten here.
        workingSetScanProgress.noteForgottenStates(of: ocIds)
        recordScannedRemoteStates([:], forgetting: ocIds)
    }

    private static func recordScannedRemoteStates(_ states: [String: String], forgetting forgottenOcIds: Set<String>, in db: Database) throws {
        for chunk in Array(forgottenOcIds).chunked(into: MetadataDatabase.inClauseChunkSize) {
            try ItemMetadataRecord
                .filter(chunk.contains(ItemMetadataRecord.Columns.ocId))
                .updateAll(db, ItemMetadataRecord.scannedRemoteStateColumn.set(to: nil))
        }

        let statement = try db.cachedStatement(sql: "UPDATE itemMetadata SET scannedRemoteState = ? WHERE ocId = ?")
        for (ocId, state) in states where !forgottenOcIds.contains(ocId) {
            try statement.execute(arguments: [state, ocId])
        }
    }

    ///
    /// Remember what a pass reconciled, and forget every state above a directory which was visited without any pass having listed it since.
    ///
    /// With such a state the next pass would skip the directory, whether this pass went by it before the visit or an earlier one did. Looking for the visits in the transaction which writes the states covers every order and every way a directory becomes visited.
    ///
    /// - Parameters:
    ///   - pass: The number of the pass. Directories whose states were forgotten since it began count as not listed.
    ///   - coveredOcIds: The directories this pass or an earlier one listed.
    /// - Returns: Whether there is no such directory.
    ///
    func recordPass(_ pass: Int, reconciled states: [String: String], forgetting forgottenOcIds: Set<String>, covering coveredOcIds: Set<String>) -> Bool {
        let failure: LogText = "Could not record which directories the working-set scan reconciled."
        if states.isEmpty, forgottenOcIds.isEmpty {
            let missed = database.read(failure) { try unlistedVisits(covering: coveredOcIds.subtracting(workingSetScanProgress.forgottenStates(since: pass)), in: $0) }
            guard let missed, !missed.isEmpty else { return missed != nil }
        }

        return database.write(failure, durability: .relaxed) { db in
            let forgottenMeanwhile = workingSetScanProgress.forgottenStates(since: pass)
            try Self.recordScannedRemoteStates(states, forgetting: forgottenOcIds.union(forgottenMeanwhile), in: db)
            let missed = try unlistedVisits(covering: coveredOcIds.subtracting(forgottenMeanwhile), in: db)
            try Self.forgetStates(above: missed, in: db)
            return missed.isEmpty
        } ?? false
    }

    /// Without the ones a pass never lists: in the trash, waiting at a holding path, or in a directory named like a lock file.
    private func unlistedVisits(covering coveredOcIds: Set<String>, in db: Database) throws -> [ItemMetadataRecord] {
        try ItemMetadataRecord
            .filter(
                ItemMetadataRecord.isUnreconciledVisit
                    && ItemMetadataRecord.Columns.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                    && ItemMetadataRecord.Columns.urlBase == account.serverUrl
                    && ItemMetadataRecord.Columns.userId == account.id
                    && !ItemMetadataRecord.hasServerUrl(equalTo: account.trashUrl, includingDescendants: true)
            )
            .fetchAll(db)
            .filter { directory in
                let path = directory.remotePath()
                return !coveredOcIds.contains(directory.ocId)
                    && !path.contains(FolderPlacement.holdingNameSeparator)
                    && !path.split(separator: "/").contains { isLockFileName(String($0)) }
            }
    }

    /// Reads every directory once, however many there are of either kind.
    private static func forgetStates(above directories: [ItemMetadataRecord], in db: Database) throws {
        guard !directories.isEmpty else { return }

        var pathsAbove = Set<String>()
        for directory in directories {
            var path = directory.normalizedServerUrl[...]
            while pathsAbove.insert(String(path)).inserted, let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) {
                path = path[..<slash]
            }
        }

        var ocIds = Set<String>()
        let rows = try Row.fetchCursor(
            db,
            sql: "SELECT ocId, normalizedServerUrl, normalizedFileName FROM itemMetadata WHERE directory = 1 AND scannedRemoteState IS NOT NULL"
        )
        while let row = try rows.next() {
            let serverUrl: String = row[1]
            let fileName: String = row[2]
            if pathsAbove.contains(serverUrl + "/" + fileName) {
                ocIds.insert(row[0])
            }
        }
        try recordScannedRemoteStates([:], forgetting: ocIds, in: db)
    }

    /// The next search descends to the directory again, whatever the state of the directories above it. A pass cannot tell that by itself when the directory has a state from before.
    func forgetReconciledAncestors(of directory: SendableItemMetadata, includingDirectory: Bool = false) {
        var ancestorOcIds: Set<String> = includingDirectory ? [directory.ocId] : []
        var ancestor = storedParent(of: directory)

        while let current = ancestor, current.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue, ancestorOcIds.insert(current.ocId).inserted {
            ancestor = storedParent(of: current)
        }

        recordScannedRemoteStates([:], forgetting: ancestorOcIds)
    }

    func storedParent(of directory: SendableItemMetadata) -> SendableItemMetadata? {
        // The root container row is not addressed by its URL.
        if directory.serverUrl == account.davFilesUrl {
            return itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)
        }

        return itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: directory.serverUrl)
    }

    ///
    /// Remember the enumerated state when no descendant visit or direct child upload needs reconciliation.
    ///
    /// The enumeration decides by reads made before this write, and the first visit of a directory below forgets the states of its ancestors only after the visit is stored. A visit stored in between is found here, so the state is not recorded after that forgetting.
    ///
    /// - Returns: Whether the state was recorded.
    ///
    func recordEnumeratedDirectoryState(_ state: String, of directory: SendableItemMetadata) -> Bool {
        database.write("Could not record which directory an item enumeration reconciled.", [.item: directory.ocId], durability: .relaxed) { db in
            let serverUrl = directory.remotePath()
            let holdsUnreconciledVisit = try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: true)
                        && ItemMetadataRecord.isUnreconciledVisit
                )
                .limit(1)
                .fetchCount(db) > 0

            guard !holdsUnreconciledVisit else {
                return false
            }

            // Earlier pages may have left these children at their pre-upload version.
            let uploadsReconciled = try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: false)
                        && ItemMetadataRecord.Columns.account == directory.account
                        && (ItemMetadataRecord.hasPendingUpload
                            || (ItemMetadataRecord.Columns.deleted == false
                                && ItemMetadataRecord.Columns.status == Status.uploadError.rawValue))
                )
                .isEmpty(db)
            guard uploadsReconciled else {
                return false
            }

            try ItemMetadataRecord
                .filter(key: directory.ocId)
                .updateAll(db, ItemMetadataRecord.scannedRemoteStateColumn.set(to: state))
            return true
        } ?? false
    }

    ///
    /// Undo the tombstones a pass wrote for the given items, so a pass which stopped early does not report as deleted what may have moved into a part it did not reach.
    ///
    /// A row the system had right before its tombstone keeps its mark across the revive, so the derivation does not report it again.
    ///
    /// - Returns: Whether the write succeeded.
    ///
    func reviveTombstones(ocIds: [String]) -> Bool {
        guard !ocIds.isEmpty else {
            return true
        }

        return database.write("Could not revive the tombstones of a pass which stopped early.", durability: .relaxed) { db in
            for chunk in ocIds.chunked(into: MetadataDatabase.inClauseChunkSize) {
                try ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.Columns.deleted == true)
                    .updateAll(db, ItemMetadataRecord.Columns.deleted.set(to: false))

                // The tombstone and the revive are the only revisions since the row was reported.
                try ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.reportedRevisionColumn == ItemMetadataRecord.revisionColumn - 2)
                    .updateAll(db, ItemMetadataRecord.reportedRevisionColumn.set(to: ItemMetadataRecord.revisionColumn))
            }
            return true
        } ?? false
    }

    /// Whether a live materialized item is stored anywhere below the directory at `remotePath`, or `nil` when the read fails.
    func hasMaterialisedItem(below remotePath: String) -> Bool? {
        database.read("Could not look for materialized items below a directory.", [.url: remotePath]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasServerUrl(equalTo: remotePath, includingDescendants: true)
                        && ItemMetadataRecord.isMaterialised
                        && ItemMetadataRecord.Columns.deleted == false
                )
                .limit(1)
                .fetchCount(db) > 0
        }
    }

    /// Whether a live materialized item of `account` is stored outside its trash, or `nil` when the read fails. Rows are matched by the account they came from, not by its files root, because a row can carry the DAV base as the response parser normalized it.
    func hasMaterialisedItem(of account: Account) -> Bool? {
        database.read("Could not look for materialized items.", [.url: account.davFilesUrl]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.urlBase == account.serverUrl
                        && ItemMetadataRecord.Columns.userId == account.id
                        && !ItemMetadataRecord.hasServerUrl(equalTo: account.trashUrl, includingDescendants: true)
                        && ItemMetadataRecord.isMaterialised
                        && ItemMetadataRecord.Columns.deleted == false
                )
                .limit(1)
                .fetchCount(db) > 0
        }
    }

    /// Whether any live row of `account` is on an external storage, or `nil` when the read fails. Without one, no directory has to be looked through for one.
    func hasExternalStorage(of account: Account) -> Bool? {
        database.read("Could not look for external storages.", [.url: account.davFilesUrl]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.urlBase == account.serverUrl
                        && ItemMetadataRecord.Columns.userId == account.id
                        && Self.externalMountTypes.contains(ItemMetadataRecord.Columns.mountType)
                        && ItemMetadataRecord.Columns.deleted == false
                )
                .limit(1)
                .fetchCount(db) > 0
        }
    }

    /// Whether a live row of an external storage is stored anywhere below the directory at `remotePath`, or `nil` when the read fails. Every item inside such a mount carries the mount type, so a visited directory or a downloaded file inside one is found.
    func hasExternalStorage(below remotePath: String) -> Bool? {
        database.read("Could not look for external storages below a directory.", [.url: remotePath]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasServerUrl(equalTo: remotePath, includingDescendants: true)
                        && Self.externalMountTypes.contains(ItemMetadataRecord.Columns.mountType)
                        && ItemMetadataRecord.Columns.deleted == false
                )
                .limit(1)
                .fetchCount(db) > 0
        }
    }

    /// Whether a live directory with another identifier occupies the logical address, as after a delete and re-create under the same name, or `nil` when the read fails.
    func liveDirectoryOccupies(serverUrl: String, fileName: String, otherThan ocId: String) -> Bool? {
        liveItemOccupies(serverUrl: serverUrl, fileName: fileName, otherThan: ocId, directoriesOnly: true)
    }

    /// Whether a live item with another identifier occupies the logical address, a file as well as a directory unless `directoriesOnly`, or `nil` when the read fails.
    func liveItemOccupies(serverUrl: String, fileName: String, otherThan ocId: String, directoriesOnly: Bool = false) -> Bool? {
        database.read("Could not look up the occupant of a logical address.", [.url: serverUrl, .name: fileName]) { db in
            try rows.liveItemOccupies(serverUrl: serverUrl, fileName: fileName, otherThan: ocId, directoriesOnly: directoriesOnly, in: db)
        }
    }
}
