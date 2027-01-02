//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import FileProvider
import Foundation
import os

///
/// Abstraction for the user defaults specific to file provider domains.
///
public struct FileProviderDomainDefaults {
    ///
    /// > Warning: Do not change the raw values of these keys, as they are used in UserDefaults. Any change would make the already stored value inaccessible and be like a reset.
    ///
    private enum ConfigKey: String {
        ///
        /// Obsolete and kept only for documentation to avoid future collisions.
        ///
        case trashDeletionEnabled
        case user
        case userId
        case ncKitAccount
        case serverUrl
        case lastSeenExtensionVersion
        case debugLoggingEnabled
        case blockSync
        case serverHold
        case latestSeenDatabaseVersion
        case ignoreList
        case vacatedPaths
        case keptBackNames
        case keptBackFolders
        case keptBackOffers
        case ownerSalt
        case ownerMarker
        case hasWithdrawnTrash
        case hasServerTrash
        case serverCanLock
        case serverCanShare
        case databasePath
        case damagedDatabasePath
        case unseenDatabaseLosses
        case acceptedImportRequest
        case mayHaveLostCancelledDeletions
        case givenBackItems
        case deletionWarningLimit
        case reportedDeletionWarningLimit
    }

    ///
    /// The file provider domain identifier which the current settings belong to.
    ///
    let identifier: NSFileProviderDomainIdentifier

    let logger: FileProviderLogger

    ///
    /// The store of the per-domain settings.
    ///
    let domainDefaults: UserDefaults
    /// The store of settings shared by all File Provider domains.
    let globalDefaults: UserDefaults

    public init(identifier: NSFileProviderDomainIdentifier, log: any FileProviderLogging, defaults: UserDefaults = .standard) {
        self.init(identifier: identifier, log: log, domainDefaults: defaults, globalDefaults: .standard)
    }

    init(
        identifier: NSFileProviderDomainIdentifier,
        log: any FileProviderLogging,
        domainDefaults: UserDefaults = .standard,
        globalDefaults: UserDefaults
    ) {
        self.identifier = identifier
        logger = FileProviderLogger(category: "FileProviderDomainDefaults", log: log)
        self.domainDefaults = domainDefaults
        self.globalDefaults = globalDefaults
    }

    private var internalConfig: [String: Any] {
        domainDefaults.dictionary(forKey: identifier.rawValue) ?? [:]
    }

    /// The database, the account setup and the app's requests change the settings of a domain from different threads.
    private static let updateLock = NSLock()

    private func update(_ change: (inout [String: Any]) -> Void) {
        Self.updateLock.withLock {
            var settings = internalConfig
            change(&settings)
            domainDefaults.setValue(settings.isEmpty ? nil : settings, forKey: identifier.rawValue)
        }
    }

    ///
    /// Remove every setting of the domain, but keep a marker by which its owner is recognized.
    ///
    /// The database can still hold changes which were not uploaded yet. Another account must not inherit them.
    ///
    func removeAllExceptOwner() {
        update { settings in
            var remaining = settings.filter { [ConfigKey.ownerSalt.rawValue, ConfigKey.ownerMarker.rawValue].contains($0.key) }

            if let userId = settings[ConfigKey.userId.rawValue] as? String, let serverUrl = settings[ConfigKey.serverUrl.rawValue] as? String {
                let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                remaining[ConfigKey.ownerSalt.rawValue] = salt
                remaining[ConfigKey.ownerMarker.rawValue] = Self.ownerMarker(userId: userId, serverUrl: serverUrl, salt: salt)
            }

            settings = remaining
        }
    }

