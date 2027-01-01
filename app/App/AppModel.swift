// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ClientCore
import FileProvider
import OSLog

enum AccountError: LocalizedError, Equatable {
    case alreadyAdded
    case differentUser(expected: String)
    case accountsNotLoaded
    /// The account is gone from this Mac, but the saved list still has it.
    case removalNotSaved(preservedFiles: URL?, holdsNoFiles: Bool = false)
    /// Another copy of the app changed the saved list.
    case accountListChanged
    case preservedFilesNotRecorded(URL, holdsNoFiles: Bool = false)
    /// The problem of the record in `AppModel.preservedFiles`.
    case preservedIncompletely(String)
    /// Nothing will revoke it after the app quits.
    case passwordNotRevoked(server: String)

    private static func subject(_ holdsNoFiles: Bool) -> String {
        holdsNoFiles ? "Links and empty folders" : "Files and edits"
    }

    /// For where the removal is already said.
    static func passwordAdvice(server: String) -> String {
        "Its app password still works. " + revocationAdvice(server: server)
    }

    private static func revocationAdvice(server: String) -> String {
        "The app may not be able to revoke it later. Revoke it in the security settings on \(server)."
    }

    var errorDescription: String? {
        switch self {
            case .alreadyAdded:
                "This account is already added."
            case let .differentUser(expected):
                "This folder belongs to \(expected). Sign in with that account."
            case .accountsNotLoaded:
                "Accounts can’t be changed because the saved list of accounts could not be read."
            case .accountListChanged:
                "Another copy of the app changed the list of accounts. Nothing was changed. Quit the app and open it again."
            case let .preservedFilesNotRecorded(location, holdsNoFiles):
                "The account was removed. \(Self.subject(holdsNoFiles)) that were not uploaded are in “\(location.path(percentEncoded: false))”, but the app could not save this location."
            case let .preservedIncompletely(problem):
                "The account was removed. \(problem)"
            case let .passwordNotRevoked(server):
                "The account was removed, but its app password still works. " + Self.revocationAdvice(server: server)
            case let .removalNotSaved(preservedFiles, holdsNoFiles):
                "The account was removed, but the list of accounts could not be saved. The account can appear again the next time you open the app."
                    + (preservedFiles.map {
                        " \(Self.subject(holdsNoFiles)) that were not uploaded are in “\($0.path(percentEncoded: false))”."
                    } ?? "")
        }
    }
}

