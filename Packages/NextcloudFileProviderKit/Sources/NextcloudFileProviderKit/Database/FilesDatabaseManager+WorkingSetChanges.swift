//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB

public extension FilesDatabaseManager {
    ///
    /// Return metadata for materialized file provider items.
    ///
    /// - Parameters:
    ///     - account: The account identifier to filter by.
    ///
    /// - Returns: An array of sendable metadata objects, or `nil` when the database could not be read. An empty array means nothing is materialized; `nil` must not be taken for that.
    ///
    func materialisedItemMetadatas(account _: String) -> [SendableItemMetadata]? {
        database.read("Could not fetch the materialized item metadata.") { db in
            try ItemMetadataRecord
                .filter(ItemMetadataRecord.isMaterialised)
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        }
    }

    ///
    /// One page of the live materialized items, ordered by identifier, and the identifier to go on after.
    ///
    /// Reads the rows of the page only, and an item which goes meanwhile does not move another one between pages.
    ///
    /// - Returns: `nil` when the database could not be read.
    ///
    func materialisedItemPage(after identifier: String?, limit: Int) -> (items: [SendableItemMetadata], next: String?)? {
        database.read("Could not fetch a page of the materialized item metadata.") { db in
            var materialised = ItemMetadataRecord.filter(ItemMetadataRecord.isMaterialised && ItemMetadataRecord.Columns.deleted == false)
            if let identifier {
                materialised = materialised.filter(ItemMetadataRecord.Columns.ocId > identifier)
            }
            // The identifiers first, so that a row which cannot be decoded does not end the pages.
            let identifiers = try materialised
                .select(ItemMetadataRecord.Columns.ocId, as: String.self)
                .order(ItemMetadataRecord.Columns.ocId)
                .limit(limit + 1)
                .fetchAll(db)
            let page = Array(identifiers.prefix(limit))
            let items = try ItemMetadataRecord
                .filter(page.contains(ItemMetadataRecord.Columns.ocId))
                .order(ItemMetadataRecord.Columns.ocId)
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
            return (items, identifiers.count > limit ? page.last : nil)
        }
    }

