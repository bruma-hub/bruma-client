//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import GRDB

public extension FilesDatabaseManager {
    func set(keepDownloaded: Bool, for metadata: SendableItemMetadata) throws -> SendableItemMetadata? {
        try database.write(durability: .full) { db in
            guard var record = try rows.itemMetadata(ocId: metadata.ocId, in: db) else {
                let error: LogText = "Did not update keepDownloaded for item metadata as it was not found."
                logger.error(error, [.item: metadata.ocId, .name: metadata.fileName])

                throw NSError(
                    domain: Self.errorDomain,
                    code: ErrorCode.metadataNotFound.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: error.text]
                )
            }

            record.keepDownloaded = keepDownloaded
            try ItemMetadataRecord.filter(key: record.ocId).updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: keepDownloaded))

            logger.debug("Updated keepDownloaded status for item metadata.", [.item: metadata.ocId, .name: metadata.fileName])

            return record.metadata
        }
    }
}