    private static func ownerMarker(userId: String, serverUrl: String, salt: Data) -> Data {
        // An address contains no line break, so the two values cannot run into each other.
        let owner = Data((normalized(serverUrl) + "\n" + userId).utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: owner, using: SymmetricKey(data: salt)))
    }

    private static func normalized(_ serverUrl: String) -> String {
        guard var components = URLComponents(string: serverUrl), let scheme = components.scheme?.lowercased() else {
            return serverUrl
        }

        components.scheme = scheme
        components.host = components.host?.lowercased()

        if components.port == ["http": 80, "https": 443][scheme] {
            components.port = nil
        }

        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }

        return components.string ?? serverUrl
    }

    private static func isFormerOwner(_ account: Account, in settings: [String: Any]) -> Bool {
        guard let marker = settings[ConfigKey.ownerMarker.rawValue] as? Data, let salt = settings[ConfigKey.ownerSalt.rawValue] as? Data else {
            return true
        }

        return marker == ownerMarker(userId: account.id, serverUrl: account.serverUrl, salt: salt)
    }

    /// Returns the key for the domain's database records and NextcloudKit session.
    func accountKey(for account: Account) -> String? {
        let settings = internalConfig
        guard Self.isFormerOwner(account, in: settings) else { return nil }

        // A new domain has no saved login. Using its domain identifier keeps it from
        // inheriting another user's session if the login is reassigned.
        guard let user = settings[ConfigKey.user.rawValue] as? String else { return identifier.rawValue }

        // The login can change. Only reuse the key if the saved DAV user ID and server URL
        // match the incoming account byte for byte.
        guard let userId = settings[ConfigKey.userId.rawValue] as? String,
              let serverUrl = settings[ConfigKey.serverUrl.rawValue] as? String,
              userId.utf8.elementsEqual(account.id.utf8),
              serverUrl.utf8.elementsEqual(account.serverUrl.utf8)
        else { return nil }

        // Legacy domains saved the login but no explicit key. Reconstruct their key from
        // the saved login and server URL so signing in with an alias still finds pending uploads.
        return settings[ConfigKey.ncKitAccount.rawValue] as? String
            ?? Account.ncKitAccountString(from: user, serverUrl: serverUrl)
    }

    func saveAccount(_ account: Account) {
        update { settings in
            settings[ConfigKey.serverUrl.rawValue] = account.serverUrl
            settings[ConfigKey.user.rawValue] = account.username
            settings[ConfigKey.userId.rawValue] = account.id
            settings[ConfigKey.ncKitAccount.rawValue] = account.ncKitAccount
        }
    }

    ///
    /// The patterns of the files which are not uploaded, `nil` if the app never sent them.
    ///
    var ignoreList: [String]? {
        get {
            internalConfig[ConfigKey.ignoreList.rawValue] as? [String]
        }

        nonmutating set {
            update { $0[ConfigKey.ignoreList.rawValue] = newValue }
        }
    }

    /// The ignored paths an item of the server has left lately, each with the date until which that counts.
    var vacatedPaths: [String: Date] {
        internalConfig[ConfigKey.vacatedPaths.rawValue] as? [String: Date] ?? [:]
    }

    /// The names a pattern has kept back lately, each with the date until which that counts.
    var keptBackNames: [String: Date] {
        internalConfig[ConfigKey.keptBackNames.rawValue] as? [String: Date] ?? [:]
    }

    /// The identifiers of the folders a pattern has kept back, the latest last.
    var keptBackFolders: [String] {
        internalConfig[ConfigKey.keptBackFolders.rawValue] as? [String] ?? []
    }

    /// Calls run at the same time, so each of these reads, changes and writes in one step. Only the extension writes them.
    @discardableResult func changeVacatedPaths<Result>(_ change: (inout [String: Date]) -> Result) -> Result {
        self.change(.vacatedPaths, from: [:], change)
    }

    @discardableResult func changeKeptBackNames<Result>(_ change: (inout [String: Date]) -> Result) -> Result {
        self.change(.keptBackNames, from: [:], change)
    }

    @discardableResult func changeKeptBackFolders<Result>(_ change: (inout [String]) -> Result) -> Result {
        self.change(.keptBackFolders, from: [], change)
    }

    /// The creations a pattern has kept back, by which an offer macOS repeats is known, the latest last.
    @discardableResult func changeKeptBackOffers<Result>(_ change: (inout [String]) -> Result) -> Result {
        self.change(.keptBackOffers, from: [], change)
    }

    private func change<Stored: Collection, Result>(_ key: ConfigKey, from empty: Stored, _ change: (inout Stored) -> Result) -> Result {
        var result: Result!
        update { settings in
            var stored = settings[key.rawValue] as? Stored ?? empty
            result = change(&stored)
            settings[key.rawValue] = stored.isEmpty ? nil : stored
        }
        return result
    }

    ///
    /// The highest ``StoreVersion`` which has opened this domain's metadata database.
    ///
    /// The value only grows while builds move forward. A build which finds a value above its own ``StoreVersion/current`` is a downgrade and asks the user instead of misreading a newer format.
    ///
    public var latestSeenDatabaseVersion: Int? {
        get {
            internalConfig[ConfigKey.latestSeenDatabaseVersion.rawValue] as? Int
        }

        nonmutating set {
            if let newValue {
                update { $0[ConfigKey.latestSeenDatabaseVersion.rawValue] = newValue }
            } else {
                update { $0.removeValue(forKey: ConfigKey.latestSeenDatabaseVersion.rawValue) }
            }
        }
    }

    /// Where the database was opened last, which tells a missing file from a new account.
    var serverHold: String? {
        get { internalConfig[ConfigKey.serverHold.rawValue] as? String }
        nonmutating set { update { $0[ConfigKey.serverHold.rawValue] = newValue } }
    }

    var databasePath: String? {
        get { internalConfig[ConfigKey.databasePath.rawValue] as? String }
        nonmutating set { update { $0[ConfigKey.databasePath.rawValue] = newValue } }
    }

    /// The database which was found damaged while it was open, and is not checked yet.
    var damagedDatabasePath: String? {
        get { internalConfig[ConfigKey.damagedDatabasePath.rawValue] as? String }
        nonmutating set { update { $0[ConfigKey.damagedDatabasePath.rawValue] = newValue } }
    }

    /// What repairs lost that the app has not shown the user yet.
    var unseenDatabaseLosses: DatabaseRepair.Losses? {
        get {
            guard let counts = internalConfig[ConfigKey.unseenDatabaseLosses.rawValue] as? [Int], counts.count == 4 else { return nil }
            return DatabaseRepair.Losses(items: counts[0], exclusions: counts[1], uploads: counts[2], failures: counts[3])
        }
        nonmutating set {
            update { $0[ConfigKey.unseenDatabaseLosses.rawValue] = newValue.map { [$0.items, $0.exclusions, $0.uploads, $0.failures] } }
        }
    }

    /// The database and backing store for which macOS accepted to offer all items again.
    var acceptedImportRequest: Data? {
        get { internalConfig[ConfigKey.acceptedImportRequest.rawValue] as? Data }
        nonmutating set { update { $0[ConfigKey.acceptedImportRequest.rawValue] = newValue } }
    }

    /// Whether a repair or rebuild lost marks of canceled deletions which macOS can still have.
    var mayHaveLostCancelledDeletions: Bool {
        get { internalConfig[ConfigKey.mayHaveLostCancelledDeletions.rawValue] as? Bool ?? false }
        nonmutating set {
            update {
                $0[ConfigKey.mayHaveLostCancelledDeletions.rawValue] = newValue ? true : nil
                $0[ConfigKey.givenBackItems.rawValue] = nil
            }
        }
    }

    /// Whether the item was given back since then. Its next deletion is the user's.
    func wasGivenBack(_ item: String) -> Bool {
        (internalConfig[ConfigKey.givenBackItems.rawValue] as? [String])?.contains(item) ?? false
    }

    func noteGivenBack(_ item: String) {
        guard mayHaveLostCancelledDeletions else { return }
        update { $0[ConfigKey.givenBackItems.rawValue] = ($0[ConfigKey.givenBackItems.rawValue] as? [String] ?? []) + [item] }
    }

    /// A limit no deletion exceeds.
    static let neverWarnsLimit = 1_000_000_000

    /// The system asks before a deletion of more files than this. The value until the app sends one is the app's default.
    var deletionWarningLimit: Int {
        get { min(max(internalConfig[ConfigKey.deletionWarningLimit.rawValue] as? Int ?? 100, 0), Self.neverWarnsLimit) }
        nonmutating set { update { $0[ConfigKey.deletionWarningLimit.rawValue] = newValue } }
    }

    /// The limit with which the folders were last reported. Nil if never.
    var reportedDeletionWarningLimit: Int? {
        get { internalConfig[ConfigKey.reportedDeletionWarningLimit.rawValue] as? Int }
        nonmutating set { update { $0[ConfigKey.reportedDeletionWarningLimit.rawValue] = newValue } }
    }

    /// Whether macOS was told again of the items without the right to delete them.
    var hasWithdrawnTrash: Bool {
        get { internalConfig[ConfigKey.hasWithdrawnTrash.rawValue] as? Bool ?? false }
        nonmutating set { update { $0[ConfigKey.hasWithdrawnTrash.rawValue] = newValue } }
    }

    /// Whether the server had a trash when it said so last. Nil if it never did.
    var hasServerTrash: Bool? {
        get { internalConfig[ConfigKey.hasServerTrash.rawValue] as? Bool }
        nonmutating set { update { $0[ConfigKey.hasServerTrash.rawValue] = newValue } }
    }

    /// Whether the server could lock files when it said so last.
    var serverCanLock: Bool {
        get { internalConfig[ConfigKey.serverCanLock.rawValue] as? Bool ?? false }
        nonmutating set { update { $0[ConfigKey.serverCanLock.rawValue] = newValue } }
    }

    /// Whether the server offers sharing. Before it says so, it is taken to.
    var serverCanShare: Bool {
        get { internalConfig[ConfigKey.serverCanShare.rawValue] as? Bool ?? true }
        nonmutating set { update { $0[ConfigKey.serverCanShare.rawValue] = newValue } }
    }

    ///
    /// The address of the server to connect to.
    ///
    public var serverUrl: String? {
        get {
            let identifier = identifier.rawValue

            if let value = internalConfig[ConfigKey.serverUrl.rawValue] as? String {
                logger.debug("Returning existing value \"\(value)\" for \"serverUrl\" for file provider domain \"\(identifier)\".")
                return value
            } else {
                logger.debug("No existing value for \"serverUrl\" for file provider domain \"\(identifier)\" found.")
                return nil
            }
        }

        nonmutating set {
            let identifier = identifier.rawValue

            if newValue == nil {
                logger.debug("Removing key \"serverUrl\" for file provider domain \"\(identifier)\" because the new value is nil.")
                update { $0.removeValue(forKey: ConfigKey.serverUrl.rawValue) }
            } else if newValue == "" {
                logger.error("Ignoring new value for \"serverUrl\" because it is an empty string for file provider domain \"\(identifier)\"!")
            } else {
                update { $0[ConfigKey.serverUrl.rawValue] = newValue }
            }
        }
    }

    ///
    /// The user name associated with the domain.
    ///
    public var user: String? {
        get {
            let identifier = identifier.rawValue

            if let value = internalConfig[ConfigKey.user.rawValue] as? String {
                logger.debug("Returning existing value \"\(value)\" for \"user\" for file provider domain \"\(identifier)\".")
                return value
            } else {
                logger.debug("No existing value for \"user\" for file provider domain \"\(identifier)\" found.")
                return nil
            }
        }

        nonmutating set {
            let identifier = identifier.rawValue

            if newValue == nil {
                logger.debug("Removing key \"user\" for file provider domain \"\(identifier)\" because the new value is nil.")
                update { $0.removeValue(forKey: ConfigKey.user.rawValue) }
            } else if newValue == "" {
                logger.error("Ignoring new value for \"user\" because it is an empty string for file provider domain \"\(identifier)\"!")
            } else {
                update { $0[ConfigKey.user.rawValue] = newValue }
            }
        }
    }

    ///
    /// The full user identifier associated with the domain.
    ///
    public var userId: String? {
        get {
            let identifier = identifier.rawValue

            if let value = internalConfig[ConfigKey.userId.rawValue] as? String {
                logger.debug("Returning existing value \"\(value)\" for \"userId\" for file provider domain \"\(identifier)\".")
                return value
            } else {
                logger.debug("No existing value for \"userId\" for file provider domain \"\(identifier)\" found.")
                return nil
            }
        }

        nonmutating set {
            let identifier = identifier.rawValue

            if newValue == nil {
                logger.debug("Removing key \"userId\" for file provider domain \"\(identifier)\" because the new value is nil.")
                update { $0.removeValue(forKey: ConfigKey.userId.rawValue) }
            } else if newValue == "" {
                logger.error("Ignoring new value for \"userId\" because it is an empty string for file provider domain \"\(identifier)\"!")
            } else {
                update { $0[ConfigKey.userId.rawValue] = newValue }
            }
        }
    }

    ///
    /// The extension bundle's `CFBundleShortVersionString` as last seen for this domain.
    ///
    /// Used by ``FileProviderExtension`` to detect app updates and, on first launch after a bump, iterate the database to call `NSFileProviderManager.requestModification(of: [.lastUsedDate], …)` for every non-deleted item — which nudges the framework to refresh its cached `NSFileProviderItem` snapshots so newly derived `userInfo` / `contentPolicy` / fileSystemFlags reach the system. The value is only persisted after the iteration has issued every nudge, so a launch that's interrupted mid-iteration redoes the work on the next start.
    ///
    ///
    public var lastSeenExtensionVersion: String? {
        get {
            let identifier = identifier.rawValue

            if let value = internalConfig[ConfigKey.lastSeenExtensionVersion.rawValue] as? String {
                logger.debug("Returning existing value \"\(value)\" for \"lastSeenExtensionVersion\" for file provider domain \"\(identifier)\".")
                return value
            } else {
                logger.debug("No existing value for \"lastSeenExtensionVersion\" for file provider domain \"\(identifier)\" found.")
                return nil
            }
        }

        nonmutating set {
            let identifier = identifier.rawValue

            if newValue == nil {
                logger.debug("Removing key \"lastSeenExtensionVersion\" for file provider domain \"\(identifier)\" because the new value is nil.")
                update { $0.removeValue(forKey: ConfigKey.lastSeenExtensionVersion.rawValue) }
            } else if newValue == "" {
                logger.error("Ignoring new value for \"lastSeenExtensionVersion\" because it is an empty string for file provider domain \"\(identifier)\"!")
            } else {
                update { $0[ConfigKey.lastSeenExtensionVersion.rawValue] = newValue }
            }
        }
    }

    ///
    /// Controls whether `.debug`-level messages are included in logging output.
    ///
    /// Unlike the other properties on this type, this value is **process-global and shared across all file provider domains**.
    /// It is stored at the top level of `UserDefaults.standard`, bypassing the per-domain `internalConfig` dictionary, because `FileProviderLog` is instantiated once per process and administrators configure it with a single `defaults write` command per extension bundle.
    ///
    /// When unset, debug logging is enabled in DEBUG builds and disabled in release builds, matching the previous compile-time behavior.
    /// Administrators can override at runtime for troubleshooting.
    ///
    public var debugLoggingEnabled: Bool? {
        get {
            let key = ConfigKey.debugLoggingEnabled.rawValue

            if let value = UserDefaults.standard.object(forKey: key) as? Bool {
                logger.debug("Returning existing value \"\(value)\" for \"debugLoggingEnabled\" (process-global).")
                return value
            } else {
                logger.debug("No existing value for \"debugLoggingEnabled\" (process-global) found.")
                return nil
            }
        }

        nonmutating set {
            let key = ConfigKey.debugLoggingEnabled.rawValue

            if let newValue {
                UserDefaults.standard.set(newValue, forKey: key)
            } else {
                logger.debug("Removing key \"debugLoggingEnabled\" (process-global) because the new value is nil.")
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    ///
    /// Controls whether synchronization with the server is blocked.
    ///
    /// Like ``debugLoggingEnabled`` and unlike the other properties on this type, this value is **process-global and shared across all file provider domains**. It is stored at the top level of `UserDefaults.standard`, bypassing the per-domain `internalConfig` dictionary, so that it can be flipped with a single `defaults write` command per extension bundle.
    ///
    /// While this is `true` the extension performs no network input or output with the server: every request from the system which would require it fails with `NSFileProviderErrorServerUnreachable`, which is what the situation genuinely is from the perspective of the file provider framework. Work already in progress when the value is set runs to completion, because blocking refuses new requests rather than cancelling accepted ones.
    ///
    /// When unset, synchronization is not blocked. This holds in every build configuration: a debug build must not synchronize differently from a release build, and a value which cannot be read as a boolean is treated as unset rather than as a reason to stop synchronizing.
    ///
    public var blockSync: Bool? {
        get {
            let key = ConfigKey.blockSync.rawValue

            guard let value = globalDefaults.object(forKey: key) as? Bool else {
                logger.debug("No existing value for \"blockSync\" (process-global) found.")
                return nil
            }

            logger.debug(value ? "Synchronization is blocked (process-global)." : "Synchronization is not blocked (process-global).")

            return value
        }

        nonmutating set {
            let key = ConfigKey.blockSync.rawValue

            guard let newValue else {
                logger.debug("Removing key \"blockSync\" (process-global) because the new value is nil.")
                globalDefaults.removeObject(forKey: key)

                return
            }

            globalDefaults.set(newValue, forKey: key)
        }
    }
}
