//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import GRDB
import NextcloudCapabilitiesKit

extension FilesDatabaseManager {
    ///
    /// Keep what the server said it can do, and have the items handed to macOS again when that changed what their menus offer.
    ///
    /// - Returns: Whether items have to be handed over again.
    ///
    func noteServerFeatures(_ capabilities: Capabilities) -> Bool {
        let canLock = capabilities.files?.locking != nil
        let canShare = capabilities.filesSharing?.apiEnabled == true
        let before = (canLock: domainDefaults.serverCanLock, canShare: domainDefaults.serverCanShare)
        guard (canLock, canShare) != before else { return false }

        // Set first, so that an item read for the new report has the new values.
        domainDefaults.serverCanLock = canLock
        domainDefaults.serverCanShare = canShare
        let stamped: Int? = database.write("Could not report the items with what the server can do now.") { db in
            try Self.stampForAnotherReport(ItemMetadataRecord.filter(ItemMetadataRecord.Columns.deleted == false), in: db)
        }

        guard stamped != nil else {
            domainDefaults.serverCanLock = before.canLock
            domainDefaults.serverCanShare = before.canShare
            return false
        }

        return true
    }
}
