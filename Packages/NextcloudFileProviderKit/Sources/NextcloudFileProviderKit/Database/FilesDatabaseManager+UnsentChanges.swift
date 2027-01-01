//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

extension FilesDatabaseManager {
    /// Whether something in a folder is only on this Mac, as far as macOS offered it. False for a file.
    func holdsUnsentChanges(inFolder identifier: String) throws -> Bool {
        try database.reading { db in
            guard let folder = try rows.itemMetadata(ocId: identifier, in: db)?.metadata, folder.directory else { return false }
            let isInFolder = ItemMetadataRecord.Columns.account == folder.account
                && ItemMetadataRecord.hasServerUrl(equalTo: folder.remotePath(), includingDescendants: true)
            guard try ItemMetadataRecord.filter(isInFolder && ItemMetadataRecord.retainsLocalUpload).isEmpty(db) else { return true }

            let known = try ItemMetadataRecord.filter(isInFolder).select(ItemMetadataRecord.Columns.ocId, as: String.self).fetchSet(db)
            guard try known.isDisjoint(with: UnsentEditRecord.identifiers.fetchSet(db)) else { return true }
            let path = account.filesRootRelativePath(for: folder.remotePath())
            if let path, try rows.pathsOfHeldNewItems(in: db).contains(where: { $0.hasPrefix(account.davFilesUrl + "/" + path + "/") }) { return true }
            let changes = [SyncOperationKind.create, .modify].map(\.rawValue)
            // Every held change has a failure too.
            return try OpenFailureRecord.filter(changes.contains(OpenFailureRecord.Columns.operation)).fetchAll(db).contains { failure in
                // A new item has no row.
                known.contains(failure.itemIdentifier) || path.map { failure.path?.hasPrefix($0 + "/") == true } == true
            }
        }
    }
}
