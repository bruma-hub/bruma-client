//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudKit

///
/// What the user cannot have seen in a folder when he deleted it.
///
/// macOS names the version the deleted folder had then. When the server has another one, the database can tell this Mac's own changes from those of others: macOS got what it listed itself and what it changed, and both set the mark in `reportedRevision`. A change of somebody else, found by a listing, has no mark or ``ReportedMark/unseen``. That macOS received it later in a batch of changes proves nothing, because it also receives changes below a folder whose deletion waits.
///
extension FilesDatabaseManager {
    /// Whether somebody else added or changed something below the folder that macOS did not have when it was deleted. Nil when that cannot be read.
    func holdsUnseenChange(below folder: SendableItemMetadata) -> Bool? {
        database.read("Could not look for changes the user did not see.", [.item: folder.ocId]) { db in
            let columns = ItemMetadataRecord.Columns.self
            // A file whose edit runs or waits here is on the server too. A new file and a conflict copy are not.
            let isOnServer = (columns.uploaded == true || columns.etag != "") && columns.status != Status.uploadConflictCopy.rawValue
            let isChanged = ItemMetadataRecord.reportedRevisionColumn == ReportedMark.unseen
            let isNew = ItemMetadataRecord.reportedRevisionColumn == nil && (columns.fileProviderContentVersion == nil || !ReportedMark.hasVersionOfOwnUpload)
            return try ItemMetadataRecord
                .filter(columns.account == folder.account && ItemMetadataRecord.hasServerUrl(equalTo: folder.remotePath(), includingDescendants: true))
                .filter(columns.deleted == false && columns.isLockFileOfLocalOrigin == false)
                .filter(isOnServer && (isChanged || isNew))
                .fetchRecords(db, logger: logger)
                // macOS has a package as one item, whose own row tells.
                .contains { !$0.metadata.isInsidePackage(of: account) }
        }
    }
}

extension ItemMetadata {
    /// The version of the contents macOS gets with this item.
    var contentVersion: String {
        fileProviderContentVersion ?? etag
    }

    ///
    /// Whether this state from the server has something of somebody else, compared with the row before.
    ///
    /// Uploads of this Mac also change the version of an opened folder, so there only its contents tell. They reach neither a folder that is not open nor a package.
    ///
    func isUnseenChange(of previous: some ItemMetadata) -> Bool {
        guard previous.hasSameLocation(as: self), !previous.deleted else { return true }
        guard !previous.etag.isEmpty, contentVersion != previous.contentVersion else { return false }
        guard directory else {
            return previous.uploadRecovery?.editReceipt.map { !lists(digest: $0.digest) } ?? true
        }
        // The trash lists other versions of folders than the server has.
        return (!previous.visitedDirectory || previous.isPackage)
            && !previous.contentVersion.hasPrefix(NKTrash.versionPrefix)
    }
}
