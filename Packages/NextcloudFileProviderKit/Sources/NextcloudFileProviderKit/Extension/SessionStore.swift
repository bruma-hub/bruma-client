//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit

///
/// What the extension saves of one domain's account to work again after a restart, without the app.
///
/// The password is in the Keychain only. Everything else is in the settings of the domain.
///
struct SessionStore {
    let config: FileProviderDomainDefaults
    let keychain: Keychain

    ///
    /// Where NextcloudKit writes its logs. All domains share the files.
    ///
    let logDirectory: URL?

    ///
    /// The shared cache the extension replaced.
    ///
    let httpCache: URLCache

    ///
    /// The log directory of NextcloudKit if it is in a sandbox container, because outside one it is a folder of the user.
    ///
    static func containerLogDirectory(
        home: String = NSHomeDirectory(),
        logDirectory: URL = NKLogFileManager.shared.currentLogFileURL().deletingLastPathComponent()
    ) -> URL? {
        home.contains("/Library/Containers/") ? logDirectory : nil
    }

    var hasAccount: Bool {
        config.user != nil
    }

    ///
    /// The saved account, `nil` if there is none or its password is not in the Keychain.
    ///
    func loadAccount() -> Account? {
        guard let user = config.user, let id = config.userId, let serverUrl = config.serverUrl, let password = keychain.getPassword(for: user) else {
            return nil
        }

        return Account(user: user, id: id, serverUrl: serverUrl, password: password).preservingAccountKey(from: config)
    }

    ///
    /// - Parameter passwordIsRequired: Whether to save nothing at all if the password cannot be saved.
    /// - Returns: Whether the password is saved.
    ///
    func save(_ account: Account, passwordIsRequired: Bool) -> Bool {
        let passwordIsSaved = keychain.savePassword(account.password, for: account.username)

        if passwordIsSaved || !passwordIsRequired {
            config.saveAccount(account)
        }

        return passwordIsSaved
    }

    ///
    /// Whether the domain belongs to this server and user, also after ``erase()``, or never belonged to anybody.
    ///
    func accepts(_ account: Account) -> Bool {
        config.accountKey(for: account) != nil
    }

    ///
    /// Delete everything saved for the domain except a marker of its owner, and the traces its requests left in the container of the extension.
    ///
    /// - Returns: `true` if no password of the domain is left in the Keychain.
    ///
    func erase() -> Bool {
        config.removeAllExceptOwner()
        httpCache.removeAllCachedResponses()
        removeLogs()
        return keychain.deletePassword()
    }

    private func removeLogs() {
        guard let logDirectory else {
            return
        }

        NKLogFileManager.flush()
        let files = (try? FileManager.default.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: nil)) ?? []

        for file in files where file.lastPathComponent.wholeMatch(of: /log(-\d{4}-\d{2}-\d{2})?\.txt/) != nil {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                keychain.logger.error("Could not delete a log file of NextcloudKit.", [.url: file, .error: error])
            }
        }
    }
}
