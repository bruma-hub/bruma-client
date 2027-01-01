//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import GRDB

extension FilesDatabaseManager {
    /// Records that the provider returned `.excludedFromSync` for an item.
    ///
    /// The marker is stored separately from item metadata so remote enumeration and
    /// materialization updates cannot overwrite it before the system calls `deleteItem`.
    ///
    /// - Parameter ocId: The file provider item identifier to mark.
    /// - Returns: `true` when the marker was stored successfully.
    @discardableResult
    func markItemAsExcludedFromSync(ocId: String) -> Bool {
        database.write("Could not mark item as excluded from sync.", [.item: ocId]) { db in
            try ExcludedFromSyncItemRecord(ocId: ocId).upsert(db)
            return true
        } ?? false
    }

    /// Returns whether an item is awaiting the deletion callback caused by `.excludedFromSync`.
    ///
    /// Throws when the database cannot be read, so a caller about to delete on the server can refuse instead of treating an excluded item as an ordinary deletion.
    ///
    func excludedFromSyncMarkerExists(ocId: String) throws -> Bool {
        try database.reading { db in
            try ExcludedFromSyncItemRecord.exists(db, key: ocId)
        }
    }

    /// Removes the durable exclusion marker after local metadata deletion succeeds.
    /// - Parameter ocId: The file provider item identifier whose marker should be removed.
    /// - Returns: `true` when the marker was removed successfully or was already absent.
    @discardableResult
    func removeExcludedFromSyncMarker(ocId: String) -> Bool {
        database.write("Could not remove excluded-from-sync marker.", [.item: ocId]) { db in
            _ = try ExcludedFromSyncItemRecord.deleteOne(db, key: ocId)
            return true
        } ?? false
    }
}
