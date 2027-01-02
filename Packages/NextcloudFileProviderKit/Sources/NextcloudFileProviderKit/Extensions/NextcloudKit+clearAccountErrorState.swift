//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Alamofire
import Foundation
import NextcloudKit

extension NextcloudKit {
    /// Installs account credentials and removes persisted errors that would block new requests.
    public func appendSession(account: Account, userAgent: String) {
        clearAccountErrorState(for: account.ncKitAccount)

        // `appendSession` is for new sessions, so the login of an existing one is set here.
        if let session = nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount) {
            // A server can prefer the cookie of the former login to the new password.
            if session.password != account.password {
                Self.deleteCookies(in: session.sessionData)
            }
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
        // The jar of a login is kept on disk, so an earlier process can have left cookies in it.
        if let session = nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount) {
            Self.deleteCookies(in: session.sessionData)
        }
    }

    /// Takes the session of an account out of memory, with its password, and deletes its cookies.
    func removeSession(account key: String) {
        guard let session = nkCommonInstance.nksessions.session(forAccount: key) else { return }

        nkCommonInstance.nksessions.remove(account: key)
        for transfers in [session.sessionData, session.sessionDataNoCache] {
            Self.deleteCookies(in: transfers)
            // Not invalidated here: a request being made would crash. Alamofire does it when the last one lets go.
            transfers.cancelAllRequests()
        }
        session.sessionDownloadBackground.finishTasksAndInvalidate()
        session.sessionUploadBackground.finishTasksAndInvalidate()
        session.sessionUploadBackgroundWWan.finishTasksAndInvalidate()
    }

    /// Deletes the cookies of a login also if this process has no session of it.
    static func deleteCookies(user: String, serverUrl: String) {
        // The name NextcloudKit gives the jar of a session.
        deleteCookies(in: HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: user + "@" + serverUrl))
    }

    static func deleteCookies(in jar: HTTPCookieStorage?) {
        jar?.cookies?.forEach { jar?.deleteCookie($0) }
    }

    private static func deleteCookies(in session: Session) {
        deleteCookies(in: session.session.configuration.httpCookieStorage)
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
