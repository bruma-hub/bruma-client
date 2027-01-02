//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import NextcloudFileProviderXPC
import NextcloudKit

extension FileProviderExtension: ClientCommunicationProtocol {
    public func hasDirtyUserData(completionHandler: ((Bool) -> Void)?) {
        logger.debug("Dirty user data check is requested.")

        guard let completionHandler else {
            logger.error("Cannot check for dirty user data, completion handler is nil.")
            return
        }

        guard let manager = NSFileProviderManager(for: domain) else {
            logger.error("Cannot check for dirty user data, file provider manager unavailable.")
            completionHandler(false)
            return
        }

        let observer = DirtyUserDataObserver(log: log, completionHandler: completionHandler)
        let page = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)
        let enumerator = manager.enumeratorForMaterializedItems()
        enumerator.enumerateItems(for: observer, startingAt: page)
    }

    public func getFileProviderDomainIdentifier(completionHandler: @escaping (String?, Error?) -> Void) {
        logger.debug("Returning file provider domain identifier.", [.domain: domain.identifier.rawValue])
        completionHandler(domain.identifier.rawValue, nil)
    }

    public func configureAccount(withUser user: String, userId: String, serverUrl: String, password: String, userAgent: String, completionHandler: (@Sendable (Error?) -> Void)?) {
        logger.info("Received account to configure.")
        setupDomainAccount(user: user, userId: userId, serverUrl: serverUrl, password: password, userAgent: userAgent) { error in
            completionHandler?(error)
        }
    }

    public func removeAccountConfig() {
        logger.info("Received request to remove account data.")

        guard isActive else {
            logger.error("Not removing the account because the extension was invalidated.")
            return
        }

        dbManager = nil
        removeAccount()
    }

    public func deletePassword(completionHandler: ((Bool) -> Void)?) {
        logger.info("Received request to delete the stored password.")
        let deleted = removeAccount(erasingSession: true)
        completionHandler?(deleted)
    }

    public func forgetSession(completionHandler: ((Bool) -> Void)?) {
        logger.info("Received request to forget the password and the session, keeping what is listed.")
        // The app removes the folder once it has the answer, so nothing may be downloading by then.
        runningRequests.close()
        let jar = ncKitAccount.flatMap { ncKit.nkCommonInstance.nksessions.session(forAccount: $0) }?.sessionData.session.configuration.httpCookieStorage
        // Deleted at once, whether or not the requests end.
        let forgotten = removeAccount(erasingSession: true, keepingFailures: true)
        nonisolated(unsafe) let answer = completionHandler
        runningRequests.whenEnded {
            // A request which was still ending can have stored what its answer set.
            NextcloudKit.deleteCookies(in: jar)
            answer?(forgotten)
        }
    }

    public func getRecentTransfers(completionHandler: (@Sendable (TransferRecordList?) -> Void)?) {
        let records = recentTransfers.list().compactMap { entry in
            TransferKind(rawValue: entry.kind).map {
                TransferRecord(itemIdentifier: entry.itemIdentifier, kind: $0, name: entry.name, path: entry.path, date: entry.date)
            }
        }
        completionHandler?(TransferRecordList(records: records))
    }

    public func setSyncPaused(_ paused: Bool, completionHandler: (@Sendable () -> Void)?) {
        logger.info("Received whether synchronization is paused.", [.name: "\(paused)"])
        setSyncPaused(paused)
        completionHandler?()
    }

    public func setIgnoreList(_ ignoreList: [String]) {
        setIgnoredFiles(patterns: ignoreList)
        logger.info("Ignore list updated.")
    }

    public func setDeletionWarningLimit(_ limit: Int) {
        logger.info("Received the limit of the deletion alert.", [.name: "\(limit)"])
        // Also without a database, which reads it when it opens.
        config.deletionWarningLimit = limit

        guard let dbManager = usableDatabase else { return }

        if dbManager.setDeletionWarningLimit(limit) {
            notifyChange()
        }

        handOverTopFoldersAgain()
    }

    public func processFileIdsChanged(_ fileIds: [NSNumber], completionHandler: ((Bool) -> Void)?) {
        guard let completionHandler else {
            logger.error("Cannot process file ID changes, completion handler is nil.")
            return
        }

        guard fileIds.isEmpty == false else {
            logger.info("Received file change notification without file IDs. Signalling enumerator.")
            notifyChange()
            completionHandler(true)
            return
        }

        guard let dbManager = usableDatabase else {
            logger.info("Received file ID changes before database setup. Signalling enumerator.")
            notifyChange()
            completionHandler(true)
            return
        }

        let changedFileIds = Set(fileIds.map(\.stringValue))

        guard dbManager.containsAnyItemMetadata(fileIds: changedFileIds) else {
            logger.debug("Ignoring file ID changes because no locally known metadata matched.")
            completionHandler(true)
            return
        }

        logger.info("Received file ID changes for locally known metadata. Signalling enumerator.")
        notifyChange()
        completionHandler(true)
    }
}
