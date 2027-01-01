//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import os

///
/// How far the comparison of deleted folders with the server came, so that the next attempt continues there. Losing it with the process costs only requests.
///
final class FolderDeletionChecks: Sendable {
    /// A folder whose own children were all known when it had this ETag, and its subfolders, which are checked on their own.
    struct CheckedFolder {
        let etag: String
        let subfolders: [SendableItemMetadata]
    }

    private let checkedFolders = OSAllocatedUnfairLock(initialState: [String: [String: CheckedFolder]]())

    func checkedFolders(below ocId: String) -> [String: CheckedFolder] {
        checkedFolders.withLock { $0[ocId] ?? [:] }
    }

    func remember(_ folders: [String: CheckedFolder], below ocId: String) {
        checkedFolders.withLock { $0[ocId] = folders }
    }

    func forget(_ ocId: String) {
        checkedFolders.withLock { _ = $0.removeValue(forKey: ocId) }
    }
}
