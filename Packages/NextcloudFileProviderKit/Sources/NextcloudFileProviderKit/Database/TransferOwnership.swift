//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import os

/// Which items of a database a download or a modification holds at the moment, so that nothing else changes them. Shared by all managers of the same database.
struct TransferOwnership: Sendable {
    let storeIdentity: String

    /// Records which package members must stay deleted until the folder is published.
    typealias ActiveDownload = (
        operation: DownloadOperation,
        etag: String,
        remotePath: String,
        wasDeleted: Bool,
        abandonedUpload: SendableItemMetadata?
    )

    /// Share ownership and the starting ETag and path across managers accessing the same database.
    static let downloadOperations = OSAllocatedUnfairLock(initialState: [String: [String: ActiveDownload]]())

    private static let itemModifications = OSAllocatedUnfairLock(initialState: [String: Set<String>]())

    func beginItemModification(ocId: String) -> Bool {
        // Check both kinds of transfer ownership while holding the download lock.
        Self.downloadOperations.withLock { downloads in
            guard downloads[storeIdentity]?[ocId] == nil else { return false }
            return Self.itemModifications.withLock { modifications in
                modifications[storeIdentity, default: []].insert(ocId).inserted
            }
        }
    }

    func endItemModification(ocId: String) {
        Self.itemModifications.withLock { modifications in
            modifications[storeIdentity]?.remove(ocId)
            if modifications[storeIdentity]?.isEmpty == true {
                modifications.removeValue(forKey: storeIdentity)
            }
        }
    }

    func hasActiveItemModification(ocId: String) -> Bool {
        Self.itemModifications.withLock { $0[storeIdentity]?.contains(ocId) == true }
    }
}
