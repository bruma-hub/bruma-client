// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit

extension NextcloudKit {
    /// Give the credential check a private session and cookie jar before installing the real login.
    func makeDAVValidationSession(account: Account, userAgent: String) -> String {
        let key = UUID().uuidString
        appendSession(
            account: key,
            urlBase: account.serverUrl,
            user: key,
            userId: account.id,
            password: account.password,
            userAgent: userAgent,
            groupIdentifier: ""
        )
        // NextcloudKit chooses the cookie jar when the session is created. Updating the
        // login here changes the Authorization header while keeping that private jar.
        updateSession(account: key, user: account.username)
        return key
    }

    func removeDAVValidationSession(_ key: String) {
        removeSession(account: key)
    }
}
