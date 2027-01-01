//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit

extension NextcloudKit {
    /// Installs account credentials and removes persisted errors that would block new requests.
    public func appendSession(account: Account, userAgent: String) {
        clearAccountErrorState(for: account.ncKitAccount)

        // `appendSession` is for new sessions, so the login of an existing one is set here.
        if nkCommonInstance.nksessions.contains(account: account.ncKitAccount) {
            updateSession(
                account: account.ncKitAccount,
                urlBase: account.serverUrl,
                user: account.username,
                userId: account.id,
                password: account.password,
                userAgent: userAgent
            )
            return
        }

        appendSession(
            account: account.ncKitAccount,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            userAgent: userAgent,
            groupIdentifier: ""
        )
    }

    /// NextcloudKit records rejected and unavailable accounts, and refuses their requests without asking the server.
    func clearAccountErrorState(for identifier: String) {
        let nkCommon = nkCommonInstance
        guard let groupDefaults = UserDefaults(suiteName: nkCommon.groupIdentifier) else {
            return
        }

        for key in [nkCommon.groupDefaultsUnauthorized, nkCommon.groupDefaultsUnavailable, nkCommon.groupDefaultsToS] {
            let accounts = groupDefaults.array(forKey: key) as? [String] ?? []
            groupDefaults.set(accounts.filter { $0 != identifier }, forKey: key)
        }

        groupDefaults.synchronize()
    }
}
