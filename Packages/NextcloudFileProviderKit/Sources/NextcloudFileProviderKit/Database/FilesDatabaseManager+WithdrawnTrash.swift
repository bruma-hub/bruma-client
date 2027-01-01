//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

extension FilesDatabaseManager {
    ///
    /// Have macOS told once of every item it knows without the right to delete, so that it offers to trash none of them.
    ///
    /// macOS keeps what an item allowed until the item is reported again. A new store version would have it read everything again instead.
    ///
    func withdrawTrashOnce(_ defaults: FileProviderDomainDefaults) {
        guard !defaults.hasWithdrawnTrash else { return }
        let withdrawn = database.write("Could not report the items that cannot be trashed.") { db in
            // The server's trash lists no permissions.
            let lacksRight = ItemMetadataRecord.Columns.permissions != "" && !ItemMetadataRecord.Columns.permissions.like("%D%")
            return try ItemMetadataRecord
                .filter(lacksRight && ItemMetadataRecord.Columns.deleted == false && ItemMetadataRecord.reportedRevisionColumn != nil)
                .updateAll(
                    db,
                    ItemMetadataRecord.reportedRevisionColumn.set(to: ItemMetadataRecord.otherStateReportedRevision),
                    ItemMetadataRecord.Columns.syncTime.set(to: Date().timeIntervalSinceReferenceDate)
                )
        }
        if let withdrawn {
            defaults.hasWithdrawnTrash = true
            logger.info("Reporting the items that cannot be trashed again.", [.name: "\(withdrawn) item(s)"])
        }
    }
}
