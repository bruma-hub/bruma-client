//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

extension FilesDatabaseManager {
    ///
    /// Whether macOS may offer to put items in the Trash.
    ///
    /// macOS keeps what an item allowed until the item is reported again. So while the server does not say whether it has a trash, what it said last counts, and before that yes: the engine asks again before it trashes anything. Never use this to decide whether something may be deleted, see `RemoteInterface.supportsTrash(account:)`.
    ///
    func offersTrash(on remoteInterface: any RemoteInterface) async -> Bool {
        guard let isSupported = await remoteInterface.knownTrashSupport(account: account) else { return domainDefaults.hasServerTrash ?? true }
        if domainDefaults.hasServerTrash != isSupported {
            domainDefaults.hasServerTrash = isSupported
        }
        return isSupported
    }
}