/// The accounts on this Mac, each with its session.
@MainActor @Observable final class AppModel: EngineEvents {
    private(set) var sessions: [AccountSession] = []
    private(set) var startupProblem: String?
    /// False while a new account could not be saved.
    var canAddAccount: Bool { startupProblem == nil }
    /// Files not uploaded yet that macOS kept from removed folders, until the user dismisses them.
    private(set) var preservedFiles: [PreservedFiles] = []
    /// Why entries of `preservedFiles` can be missing, now or after a restart.
    var preservedFilesProblem: String? {
        let problems = [
            hasUnreadPreservedFiles ? "The list of preserved files could not be read. Some of them can be missing here." : nil,
            unsavedPreservedFiles.isEmpty ? nil
                : "The location of some preserved files could not be saved. Note it before you quit the app.",
        ].compactMap(\.self)
        return problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    /// One setting for all accounts.
    var deletionWarning: DeletionWarning {
        didSet {
            services.saveDeletionWarning(deletionWarning)
            sessions.forEach { $0.sendDeletionWarning() }
        }
    }

    var state: SyncState {
        // An unread list of accounts is neither empty nor in order.
        if startupProblem != nil { return .needsAttention }
        guard isLoaded else { return .connecting }
        return .overall(sessions.map(\.status), needsAttention: needsAttention)
    }

    /// What Needs Attention lists besides the problems of the accounts.
    private var needsAttention: Bool {
        !preservedFiles.isEmpty || preservedFilesProblem != nil
            || sessions.contains { $0.isPasswordUnsaved || $0.databaseLosses != nil }
    }

    /// What the last removal of an account recorded about its files.
    private(set) var removalRecords: [Account.ID: PreservedFiles] = [:]
    /// The listed warning that the app password of a removed account still works.
    private(set) var passwordWarnings: [Account.ID: PreservedFiles.ID] = [:]

    /// For lists that do not show the server.
    func listName(of session: AccountSession) -> String { session.account.listName(among: sessions.map(\.account)) }

    /// For places that show the server beside the name.
    func dialogName(of session: AccountSession) -> String { session.account.dialogName(among: sessions.map(\.account)) }

    var problems: [SyncProblem] { sessions.flatMap(\.status.problems) }

    /// Packages and ignored files of all accounts, which stay on this Mac on purpose.
    var excludedItems: [SyncProblem] { sessions.flatMap(\.excludedItems) }

    /// Uploads and downloads of all accounts; nil when there are none.
    var transfers: TransferProgress? { .total(sessions.compactMap(\.transfers)) }

    /// The accounts are read and have their sessions, apart from those still starting.
    private(set) var isLoaded = false
    private var hasUnreadPreservedFiles = false
    private var unsavedPreservedFiles: Set<PreservedFiles.ID> = []

    @ObservationIgnored private let services: AccountServices
    // Nil until the saved list was read, so that an unread list is never replaced.
    @ObservationIgnored private var accounts: [Account]?
    // What this copy of the app last read or wrote; it differs from `accounts` after a failed save.
    @ObservationIgnored private var savedAccounts: [Account] = []
    @ObservationIgnored private var launch: Task<Void, Never>?
    @ObservationIgnored private var changing: Set<Account.ID> = []
    @ObservationIgnored private var folderChanges: Task<Void, Never>?
    @ObservationIgnored private var folderRetries: Task<Void, Never>?
    /// Removed accounts whose app password the server may still accept. The password stays in the Keychain until then.
    @ObservationIgnored private var accountsToRevoke: [Account] = []
    /// An unread list is never replaced.
    @ObservationIgnored private var hasReadAccountsToRevoke = false
    @ObservationIgnored private var revocations: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "", category: "AppModel"
    )

    init(services: AccountServices) {
        self.services = services
        deletionWarning = services.savedDeletionWarning()
    }

    isolated deinit {
        folderChanges?.cancel()
        folderRetries?.cancel()
        revocations?.cancel()
    }

    // MARK: - Starting

    func start() async {
        if launch == nil { launch = Task { await loadAccounts() } }
        await launch?.value
    }

