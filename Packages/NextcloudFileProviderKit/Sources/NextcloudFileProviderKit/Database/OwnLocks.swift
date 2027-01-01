//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import os

///
/// The versions this Mac locked, by item.
///
/// Taking a lock changes the ETag, and the server does not always list a checksum or an upload time which proves that the contents are the same. For our own lock, the ETag read right before it says so. The new ETag can reach the database through the answer to the LOCK, a listing or a save, whichever is first.
///
/// An entry counts only while the row still has that ETag and the server lists the file as locked by this account, because after the lock anybody can write. It is lost with the process, and such a file then counts as changed.
///
final class OwnLocks: Sendable {
    private let versions = OSAllocatedUnfairLock(initialState: [String: String]())

    func lockedVersion(of ocId: String) -> String? {
        versions.withLock { $0[ocId] }
    }

    func willLock(_ ocId: String, version: String) {
        versions.withLock { $0[ocId] = version }
    }

    func forget(_ ocId: String) {
        versions.withLock { _ = $0.removeValue(forKey: ocId) }
    }
}