    ///
    /// Look up the not yet synchronized changes and deletions in the materialized items since the last given synchronization time.
    ///
    /// A materialized row changed after `date` is reported as updated only while the system has not received its current state, that is while its `revision` is newer than the mark `markReported(_:unless:)` keeps; the direct children of every such directory are reported under the same rule. A row changed after `date` which the system holds an older state of is reported too, also outside the materialized set. Deletions are reported regardless of the mark. A write which changes state the system must learn about through enumeration therefore stamps a `syncTime` after `date`, or is followed by a hand-over which marks the row.
    ///
    /// - Parameters:
    ///     - date: All items with a synchronization time later than this are considered. A date later than now comes from an anchor handed out before the clock was set back; rows written since are stamped before it, so every item is considered.
    ///
    /// - Returns: Locally changed items in the working set grouped by "updated" and "deleted", or `nil` when the database could not be read.
    ///
    func pendingWorkingSetChanges(since date: Date) -> (updated: [SendableItemMetadata], deleted: [SendableItemMetadata])? {
        logger.debug("Gathering pending working set changes...")
        let changedAfter = date > Date() ? Date.distantPast : date

        return database.read("Could not gather pending working set changes.") { db in
            // Every materialized row changed after the anchor: the directories among them are expanded whether the system has their own state or not, because a child may be pending while its directory is not.
            // Rows the system holds an outdated state of are reported wherever they are, as nothing else reaches a row outside the materialized set once its parent's stamp is behind the anchor. They are not expanded.
            let unreportedKey = "unreported"
            let materialisedKey = "materialised"
            let pendingRows = try Row.fetchCursor(
                db,
                ItemMetadataRecord
                    .filter(ItemMetadataRecord.syncedAfter(changedAfter) && (ItemMetadataRecord.isMaterialised || ItemMetadataRecord.hasOutdatedReportedState))
                    .select(AllColumns(), ItemMetadataRecord.hasUnreportedState.forKey(unreportedKey), ItemMetadataRecord.isMaterialised.forKey(materialisedKey))
            )
            var updatedItems: [SendableItemMetadata] = []
            var deletedItems: [SendableItemMetadata] = []
            var directoriesToExpand: [SendableItemMetadata] = []

            while let row = try pendingRows.next() {
                guard let record = ItemMetadataRecord.decode(row, logger: logger) else {
                    continue
                }

                let metadata = record.metadata

                if record.deleted {
                    deletedItems.append(metadata)
                    logger.debug("Found deleted item.", [.item: metadata.ocId, .name: metadata.fileName])
                    continue
                }

                if record.directory, row[materialisedKey] as Bool {
                    directoriesToExpand.append(metadata)
                }

                // The system synthesises the root container and never receives its row, so the row is expanded but not reported.
                guard record.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue else {
                    continue
                }

                if row[unreportedKey] as Bool {
                    updatedItems.append(metadata)
                    logger.debug("Found updated item.", [.item: metadata.ocId, .name: metadata.fileName])
                }
            }

            var updatedItemIdentifiers = Set(updatedItems.map(\.ocId))
            var deletedItemIdentifiers = Set(deletedItems.map(\.ocId))

            // Look for changed children
            for serverUrl in directoriesToExpand.map({ $0.remotePath() }) {
                let children = try ItemMetadataRecord
                    .filter(
                        ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: false)
                            && ItemMetadataRecord.syncedAfter(changedAfter)
                            && (ItemMetadataRecord.Columns.deleted == true || ItemMetadataRecord.hasUnreportedState)
                    )
                    .fetchRecords(db, logger: logger)

                for child in children where child.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue {
                    let sendableMetadata = child.metadata

                    if child.deleted {
                        guard deletedItemIdentifiers.contains(child.ocId) == false else {
                            continue
                        }

                        deletedItemIdentifiers.insert(child.ocId)
                        deletedItems.append(sendableMetadata)
                        logger.debug("Appended deleted item to working set changes.", [.item: child.ocId, .url: serverUrl])
                    } else {
                        guard updatedItemIdentifiers.contains(child.ocId) == false else {
                            continue
                        }

                        updatedItemIdentifiers.insert(child.ocId)
                        updatedItems.append(sendableMetadata)
                        logger.debug("Appended updated item to working set changes.", [.item: child.ocId, .url: serverUrl])
                    }
                }
            }

            // Look for deleted children recursively. Only rows marked deleted themselves are reported, as a deletion keeps a pending upload live. A folder parked at a holding path keeps its children for the placement to come, so it is reported alone. A deleted directory whose name a live directory took was recreated: what is below the name now belongs to the new directory.
            for deletedDirectory in deletedItems.filter(\.directory) where !deletedDirectory.isAtHoldingPath {
                guard try !rows.isRecreated(deletedDirectory, in: db) else {
                    continue
                }

                let serverUrl = deletedDirectory.remotePath()
                let children = try ItemMetadataRecord
                    .filter(
                        ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: true)
                            && ItemMetadataRecord.syncedAfter(changedAfter)
                            && ItemMetadataRecord.Columns.deleted == true
                    )
                    .fetchRecords(db, logger: logger)

                for child in children {
                    guard child.isLockFileOfLocalOrigin == false else {
                        logger.info("Excluding item from deletion because it is a lock file from local origin.", [.item: child.ocId, .name: child.fileName])
                        continue
                    }

                    guard !deletedItemIdentifiers.contains(child.ocId) else {
                        continue
                    }

                    deletedItemIdentifiers.insert(child.ocId)
                    deletedItems.append(child.metadata)
                    logger.debug("Appended deleted item to working set changes.", [.item: child.ocId, .url: serverUrl])
                }
            }

            return (updatedItems, deletedItems)
        }
    }
}