    private func loadAccounts() async {
        followFolders()
        do {
            preservedFiles = try services.preservedFiles.load()
        } catch {
            logger.error("Could not read where files were preserved: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            hasUnreadPreservedFiles = true
        }
        readAccountsToRevoke()
        followRevocations(startingAfter: .zero)
        if await !loadFolders() { retryLoadingFolders() }
    }

    /// macOS can fail to list them for a while, for example right after an update.
    private func retryLoadingFolders() {
        folderRetries = Task { [weak self, sleep = services.sleep] in
            var pause = Self.firstFolderPause
            while !Task.isCancelled {
                await sleep(pause)
                guard !Task.isCancelled, let self, await !loadFolders() else { return }
                pause = min(pause * 2, Self.longestFolderPause)
            }
        }
    }

    /// Returns false if macOS did not list the folders, which is worth another try.
    private func loadFolders() async -> Bool {
        let saved: [Account]
        let folders: [UUID: AccountFolder]
        do {
            // Before the accounts: a folder that appears later must not look like one without an account.
            folders = try await services.folders.folders()
        } catch {
            logger.error("Could not read the folders: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            startupProblem = "macOS did not list the folders in Finder. No folder was changed."
            return false
        }
        startupProblem = nil
        do {
            saved = try services.store.load()
        } catch {
            logger.error("Could not read the accounts: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            startupProblem = "The list of accounts could not be read. No folder was changed."
            return true
        }
        guard folders.isEmpty || services.store.fileExists else {
            startupProblem = "The list of accounts is missing, but there are folders in Finder. No folder was changed."
            return true
        }

        // Before the list is set, because until then no account can be added. Also what an earlier removal could not delete.
        do {
            try services.folders.deleteLogs(keeping: Set(folders.keys).union(saved.map(\.id)))
        } catch {
            logger.error("Could not delete the logs of removed folders: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        savedAccounts = saved
        accounts = saved
        let finished = await services.folders.finishRemovals(existing: Set(folders.keys))
        for removed in finished {
            let account = saved.first { $0.id == removed.folderID }
            record(removed, accountName: account?.listName(among: saved) ?? removed.name, server: account?.serverLabel)
        }
        await reconcile(saved, with: folders, staysRemoved: Set(finished.filter(\.mustStayRemoved).map(\.folderID)))
        sessions = (accounts ?? []).map { AccountSession(account: $0, services: services, events: self) }
        isLoaded = true
        for session in sessions {
            // An account can be removed or signed in again while another one starts.
            let isCurrent = sessions.contains { $0 === session } && !changing.contains(session.id)
            if isCurrent, !session.isStarted { await session.start() }
        }
        return true
    }

    private func reconcile(
        _ accounts: [Account], with folders: [UUID: AccountFolder], staysRemoved: Set<UUID>
    ) async {
        let plan = Reconciliation.plan(accounts: accounts, domainIDs: Array(folders.keys))
        for account in plan.add {
            if await isLeftover(account) {
                logger.notice("Dropping account \(account.id.uuidString, privacy: .private): it was removed or never added")
                do {
                    try forget(account.id)
                } catch {
                    logger.error("Could not forget an account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                }
                continue
            }
            if staysRemoved.contains(account.id) { continue }
            do {
                try await services.folders.addFolder(id: account.id, displayName: account.folderName)
            } catch {
                logger.error("Could not add a missing folder: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            }
        }
        for id in plan.remove {
            do {
                let removed = try await services.folders.removeFolder(id: id)
                record(removed, accountName: removed.name, server: nil)
                await deleteLeftovers(of: id)
            } catch {
                logger.error("Could not remove a folder without account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// The list kept an account without folder whose removal or failed addition could not be saved.
    private func isLeftover(_ account: Account) async -> Bool {
        if accountsToRevoke.contains(where: { $0.id == account.id }) { return true }
        do {
            return try await savedPassword(of: account.id) == nil
        } catch {
            logger.error("Could not read a password: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// To read and change the files of an account.
    func itemFiles(of session: AccountSession) async throws -> ItemFiles {
        guard let folder = try await services.folders.folders()[session.id] else {
            throw NSFileProviderError(.providerNotFound)
        }
        return try services.folders.files(in: folder)
    }

    private func followFolders() {
        let changes = services.folders.changes()
        folderChanges = Task { [weak self] in
            for await _ in changes {
                for session in self?.sessions ?? [] { await session.refreshFolder() }
            }
        }
    }

    // MARK: - Changing accounts

    /// A cancelled call undoes what it did and throws `CancellationError`.
    func addAccount(from result: LoginResult) async throws -> AccountSession {
        try await revokingPasswordOnFailure(of: result) { server in
            await launch?.value
            guard accounts != nil else { throw AccountError.accountsNotLoaded }
            let user = try await server.currentUser()
            try Task.checkCancellation()
            let account = Account(
                server: result.server, loginName: result.loginName, userID: user.id, displayName: user.displayName
            )
            guard accounts?.contains(where: account.isSameUser) == false else { throw AccountError.alreadyAdded }

            do {
                try await savePassword(result.appPassword, for: account.id)
                try Task.checkCancellation()
                try insert(account)
                try await services.folders.addFolder(id: account.id, displayName: account.folderName)
                try Task.checkCancellation()
            } catch {
                await undoAdding(account)
                throw error
            }

            let session = AccountSession(account: account, services: services, events: self)
            sessions.append(session)
            await session.start()
            return session
        }
    }

    /// Checks again, because another sign-in of the same user can finish while the password is saved.
    private func insert(_ account: Account) throws {
        guard let accounts else { throw AccountError.accountsNotLoaded }
        guard !accounts.contains(where: account.isSameUser) else { throw AccountError.alreadyAdded }
        try save(accounts + [account])
    }

    private func undoAdding(_ account: Account) async {
        guard accounts?.contains(where: { $0.id == account.id }) == true else {
            await deletePassword(of: account.id)
            return
        }
        do {
            // Also after a failure, because macOS can have added the folder before reporting it.
            var removed = try await services.folders.removeFolder(id: account.id)
            // Nobody could put anything into a folder that was never turned on.
            if removed.preserved == nil { removed.notes.remove(.notChecked) }
            record(removed, accountName: account.displayName, server: account.serverLabel)
        } catch {
            logger.error("Could not undo adding a folder: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        do {
            try forget(account.id)
        } catch {
            logger.error("Could not undo adding an account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        await deleteLeftovers(of: account.id)
    }

    func signInAgain(_ session: AccountSession, with result: LoginResult) async throws {
        try await revokingPasswordOnFailure(of: result) { server in
            let current = session.account
            let user = try await server.currentUser()
            try Task.checkCancellation()
            guard result.server == current.server, user.id == current.userID else {
                throw AccountError.differentUser(expected: "\(current.userID) on \(current.serverLabel)")
            }
            try await changing(session) {
                // The login name can differ, and an app password works only with its own.
                let account = Account(
                    id: current.id, server: current.server, loginName: result.loginName,
                    userID: current.userID, displayName: user.displayName
                )
                let previous = try await savedPassword(of: account.id)
                try await savePassword(result.appPassword, for: account.id)
                do {
                    try save((accounts ?? []).map { $0.id == account.id ? account : $0 })
                } catch {
                    if let previous {
                        do {
                            try await savePassword(previous, for: account.id)
                        } catch {
                            logger.error("Could not restore a password: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                        }
                    } else {
                        await deletePassword(of: account.id)
                    }
                    throw error
                }
                var release: (@MainActor () async -> Void)?
                if let previous, previous != result.appPassword {
                    let former = services.server(current.server, current.loginName, previous)
                    release = { [weak self] in await self?.revokePassword(of: former) }
                }
                await session.signInAgain(as: account, releasingFormerPassword: release)
            }
        }
    }

    /// Returns the location of the files that were not uploaded yet, if there were any.
    /// Once it has begun, it finishes even if its caller is cancelled.
    func removeAccount(_ session: AccountSession) async throws -> URL? {
        try Task.checkCancellation()
        return try await Task { try await changing(session) { try await remove(session) } }.value
    }

    private func remove(_ session: AccountSession) async throws -> URL? {
        removalRecords[session.id] = nil
        passwordWarnings[session.id] = nil
        try checkSavedList()
        if await !session.deletePassword() {
            // Not a reason to keep the account: macOS preserves pending changes by itself, and the password is
            // revoked below. A folder that is turned off never has an engine to ask.
            logger.error("The engine did not delete its password")
        }
        let folder: RemovedFolder
        do {
            folder = try await services.folders.removeFolder(id: session.id)
        } catch {
            await session.start()
            throw error
        }
        let location = folder.preserved

        // Saved before anything that can take time: from here on the account must not come back.
        let account = session.account
        var failure: AccountError?
        let isRecorded = record(
            folder, accountName: account.listName(among: sessions.map(\.account)), server: account.serverLabel
        )
        if let location, !isRecorded { failure = .preservedFilesNotRecorded(location, holdsNoFiles: folder.holdsNoFiles) }
        removalRecords[account.id] = preservedFiles.last { $0.removalID == folder.id }
        // Before the account is forgotten, so that a launch after an interruption knows its password.
        accountsToRevoke.append(account)
        let isRevocationSaved = saveAccountsToRevoke()
        do {
            try forget(session.id)
        } catch {
            logger.error("Could not save a removal: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            failure = .removalNotSaved(preservedFiles: location, holdsNoFiles: folder.holdsNoFiles)
        }
        session.releaseFormerPasswords()
        session.stop()
        sessions.removeAll { $0 === session }

        if await !revokePassword(ofRemoved: account) {
            followRevocations(startingAfter: Self.firstRevocationPause)
            if !isRevocationSaved {
                // Listed here, because nothing else will ever say it and another failure can be the one reported.
                passwordWarnings[account.id] = note(
                    AccountError.passwordAdvice(server: account.serverLabel),
                    accountName: account.listName(among: sessions.map(\.account) + [account]), server: account.serverLabel
                )
                if failure == nil { failure = .passwordNotRevoked(server: account.serverLabel) }
            }
        }
        deleteSupportFiles(of: account.id)
        if failure == nil, let problem = preservedFiles.last(where: { $0.removalID == folder.id })?.problem {
            failure = .preservedIncompletely(problem)
        }
        if let failure { throw failure }
        return location
    }

    /// Lists a message about a removal until the user dismisses it.
    @discardableResult
    func note(_ message: String, accountName: String, server: String) -> PreservedFiles.ID {
        let files = PreservedFiles(accountName: accountName, server: server, location: nil, message: message)
        preservedFiles.append(files)
        do {
            try services.preservedFiles.add(files)
        } catch {
            logger.error("Could not save a message about a removal: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            unsavedPreservedFiles.insert(files.id)
        }
        return files.id
    }

    func dismissPreservedFiles(_ id: PreservedFiles.ID) throws {
        if unsavedPreservedFiles.remove(id) == nil { try services.preservedFiles.remove(id) }
        let removalID = preservedFiles.first { $0.id == id }?.removalID
        preservedFiles.removeAll { $0.id == id }
        // Another entry of the same removal can still be waiting for it.
        if let removalID, !preservedFiles.contains(where: { $0.removalID == removalID }) { forgetRemoval(removalID) }
    }

    private func forgetRemoval(_ id: UUID) {
        do {
            try services.folders.forgetRemoval(id)
        } catch {
            logger.error("Could not forget a removal: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Returns whether the result will survive a restart.
    @discardableResult
    private func record(_ removed: RemovedFolder, accountName: String, server: String?) -> Bool {
        guard !removed.hasNothingToTell else {
            forgetRemoval(removed.id)
            return true
        }
        // The next launch can repeat or improve a result, but an earlier build's entry with another location is kept.
        let earlier = preservedFiles.first {
            $0.removalID == removed.id && ($0.location == nil || $0.location == removed.preserved)
        }
        let files = PreservedFiles(
            id: earlier?.id ?? UUID(), accountName: accountName, server: server, location: removed.preserved,
            separateItems: removed.separateItems, lostItems: removed.lostItems, notes: removed.notes,
            date: earlier?.date ?? .now, removalID: removed.id, holdsNoFiles: removed.holdsNoFiles
        )
        preservedFiles.removeAll { $0.id == files.id }
        preservedFiles.append(files)
        do {
            try services.preservedFiles.add(files)
            // The items that are missing are saved only with the removal.
            if files.lostItems.isEmpty { forgetRemoval(removed.id) }
            return true
        } catch {
            logger.error("Could not save where files were preserved: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            unsavedPreservedFiles.insert(files.id)
            return false
        }
    }

    /// Lets one change at a time work on an account; a second one ends as cancelled.
    private func changing<Value>(_ session: AccountSession, _ change: () async throws -> Value) async throws -> Value {
        guard sessions.contains(where: { $0 === session }), changing.insert(session.id).inserted else {
            throw CancellationError()
        }
        do {
            defer { changing.remove(session.id) }
            return try await change()
        } catch {
            // The launch skips a session while it is being changed.
            if !session.isStarted, sessions.contains(where: { $0 === session }) { await session.start() }
            throw error
        }
    }

    // MARK: - Saved list

    /// Another copy of the app could have changed the list, and saving would drop its accounts.
    private func checkSavedList() throws {
        guard try services.store.load() == savedAccounts else { throw AccountError.accountListChanged }
    }

    private func save(_ changed: [Account]) throws {
        try checkSavedList()
        try services.store.save(changed)
        savedAccounts = changed
        accounts = changed
    }

    private func forget(_ id: Account.ID) throws {
        // Kept even if saving fails, so that the next save does not bring the account back.
        accounts?.removeAll { $0.id == id }
        if let accounts { try save(accounts) }
    }

    // MARK: - Checking

    func checkForChanges() async {
        await withDiscardingTaskGroup { group in
            for session in sessions { group.addTask { await session.checkForChanges() } }
        }
    }

    // MARK: - Passwords

    /// For a problem report, which removes them.
    func reportCredentials() async -> (credentials: [ReportCredential], isComplete: Bool) {
        var credentials: [ReportCredential] = []
        var isComplete = true
        for account in sessions.map(\.account) + accountsToRevoke {
            do {
                guard let password = try await savedPassword(of: account.id) else { continue }
                credentials.append(ReportCredential(
                    logins: [account.loginName, account.userID], password: password, server: account.serverLabel
                ))
            } catch {
                logger.error("Could not read a password for a report: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                isComplete = false
            }
        }
        return (credentials, isComplete)
    }

    private func savedPassword(of id: Account.ID) async throws -> String? {
        try await AccountServices.offMainActor { [passwords = services.passwords] in try passwords.password(for: id) }
    }

    private func savePassword(_ password: String, for id: Account.ID) async throws {
        try await AccountServices.offMainActor { [passwords = services.passwords] in
            try passwords.save(password, for: id)
        }
    }

    @discardableResult
    private func deletePassword(of id: Account.ID) async -> Bool {
        do {
            try await AccountServices.offMainActor { [passwords = services.passwords] in
                try passwords.deletePassword(for: id)
            }
            return true
        } catch {
            logger.error("Could not delete a password: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    private func deleteLeftovers(of id: Account.ID) async {
        await deletePassword(of: id)
        deleteSupportFiles(of: id)
    }

    private func deleteSupportFiles(of id: Account.ID) {
        do {
            try services.folders.deleteSupportFiles(id: id)
        } catch {
            logger.error("Could not delete the files of a removed folder: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
    }

    private func revokingPasswordOnFailure<Value>(
        of result: LoginResult, _ use: (any AccountServer) async throws -> Value
    ) async throws -> Value {
        let server = services.server(result.server, result.loginName, result.appPassword)
        do {
            return try await use(server)
        } catch {
            await revokePassword(of: server)
            throw error as? ServerError == .cancelled ? CancellationError() : error
        }
    }

    /// Returns whether the server no longer accepts the password.
    @discardableResult
    private func revokePassword(of server: any AccountServer) async -> Bool {
        // A task of its own, because a cancelled sign-in must still revoke its password.
        let revocation = Task { try await server.revokePassword() }
        guard case let .failure(error) = await revocation.result else { return true }
        logger.error("Could not revoke a password: \(error.logCode, privacy: .public), \(String(describing: error), privacy: .private)")
        return error as? ServerError == .unauthorized
    }

    private static let firstFolderPause = Duration.seconds(2)
    private static let longestFolderPause = Duration.seconds(60)
    private static let firstRevocationPause = Duration.seconds(60)
    private static let longestRevocationPause = Duration.seconds(3600)

    /// Tries again until the server no longer accepts any password of a removed account.
    private func followRevocations(startingAfter pause: Duration) {
        guard !hasReadAccountsToRevoke || !accountsToRevoke.isEmpty, revocations == nil else { return }
        revocations = Task { [weak self, sleep = services.sleep] in
            var pause = pause
            while !Task.isCancelled {
                if pause > .zero { await sleep(pause) }
                guard !Task.isCancelled, let self, await !revokeWaitingPasswords() else { return }
                pause = min(max(pause * 2, Self.firstRevocationPause), Self.longestRevocationPause)
            }
        }
    }

    /// Returns whether nothing is left to do.
    private func revokeWaitingPasswords() async -> Bool {
        if !hasReadAccountsToRevoke { saveAccountsToRevoke() }
        for account in accountsToRevoke { await revokePassword(ofRemoved: account) }
        let isDone = hasReadAccountsToRevoke && accountsToRevoke.isEmpty
        if isDone { revocations = nil }
        return isDone
    }

    /// Returns whether nothing is left to do.
    @discardableResult
    private func revokePassword(ofRemoved account: Account) async -> Bool {
        do {
            if let password = try await savedPassword(of: account.id) {
                let server = services.server(account.server, account.loginName, password)
                guard await revokePassword(of: server) else { return false }
            }
        } catch {
            logger.error("Could not read a password to revoke it: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return false
        }
        guard await deletePassword(of: account.id) else { return false }
        accountsToRevoke.removeAll { $0.id == account.id }
        saveAccountsToRevoke()
        return true
    }

    /// Adds the saved list to the accounts removed since the launch. Returns whether it was read.
    @discardableResult
    private func readAccountsToRevoke() -> Bool {
        guard !hasReadAccountsToRevoke else { return true }
        do {
            let saved = try services.accountsToRevoke.load()
            accountsToRevoke = saved.filter { !accountsToRevoke.contains($0) } + accountsToRevoke
            hasReadAccountsToRevoke = true
        } catch {
            logger.error("Could not read which passwords to revoke: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        return hasReadAccountsToRevoke
    }

    /// Returns whether the list will survive a restart.
    @discardableResult
    private func saveAccountsToRevoke() -> Bool {
        guard readAccountsToRevoke() else { return false }
        do {
            try services.accountsToRevoke.save(accountsToRevoke)
            return true
        } catch {
            logger.error("Could not save which passwords to revoke: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    // MARK: - EngineEvents

    func engineReported(status: String, domain: String) {
        guard let activity = EngineActivity(report: status) else {
            logger.error("The engine reported an unknown status")
            return
        }
        session(ofDomain: domain)?.engineReported(activity)
    }

    func engineFailuresChanged(domain: String) {
        session(ofDomain: domain)?.engineFailuresChanged()
    }

    func engineExcluded(path: String, name: String, reason: String, domain: String) {
        session(ofDomain: domain)?.engineExcluded(SyncProblem(path: path, name: name, reason: reason))
    }

    func openInBrowser(fileID: String, domain: String) {
        if let address = address(ofFile: fileID, domain: domain) { NSWorkspace.shared.open(address) }
    }

    func copyLink(fileID: String, domain: String) {
        guard let address = address(ofFile: fileID, domain: domain) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address.absoluteString, forType: .string)
    }

    private func address(ofFile fileID: String, domain: String) -> URL? {
        session(ofDomain: domain).flatMap { Self.address(ofFile: fileID, on: $0.account) }
    }

    private func session(ofDomain domain: String) -> AccountSession? {
        sessions.first { $0.id == UUID(uuidString: domain) }
    }

    static func address(ofFile fileID: String, on account: Account) -> URL? {
        guard !fileID.isEmpty, fileID.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return account.server.appending(path: "index.php/f/\(fileID)")
    }
}

extension Error {
    /// For the system log: unlike a description, these name no file and no server.
    var logCode: String { "\((self as NSError).domain) \((self as NSError).code)" }
}
