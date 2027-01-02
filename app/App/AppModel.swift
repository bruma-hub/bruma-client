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
    case wipeOrdered
    /// The server ordered a wipe that could not be saved, so nothing was removed.
    case wipeNotSaved
    /// Its password is gone, and an account without one and without a folder is dropped at the next launch.
    case noPasswordToRebuild
    /// The new folder would stay empty.
    case rebuildWithoutServer(isRefused: Bool)
    /// The old folder is gone.
    case folderNotAdded(preservedFiles: URL?)
    case folderNotAnswering
    /// The message of a `FolderRemovalError`, about the rebuild.
    case folderNotRebuilt(String)
    case rebuiltButNotRecorded(URL)

    private static func subject(_ holdsNoFiles: Bool) -> String {
        holdsNoFiles ? "Links and empty folders" : "Files and edits"
    }

    /// For where the removal is already said.
    static func passwordAdvice(server: String) -> String {
        "Its app password still works. " + revocationAdvice(server: server)
    }

    private static func revocationAdvice(server: String) -> String {
        "Bruma may not be able to revoke it later. Revoke it in the security settings on \(server)."
    }

    var errorDescription: String? {
        switch self {
            case .wipeOrdered:
                "Your server ordered this account to be wiped from this Mac."
            case .wipeNotSaved:
                "The account was not removed. Your server ordered it to be wiped, and Bruma could not save that order. Make sure that this Mac has enough free space, and try again."
            case .alreadyAdded:
                "This account is already added."
            case let .differentUser(expected):
                "This folder belongs to \(expected). Sign in with that account."
            case .accountsNotLoaded:
                "Accounts can’t be changed because the saved list of accounts could not be read."
            case .accountListChanged:
                "Another copy of Bruma changed the list of accounts. Nothing was changed. Quit Bruma and open it again."
            case let .preservedFilesNotRecorded(location, holdsNoFiles):
                "The account was removed. \(Self.subject(holdsNoFiles)) that were not uploaded are in “\(location.path(percentEncoded: false))”, but Bruma could not save this location."
            case let .preservedIncompletely(problem):
                "The account was removed. \(problem)"
            case let .passwordNotRevoked(server):
                "The account was removed, but its app password still works. " + Self.revocationAdvice(server: server)
            case .noPasswordToRebuild:
                "The Finder folder was not rebuilt, because this account has no saved password. Sign in again first."
            case let .rebuildWithoutServer(isRefused):
                isRefused
                    ? "The Finder folder was not rebuilt, because the server refused this account’s sign-in. Sign in again first."
                    : "The Finder folder was not rebuilt, because the server did not answer, and the new folder would stay empty. Try again when the server can be reached."
            case let .folderNotAdded(preservedFiles):
                "The old Finder folder was removed, but macOS did not add the new one. Bruma adds it the next time it opens."
                    + (preservedFiles.map { " Files and edits that were not uploaded are in “\($0.path(percentEncoded: false))”." } ?? "")
            case .folderNotAnswering:
                "macOS did not answer."
            case let .folderNotRebuilt(reason):
                reason
            case let .rebuiltButNotRecorded(location):
                "The Finder folder was rebuilt. Files and edits that were not uploaded are in “\(location.path(percentEncoded: false))”, but Bruma could not save this location."
            case let .removalNotSaved(preservedFiles, holdsNoFiles):
                "The account was removed, but the list of accounts could not be saved. The account can appear again the next time you open Bruma."
                    + (preservedFiles.map {
                        " \(Self.subject(holdsNoFiles)) that were not uploaded are in “\($0.path(percentEncoded: false))”."
                    } ?? "")
        }
    }
}

/// A folder macOS has not finished changing within the limit. The app goes on waiting for it.
struct UnfinishedFolder: Equatable {
    let id = UUID()
    let change: FolderChange
    /// Name and server.
    let account: String
    let date = Date.now
}

/// What the server says when asked whether it ordered a wipe.
enum WipeAnswer { case ordered, notOrdered, silent }

/// The accounts on this Mac, each with its session.
@MainActor @Observable final class AppModel: EngineEvents {
    private(set) var sessions: [AccountSession] = []
    private(set) var startupProblem: String?
    /// False while a new account could not be saved.
    var canAddAccount: Bool { startupProblem == nil }
    /// What the user chose. An account shows it once its engine has answered.
    private(set) var isPaused = false
    /// Files not uploaded yet that macOS kept from removed folders, until the user dismisses them.
    private(set) var preservedFiles: [PreservedFiles] = []
    /// Why entries of `preservedFiles` can be missing, now or after a restart.
    var preservedFilesProblem: String? {
        let problems = [
            hasUnreadPreservedFiles ? "The list of preserved files could not be read. Some of them can be missing here." : nil,
            unsavedPreservedFiles.isEmpty ? nil
                : "The location of some preserved files could not be saved. Note it before you quit Bruma.",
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

    /// One list for all accounts: the names of what is not uploaded while new.
    private(set) var ignoredPatterns: IgnoredPatterns

    /// Nil if the pattern was added.
    func addIgnoredPattern(_ pattern: String) -> IgnoredPatterns.Refusal? {
        var patterns = ignoredPatterns
        if let refusal = patterns.add(pattern) { return refusal }
        use(patterns)
        return nil
    }

    func removeIgnoredPattern(_ pattern: String) {
        var patterns = ignoredPatterns
        patterns.remove(pattern)
        if patterns != ignoredPatterns { use(patterns) }
    }

    private func use(_ patterns: IgnoredPatterns) {
        services.saveAddedPatterns(patterns.added)
        ignoredPatterns = patterns
        for session in sessions { session.sendIgnoredPatterns() }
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

    private(set) var unfinishedFolders: [Account.ID: UnfinishedFolder] = [:]
    /// Accounts whose change waits for macOS beyond the limit. They keep no other account waiting.
    private(set) var heldUp: Set<Account.ID> = []
    /// What macOS is asked about a folder and has not answered; a removal returns what it set aside.
    @ObservationIgnored private var folderRequests: [Account.ID: Task<RemovedFolder?, any Error>] = [:]
    /// What the removal of a rebuild set aside, while the rebuild is not over.
    @ObservationIgnored private var rebuildLeftovers: [Account.ID: RemovedFolder] = [:]
    /// The request of a change a wipe took over.
    @ObservationIgnored private var overtakenRequests: [Account.ID: Task<RemovedFolder?, any Error>] = [:]
    /// Passwords deleted while macOS held up a wipe, kept in memory alone to report it when it ends.
    @ObservationIgnored private var passwordsToReport: [Account.ID: String] = [:]

    /// What the last removal of an account recorded about its files.
    private(set) var removalRecords: [Account.ID: PreservedFiles] = [:]
    /// The listed warning that the app password of a removed account still works.
    private(set) var passwordWarnings: [Account.ID: PreservedFiles.ID] = [:]

    /// The wipes the user has not dismissed, also those of earlier runs.
    var wipeNotices: [PreservedFiles] { preservedFiles.filter(\.isWipeOrder) }
    var keepsChangesOnWipe: Bool { services.wipes.hasBeenDamaged || services.keepsChangesOnWipe() }

    /// For Settings: what the user chose, and whether a damaged list of wipes keeps changes instead.
    private(set) var chosenKeepsChangesOnWipe = false
    private(set) var isWipeListDamaged = false
    var shownKeepsChangesOnWipe: Bool { isWipeListDamaged || chosenKeepsChangesOnWipe }

    func readWipeSetting() {
        chosenKeepsChangesOnWipe = services.keepsChangesOnWipe()
        isWipeListDamaged = services.wipes.hasBeenDamaged
    }

    /// A choice made after the damage counts again.
    func chooseKeepsChangesOnWipe(_ keeps: Bool) {
        // Saved first, so that the former choice never counts again.
        services.saveKeepsChangesOnWipe(keeps)
        do {
            try services.wipes.deleteDamagedCopies()
        } catch {
            logger.error("Could not delete a damaged list of wipes: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        readWipeSetting()
    }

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
    @ObservationIgnored private lazy var announcer = AttentionAnnouncer(
        notifier: services.notifier, saved: services.savedAttention, save: services.saveAttention
    )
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
    /// The wait a server asked for while it refused to revoke a password.
    @ObservationIgnored private var revocationThrottle = Duration.zero
    @ObservationIgnored private var wipes: [PendingWipe] = []
    /// An unread list is never replaced.
    @ObservationIgnored private var hasReadWipes = false
    @ObservationIgnored private var wipeTasks: [Account.ID: Task<Void, Never>] = [:]
    /// What was said once in this run, and wipes whose first try to reach the extension failed.
    @ObservationIgnored private var delayedWipes: Set<Account.ID> = []
    @ObservationIgnored private var unsavedOrders: Set<Account.ID> = []
    @ObservationIgnored private var failedForgets: Set<Account.ID> = []
    /// Accounts whose removal the user is deciding on, and orders confirmed meanwhile.
    @ObservationIgnored private var heldAccounts: Set<Account.ID> = []
    @ObservationIgnored private var heldOrders: [Account.ID: String] = [:]
    @ObservationIgnored private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "", category: "AppModel"
    )

    init(services: AccountServices) {
        self.services = services
        deletionWarning = services.savedDeletionWarning()
        isPaused = services.savedIsPaused()
        ignoredPatterns = IgnoredPatterns(builtIn: (try? services.ignoredPatterns()) ?? [], added: services.savedAddedPatterns())
    }

    /// Of all accounts.
    func setPaused(_ paused: Bool) {
        services.saveIsPaused(paused)
        isPaused = paused
        for session in sessions { session.pauseChanged() }
    }

    isolated deinit {
        folderChanges?.cancel()
        folderRetries?.cancel()
        revocations?.cancel()
        for task in wipeTasks.values { task.cancel() }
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
        readWipes()
        readWipeSetting()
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
            let request = Task { [folderService = services.folders] in try await folderService.folders() }
            guard await ends(request) else { throw AccountError.folderNotAnswering }
            folders = try await request.value
        } catch {
            logger.error("Could not read the folders: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            startupProblem = "macOS did not list the folders in Finder. No folder was changed. Quit Bruma and open it again."
            return false
        }
        startupProblem = nil
        do {
            saved = try services.store.load()
        } catch {
            logger.error("Could not read the accounts: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            startupProblem = "The list of accounts could not be read. No folder was changed."
            followWipes()
            return true
        }
        guard folders.isEmpty || services.store.fileExists else {
            startupProblem = "The list of accounts is missing, but there are folders in Finder. No folder was changed."
            followWipes()
            return true
        }

        // Before the list is set, because until then no account can be added. Also what an earlier removal could not delete.
        do {
            try services.folders.deleteLogs(keeping: Set(folders.keys).union(saved.map(\.id)))
        } catch {
            logger.error("Could not delete the logs of removed folders: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        savedAccounts = saved
        // An account being wiped must get no folder and no session again, also if the list still has it.
        let wiping = Set(wipes.map(\.account.id))
        let remaining = saved.filter { !wiping.contains($0.id) }
        accounts = remaining
        // Before the records are finished, and forgotten.
        for id in wiping { collectTraces(of: id) }
        let finished = await services.folders.finishRemovals(existing: Set(folders.keys))
        for removed in finished {
            if wiping.contains(removed.folderID) {
                takeOver(removed, forWipeOf: removed.folderID)
                continue
            }
            let account = saved.first { $0.id == removed.folderID }
            record(removed, accountName: account?.listName(among: saved) ?? removed.name, server: account?.serverLabel)
        }
        // Its folder is removed as the wipe says, not as one without an account.
        let plan = await reconcile(
            remaining, with: folders.filter { !wiping.contains($0.key) },
            staysRemoved: Set(finished.filter(\.mustStayRemoved).map(\.folderID))
        )
        sessions = (accounts ?? []).map { makeSession($0) }
        isLoaded = true
        followWipes()
        // First the accounts with a folder, which must not wait for macOS to answer about another one.
        let missing = Set(plan.add.map(\.id))
        for session in sessions where !missing.contains(session.id) { await startAtLaunch(session) }
        await withDiscardingTaskGroup { group in
            for session in sessions where missing.contains(session.id) {
                group.addTask { await self.addMissingFolder(session) }
            }
        }
        await withDiscardingTaskGroup { group in
            for id in plan.remove { group.addTask { await self.removeFolderWithoutAccount(id) } }
        }
        return true
    }

    /// An account can be removed or signed in again while another one starts.
    private func startAtLaunch(_ session: AccountSession) async {
        let isCurrent = sessions.contains { $0 === session } && !changing.contains(session.id)
        if isCurrent, !session.isStarted { await session.start() }
    }

    private func addMissingFolder(_ session: AccountSession) async {
        let account = session.account
        let addition = requestFolder(of: account)
        if await ends(addition) {
            await finishAdding(addition, of: account)
            await startAtLaunch(session)
        } else {
            let entry = markUnfinished(.adding, of: account)
            await startAtLaunch(session)
            follow(addition, of: session, saying: entry)
        }
    }

    private func requestFolder(of account: Account) -> Task<RemovedFolder?, any Error> {
        let request = Task { [folders = services.folders] () -> RemovedFolder? in
            try await folders.addFolder(id: account.id, displayName: account.folderName)
            return nil
        }
        folderRequests[account.id] = request
        return request
    }

    private func finishAdding(_ addition: Task<RemovedFolder?, any Error>, of account: Account) async {
        do {
            _ = try await addition.value
        } catch {
            logger.error("Could not add a missing folder: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        folderRequests[account.id] = nil
    }

    /// Not waited for: macOS may never answer.
    private func follow(_ addition: Task<RemovedFolder?, any Error>, of session: AccountSession, saying entry: UnfinishedFolder) {
        Task {
            await finishAdding(addition, of: session.account)
            finishUnfinished(entry, of: session.id)
            await session.refreshFolder()
        }
    }

    private func removeFolderWithoutAccount(_ id: Account.ID) async {
        let removal: Task<Void, any Error> = Task {
            do {
                let removed = try await services.folders.removeFolder(id: id)
                record(removed, accountName: removed.name, server: nil)
                await deleteLeftovers(of: id)
            } catch {
                logger.error("Could not remove a folder without account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            }
        }
        _ = await ends(removal)
    }

    /// Drops what an earlier run left of accounts, and returns which folders are to be added and removed.
    private func reconcile(
        _ accounts: [Account], with folders: [UUID: AccountFolder], staysRemoved: Set<UUID>
    ) async -> (add: [Account], remove: [UUID]) {
        let plan = Reconciliation.plan(accounts: accounts, domainIDs: Array(folders.keys))
        var add: [Account] = []
        for account in plan.add {
            if await isLeftover(account) {
                logger.notice("Dropping account \(account.id.uuidString, privacy: .private): it was removed or never added")
                forgetShares(of: account.id)
                await services.notifier.withdraw(account: account.id)
                do {
                    try forget(account.id)
                } catch {
                    logger.error("Could not forget an account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                }
                continue
            }
            if !staysRemoved.contains(account.id) { add.append(account) }
        }
        return (add, plan.remove)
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

    // MARK: - Waiting for macOS

    /// macOS can leave a request about a folder unanswered for good. Returns whether this one ended within the limit.
    private func ends<Value: Sendable>(_ request: Task<Value, any Error>) async -> Bool {
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        let watch = Task {
            _ = await request.result
            answer.yield(true)
        }
        let limit = Task { [sleep = services.sleepBeforeSayingMacOSIsSlow] in
            await sleep(Self.folderLimit)
            if !Task.isCancelled { answer.yield(false) }
        }
        defer {
            watch.cancel()
            limit.cancel()
        }
        // A task of its own, because a cancelled caller must still learn how the request ended.
        return await Task {
            for await isAnswered in answers { return isAnswered }
            return false
        }.value
    }

    private func markUnfinished(_ change: FolderChange, of account: Account) -> UnfinishedFolder {
        let entry = UnfinishedFolder(change: change, account: "\(account.displayName) — \(account.serverLabel)")
        logger.error("macOS has not finished changing a folder")
        heldUp.insert(account.id)
        unfinishedFolders[account.id] = entry
        return entry
    }

    private func finishUnfinished(_ entry: UnfinishedFolder, of id: Account.ID) {
        heldUp.remove(id)
        if unfinishedFolders[id]?.id == entry.id { unfinishedFolders[id] = nil }
    }

    /// Goes on waiting after the limit, and says meanwhile that macOS has not finished.
    private func waiting<Value: Sendable>(
        for request: Task<Value, any Error>, _ change: FolderChange, of account: Account, whenSlow: () async -> Void = {}
    ) async throws -> Value {
        if await ends(request) { return try await request.value }
        let entry = markUnfinished(change, of: account)
        defer { finishUnfinished(entry, of: account.id) }
        await whenSlow()
        return try await request.value
    }

    /// Times only the request to macOS itself, not the reading and copying around it.
    private func askingMacOS(
        _ change: FolderChange, of account: Account, whenSlow: @escaping @MainActor @Sendable () async -> Void
    ) -> MacOSRequest {
        { request in
            try await self.waiting(for: Task { try await request() }, change, of: account, whenSlow: whenSlow)
        }
    }

    /// A wipe ordered while macOS held up a change ends the session, also if it is done by now.
    private func isTakenOver(_ session: AccountSession) -> Bool { !sessions.contains { $0 === session } }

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

            var isAdded = false
            do {
                try await savePassword(result.appPassword, for: account.id)
                try Task.checkCancellation()
                try insert(account)
                let addition = requestFolder(of: account)
                isAdded = await ends(addition)
                if isAdded {
                    defer { folderRequests[account.id] = nil }
                    _ = try await addition.value
                }
                try Task.checkCancellation()
            } catch {
                await undoAdding(account)
                throw error
            }

            let session = makeSession(account)
            sessions.append(session)
            // The account stays, and the next launch adds the folder if macOS never does.
            let unanswered = isAdded ? nil : folderRequests[account.id]
            let entry = unanswered.map { _ in markUnfinished(.adding, of: account) }
            await session.start()
            if let unanswered, let entry { follow(unanswered, of: session, saying: entry) }
            return session
        }
    }

    private func makeSession(_ account: Account) -> AccountSession {
        let session = AccountSession(account: account, services: services, events: self)
        session.onWipeOrdered = { [weak self, weak session] password in
            if let session { await self?.wipeOrdered(session, confirmedFor: password) }
        }
        return session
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
            let removal: Task<Void, any Error> = Task {
                var removed = try await services.folders.removeFolder(id: account.id)
                // Nobody could put anything into a folder that was never turned on.
                if removed.preserved == nil { removed.notes.remove(.notChecked) }
                record(removed, accountName: account.displayName, server: account.serverLabel)
            }
            if await ends(removal) { try await removal.value }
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
                // An order for the former password would be lost with it.
                if let previous, try await services.server(current.server, current.loginName, previous).isWipeOrdered() {
                    // While a removal is being decided, the order waits for the decision.
                    if heldAccounts.contains(session.id) {
                        heldOrders[session.id] = previous
                        throw AccountError.wipeOrdered
                    }
                    guard await beginWipe(of: session) else { throw AccountError.wipeNotSaved }
                    throw AccountError.wipeOrdered
                }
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
    func removeAccount(_ session: AccountSession, isServerAsked: Bool = false) async throws -> URL? {
        try Task.checkCancellation()
        return try await Task {
            try await changing(session) { try await remove(session, isServerAsked: isServerAsked) }
        }.value
    }

    private func remove(_ session: AccountSession, isServerAsked: Bool) async throws -> URL? {
        removalRecords[session.id] = nil
        passwordWarnings[session.id] = nil
        try checkSavedList()
        // A removal by hand is no way around an order. Whoever removes an account is told that changes are kept, so
        // an order found now keeps them.
        var isOrdered = false
        if !isServerAsked { isOrdered = await askAboutWipe(session) == .ordered }
        if let held = heldOrders[session.id], !isOrdered { isOrdered = (try? await savedPassword(of: session.id)) == held }
        if isOrdered {
            guard await beginWipe(of: session, keepingChanges: true) else { throw AccountError.wipeNotSaved }
            return nil
        }
        if await !session.deletePassword() {
            // Not a reason to keep the account: macOS preserves pending changes by itself, and the password is
            // revoked below. A folder that is turned off never has an engine to ask.
            logger.error("The engine did not delete its password")
        }
        let folder: RemovedFolder
        defer { folderRequests[session.id] = nil }
        do {
            let asking = askingMacOS(.removal, of: session.account) { session.watchForWipes() }
            let removal = Task { [folders = services.folders, id = session.id] () -> RemovedFolder? in
                try await folders.removeFolder(id: id, asking: asking)
            }
            folderRequests[session.id] = removal
            guard let removed = try await removal.value else { return nil }
            folder = removed
        } catch {
            // The wipe that took over says what happens.
            if isTakenOver(session) { return nil }
            await session.start()
            throw error
        }
        // An order heard while macOS held up the removal takes over, with what it set aside.
        if isTakenOver(session) { return nil }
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
        session.endShareNotices()
        forgetShares(of: session.id)
        do {
            try forget(session.id)
        } catch {
            logger.error("Could not save a removal: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            failure = .removalNotSaved(preservedFiles: location, holdsNoFiles: folder.holdsNoFiles)
        }
        session.releaseFormerPasswords()
        session.stop()
        sessions.removeAll { $0 === session }
        // Before the server is asked for anything, because the folder's database holds names of files.
        deleteSupportFiles(of: account.id)
        await services.notifier.withdraw(account: account.id)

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
        if failure == nil, let problem = preservedFiles.last(where: { $0.removalID == folder.id })?.problem {
            failure = .preservedIncompletely(problem)
        }
        if let failure { throw failure }
        return location
    }

    // MARK: - Rebuilding a folder

    /// Replaces the account's folder in Finder by a new one; the account and its password stay. Returns the location of
    /// the files that were not uploaded yet, if there were any.
    /// Once it has begun, it finishes even if its caller is cancelled.
    func rebuildFolder(of session: AccountSession, isServerAsked: Bool = false) async throws -> URL? {
        try Task.checkCancellation()
        return try await Task {
            try await changing(session) { try await rebuild(session, isServerAsked: isServerAsked) }
        }.value
    }

    private func rebuild(_ session: AccountSession, isServerAsked: Bool) async throws -> URL? {
        removalRecords[session.id] = nil
        let account = session.account
        var isOrdered = false
        if !isServerAsked { isOrdered = await askAboutWipe(session) == .ordered }
        if let held = heldOrders[session.id], !isOrdered { isOrdered = (try? await savedPassword(of: session.id)) == held }
        if isOrdered {
            guard await beginWipe(of: session, keepingChanges: true) else { throw AccountError.wipeNotSaved }
            throw AccountError.wipeOrdered
        }
        guard let password = try await savedPassword(of: account.id) else { throw AccountError.noPasswordToRebuild }
        // The answer would be given to a folder that is gone.
        if session.isAnsweringDatabase { throw CancellationError() }
        await session.refreshFolder()
        guard session.folderState == .on else { throw Self.notRebuilt(session.folderState == .off ? .turnedOff : .notLocated) }
        do throws(ServerError) {
            _ = try await services.server(account.server, account.loginName, password).currentUser()
        } catch {
            throw AccountError.rebuildWithoutServer(isRefused: error == .unauthorized)
        }

        // Before the removal, because only the old folder's engine can delete its own copy.
        let isForgotten = await session.deletePassword()
        let folder: RemovedFolder
        defer {
            folderRequests[account.id] = nil
            rebuildLeftovers[account.id] = nil
        }
        do {
            let asking = askingMacOS(.rebuild, of: account) { session.watchForWipes() }
            let removal = Task { [folders = services.folders] () -> RemovedFolder? in
                try await folders.removeFolderToRebuild(id: account.id, asking: asking)
            }
            folderRequests[account.id] = removal
            guard let removed = try await removal.value else { return nil }
            folder = removed
        } catch {
            if isTakenOver(session) { return nil }
            await session.start()
            if let error = error as? FolderRemovalError { throw Self.notRebuilt(error) }
            throw error
        }
        // An order heard while macOS held up the removal takes over, with what it set aside.
        if isTakenOver(session) { return nil }
        rebuildLeftovers[account.id] = folder
        // Before the database is deleted, and before anything that can fail.
        let isRecorded = record(
            folder, accountName: account.listName(among: sessions.map(\.account)), server: account.serverLabel
        )
        removalRecords[account.id] = preservedFiles.last { $0.removalID == folder.id }
        session.releaseFormerPasswords()
        session.stop()
        deleteSupportFiles(of: account.id)

        let replacement = makeSession(account)
        if let index = sessions.firstIndex(where: { $0 === session }) { sessions[index] = replacement }
        do {
            let addition = requestFolder(of: account)
            _ = try await waiting(for: addition, .adding, of: account) { replacement.watchForWipes() }
        } catch {
            if isTakenOver(replacement) { return nil }
            logger.error("Could not add the new folder: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            await replacement.start()
            throw AccountError.folderNotAdded(preservedFiles: folder.preserved)
        }
        if isTakenOver(replacement) { return nil }
        // A session saved for the domain would miss its database in the new folder, and ask about it.
        if !isForgotten, let added = try? await services.folders.folders()[account.id] { _ = await makeEngineForget(added) }
        await replacement.start()

        if let location = folder.preserved, !isRecorded { throw AccountError.rebuiltButNotRecorded(location) }
        return folder.preserved
    }

    private static func notRebuilt(_ error: FolderRemovalError) -> AccountError {
        .folderNotRebuilt(error.message(outcome: "The Finder folder was not rebuilt"))
    }

    // MARK: - Remote wipe

    private func wipeOrdered(_ session: AccountSession, confirmedFor password: String) async {
        // A change macOS holds up cannot be waited for.
        if unfinishedFolders[session.id] != nil {
            if (try? await savedPassword(of: session.id)) == password { await beginWipe(of: session) }
            return
        }
        if heldAccounts.contains(session.id) {
            heldOrders[session.id] = password
            return
        }
        // A busy account is asked about again at the next refusal.
        try? await changing(session) {
            // The answer is for one app password, which can have been replaced since.
            guard try await savedPassword(of: session.id) == password else { return }
            await beginWipe(of: session)
        }
    }

    /// Asks whether the server orders the account wiped, and gives up after a few seconds.
    func askAboutWipe(_ session: AccountSession) async -> WipeAnswer {
        // Without a password there is nothing to ask with.
        guard let password = try? await savedPassword(of: session.id) else { return .notOrdered }
        let account = session.account
        let server = services.server(account.server, account.loginName, password)
        let (answers, answer) = AsyncStream.makeStream(of: WipeAnswer.self)
        // Not a task group, which would wait for a request that does not end when cancelled.
        let question = Task {
            do {
                answer.yield(try await server.isWipeOrdered() ? .ordered : .notOrdered)
            } catch {
                answer.yield(.silent)
            }
        }
        let limit = Task { [sleep = services.sleepBeforeGivingUpOnRemovalQuestion] in
            await sleep(Self.removalQuestionLimit)
            answer.yield(.silent)
        }
        defer {
            question.cancel()
            limit.cancel()
        }
        for await first in answers { return first }
        return .silent
    }

    /// An order that comes while the user decides on a removal waits for the decision.
    func holdOrders(of id: Account.ID) {
        heldAccounts.insert(id)
    }

    func releaseOrders(of id: Account.ID) async {
        heldAccounts.remove(id)
        guard let password = heldOrders.removeValue(forKey: id),
              let session = sessions.first(where: { $0.id == id }) else { return }
        await wipeOrdered(session, confirmedFor: password)
    }

    /// Carries out an order the user has just been told about.
    func carryOutOrder(_ session: AccountSession, keepingChanges: Bool) async {
        try? await changing(session) { _ = await beginWipe(of: session, keepingChanges: keepingChanges) }
    }

    /// Nothing is removed before the order is saved, so that it survives the app. The next refusal tries again.
    @discardableResult
    private func beginWipe(of session: AccountSession, keepingChanges: Bool? = nil) async -> Bool {
        let account = session.account
        let wipe = PendingWipe(
            account: account, keepsChanges: keepingChanges ?? keepsChangesOnWipe,
            followsDamagedList: services.wipes.hasBeenDamaged
        )
        guard hasReadWipes, saveWipes(wipes.filter { $0.account.id != session.id } + [wipe]) else {
            if unsavedOrders.insert(account.id).inserted {
                // Under the account's identifier, so that a later run can take it back.
                note(
                    "Your server ordered this account to be wiped from this Mac, but Bruma could not save the order, so nothing was removed. It tries again.",
                    accountName: account.displayName, server: account.serverLabel, id: account.id
                )
            }
            return false
        }
        unsavedOrders.remove(account.id)
        dismissIfListed(account.id)
        // What a change that is not over asked of macOS now belongs to the wipe, and so does what was set aside,
        // which is taken over at once: it is gone from memory after a restart.
        overtakenRequests[account.id] = folderRequests[account.id]
        collectTraces(of: account.id)
        if let removed = rebuildLeftovers[account.id] { takeOver(removed, forWipeOf: account.id) }
        eraseSetAside(of: account.id)
        unfinishedFolders[account.id] = nil
        removalRecords[account.id] = nil
        session.releaseFormerPasswords()
        session.endShareNotices()
        session.stop()
        sessions.removeAll { $0 === session }
        // It stays in the saved list until the wipe ends.
        accounts?.removeAll { $0.id == session.id }
        followWipe(session.id)
        return true
    }

    private func dismissIfListed(_ id: PreservedFiles.ID) {
        guard preservedFiles.contains(where: { $0.id == id }) else { return }
        do {
            try dismissPreservedFiles(id)
        } catch {
            logger.error("Could not dismiss a message: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
    }

    private func followWipes() {
        for wipe in wipes { followWipe(wipe.account.id) }
    }

    private func followWipe(_ id: Account.ID) {
        guard wipeTasks[id] == nil else { return }
        wipeTasks[id] = Task { [weak self, sleep = services.sleepBetweenWipeChecks] in
            var pause = Self.firstRevocationPause
            while !Task.isCancelled {
                // Not held during the pause, so that the model can go.
                if await self?.carryOutWipe(of: id) != false { break }
                await sleep(pause)
                pause = min(pause * 2, Self.longestRevocationPause)
            }
            self?.wipeTasks[id] = nil
        }
    }

    /// Goes as far as it can from where the saved order stands. Returns whether nothing is left to do.
    private func carryOutWipe(of id: Account.ID) async -> Bool {
        guard var wipe = wipes.first(where: { $0.account.id == id }) else { return true }
        let account = wipe.account
        if !wipe.isWiped {
            // First, so that the names in notifications go also while the folder cannot be removed yet.
            forgetShares(of: id)
            // Not waited for: nothing may hold up the wipe.
            Task { [notifier = services.notifier] in await notifier.withdraw(account: id) }
            defer {
                if unfinishedFolders[id]?.change == .wipe {
                    unfinishedFolders[id] = nil
                    heldUp.remove(id)
                }
            }
            do {
                guard try await removeWipedFolder(of: id) else { return false }
                try services.folders.deleteSupportFiles(id: id)
            } catch {
                logger.error("Could not wipe an account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                if delayedWipes.insert(id).inserted { tellDelayed(wipe, by: error) }
                return false
            }
            eraseSetAside(of: id)
            guard let current = wipes.first(where: { $0.account.id == id }) else { return true }
            wipe = current
            if let left = whatIsLeft(of: wipe) {
                await giveUpWhatTheAppHolds(of: id)
                tellNotDone(wipe, left: left)
                return false
            }
            // Before it counts as done, so that the user is told also if the app ends here.
            tellWiped(wipe)
            wipe.isWiped = true
            // Seen to be gone. What an account added again puts at the same path is not this one's.
            wipe.places = nil
            wipe.isRemovalUnanswered = nil
            guard update(wipe) else { return false }
        }
        if !wipe.mayKeepExtensionPassword {
            guard whatIsLeft(of: wipe) == nil else { return false }
            do {
                // Without the password there is nothing to report with.
                if let password = try await savedPassword(of: id) ?? passwordsToReport[id] {
                    try await services.server(account.server, account.loginName, password).reportWipe()
                }
            } catch {
                logger.error("Could not report a wipe: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                return false
            }
        }
        guard await deletePassword(of: id), saveWipes(wipes.filter { $0.account.id != id }) else { return false }
        try? services.folders.forgetTraces(ofFolder: id)
        // Now the saved list can drop it. A list which cannot be saved drops it at a later launch.
        do {
            if let accounts { try save(accounts) }
        } catch {
            logger.error("Could not save the removal of a wiped account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        return true
    }

    /// Returns false if it is to be tried again.
    private func removeWipedFolder(of id: Account.ID) async throws -> Bool {
        guard let account = wipes.first(where: { $0.account.id == id })?.account else { return false }
        let giveUp: @MainActor @Sendable () async -> Void = { await self.giveUpWhatTheAppHolds(of: id) }
        // No second removal beside one that macOS has not answered.
        if let request = overtakenRequests[id] {
            let entry = markUnfinished(.wipe, of: account)
            await giveUp()
            let result = await request.result
            overtakenRequests[id] = nil
            finishUnfinished(entry, of: id)
            // The answer to adding a folder says nothing of an earlier removal.
            if case .success(nil) = result {} else { noteAnswerToRemoval(id) }
            if case let .success(removed?) = result { takeOver(removed, forWipeOf: id) }
        }
        collectTraces(of: id)

        let listing = Task { [folders = services.folders] in try await folders.folders() }
        let folder = try await waiting(for: listing, .wipe, of: account, whenSlow: giveUp)[id]
        guard var wipe = wipes.first(where: { $0.account.id == id }) else { return false }
        guard let folder else {
            guard wipe.keepsChanges else {
                try services.folders.forgetRemovals(ofFolder: id)
                return true
            }
            let removed = try await services.folders.removeFolder(id: id)
            takeOver(removed, forWipeOf: id)
            return true
        }
        // The extension goes with its folder, so its password is deleted first. It may not run for a
        // folder that is turned off, and then nothing can be known about its copy.
        let isForgotten = await makeEngineForget(folder)
        let location = try? await services.folders.location(of: folder)
        wipe = wipes.first { $0.account.id == id } ?? wipe
        // A failure stays known if the folder is turned off before the next try.
        if isForgotten || folder.isEnabled { wipe.mayKeepExtensionPassword = !isForgotten }
        if let location { wipe.addPlace(location.path(percentEncoded: false)) }
        guard update(wipe) else { return false }
        if !isForgotten, folder.isEnabled, failedForgets.insert(id).inserted { return false }

        let wasUnanswered = wipe.isRemovalUnanswered
        wipe.isRemovalUnanswered = true
        guard update(wipe) else { return false }
        var removed: RemovedFolder?
        do {
            if wipe.keepsChanges {
                let asking = askingMacOS(.wipe, of: account, whenSlow: giveUp)
                removed = try await services.folders.removeFolder(id: id, asking: asking)
            } else {
                let erasure = Task { [folders = services.folders] in try await folders.eraseFolder(id: id) }
                try await waiting(for: erasure, .wipe, of: account, whenSlow: giveUp)
            }
        } catch {
            noteRemovalOfWipe(id, isUnanswered: wasUnanswered)
            throw error
        }
        noteRemovalOfWipe(id, isUnanswered: false)
        if let removed { takeOver(removed, forWipeOf: id) }
        return true
    }

    private func noteRemovalOfWipe(_ id: Account.ID, isUnanswered: Bool?) {
        guard var wipe = wipes.first(where: { $0.account.id == id }) else { return }
        wipe.isRemovalUnanswered = isUnanswered
        update(wipe)
    }

    /// Once macOS answers a removal, what it set aside is known and dealt with.
    private func noteAnswerToRemoval(_ id: Account.ID) {
        guard var wipe = wipes.first(where: { $0.account.id == id }) else { return }
        wipe.mayHaveKeptFiles = nil
        update(wipe)
    }

    /// Keeps in the wipe what the records of removals say, before they go.
    private func collectTraces(of id: Account.ID) {
        guard var wipe = wipes.first(where: { $0.account.id == id }) else { return }
        let traces = services.folders.traces(ofFolder: id)
        traces.places.forEach { wipe.addPlace($0) }
        if traces.isUnanswered { wipe.isRemovalUnanswered = true }
        if traces.mayKeepFiles { wipe.mayHaveKeptFiles = true }
        update(wipe)
    }

    /// The one answer to whether a wiped account is erased: nil only if nothing of it is left anywhere it can be.
    private func whatIsLeft(of wipe: PendingWipe) -> (paths: [String], isUnseen: Bool)? {
        let id = wipe.account.id
        var places = (wipe.places ?? []) + [services.folders.supportFilesPath(id: id)]
        var kept: String?
        if wipe.keepsChanges {
            kept = wipe.outcome?.preserved?.path(percentEncoded: false)
        } else {
            places += services.folders.traces(ofFolder: id).setAside
        }
        let paths = Set(places).filter { $0 != kept && services.folders.isOnDisk($0) }.sorted()
        let isUnseen = overtakenRequests[id] != nil
            || (!wipe.keepsChanges && wipe.mayHaveKeptFiles == true)
            || (wipe.isRemovalUnanswered == true && (wipe.places ?? []).isEmpty)
        return paths.isEmpty && !isUnseen ? nil : (paths, isUnseen)
    }

    /// Erases what earlier removals set aside, unless the wipe keeps changes.
    private func eraseSetAside(of id: Account.ID) {
        guard wipes.first(where: { $0.account.id == id })?.keepsChanges == false else { return }
        let paths = services.folders.traces(ofFolder: id).setAside.filter { services.folders.isOnDisk($0) }
        for path in paths {
            do {
                try services.folders.erase(path)
            } catch {
                logger.error("Could not erase what a removal set aside: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            }
        }
        let erased = Set(paths.filter { !services.folders.isOnDisk($0) })
        for entry in preservedFiles {
            let listed = [entry.location, entry.separateItems].compactMap { $0?.path(percentEncoded: false) }
            if listed.contains(where: erased.contains) { dismissIfListed(entry.id) }
        }
    }

    /// What a removal set aside from an account belongs to its wipe: kept if the wipe keeps changes, else erased.
    private func takeOver(_ removed: RemovedFolder, forWipeOf id: Account.ID) {
        guard var wipe = wipes.first(where: { $0.account.id == id }) else { return }
        guard !wipe.keepsChanges else {
            if let outcome = Self.outcome(of: removed) {
                wipe.outcome = outcome
                update(wipe)
            }
            record(removed, accountName: wipe.account.displayName, server: wipe.account.serverLabel)
            return
        }
        var isErased = true
        for location in [removed.preserved, removed.separateItems].compactMap(\.self) {
            let isAccessing = location.startAccessingSecurityScopedResource()
            defer { if isAccessing { location.stopAccessingSecurityScopedResource() } }
            do {
                try FileManager.default.removeItem(at: location)
            } catch CocoaError.fileNoSuchFile {
            } catch {
                logger.error("Could not erase what a removal set aside: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                wipe.addPlace(location.path(percentEncoded: false))
                isErased = false
            }
        }
        update(wipe)
        if isErased {
            for entry in preservedFiles where entry.removalID == removed.id { dismissIfListed(entry.id) }
        }
        forgetRemoval(removed.id)
    }

    /// For a wipe macOS holds up: the password and what the app keeps itself go without waiting for the folder.
    private func giveUpWhatTheAppHolds(of id: Account.ID) async {
        collectTraces(of: id)
        guard let keepsChanges = wipes.first(where: { $0.account.id == id })?.keepsChanges else { return }
        deleteSupportFiles(of: id)
        if !keepsChanges {
            do {
                try services.folders.forgetRemovals(ofFolder: id)
            } catch {
                logger.error("Could not delete the copies of a wiped account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            }
        }
        guard let password = try? await savedPassword(of: id) else { return }
        passwordsToReport[id] = password
        guard await deletePassword(of: id), var wipe = wipes.first(where: { $0.account.id == id }) else { return }
        wipe.isPasswordDeleted = true
        update(wipe)
    }

    private func tellNotDone(_ wipe: PendingWipe, left: (paths: [String], isUnseen: Bool)) {
        guard delayedWipes.insert(wipe.account.id).inserted else { return }
        note(
            RemovalPrompt.wipeNotDone(
                places: left.paths, mayHaveKeptFiles: !wipe.keepsChanges && wipe.mayHaveKeptFiles == true
            ), accountName: wipe.account.displayName,
            server: wipe.account.serverLabel, id: wipe.account.id
        )
    }

    /// The extension keeps its own copy of the password. Returns whether it says that it deleted it.
    private func makeEngineForget(_ folder: AccountFolder) async -> Bool {
        let engine = services.engine(folder.domain, self)
        defer { engine.invalidate() }
        do {
            try await engine.connect()
        } catch {
            logger.error("No connection to delete the password: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return false
        }
        return await engine.deletePassword()
    }

    /// Nil for a folder of which the removal knows nothing, which has no name.
    private static func outcome(of removed: RemovedFolder) -> PendingWipe.Outcome? {
        guard !removed.name.isEmpty else { return nil }
        let files = PreservedFiles(
            accountName: "", server: nil, location: removed.preserved, separateItems: removed.separateItems,
            lostItems: removed.lostItems, notes: removed.notes
        )
        return PendingWipe.Outcome(
            preserved: removed.preserved, holdsNoFiles: removed.holdsNoFiles, problem: files.problem,
            isLocationUnknown: removed.notes.contains(.locationUnknown)
        )
    }

    private func tellDelayed(_ wipe: PendingWipe, by error: any Error) {
        // The errors of a removal by hand speak of an account that is still listed.
        let reason = switch error as? FolderRemovalError {
            case let .unreadable(path):
                " “\(path)” in its folder cannot be read. Select it in Finder and choose File > Get Info to change its permissions."
            case let .folderUnreadable(name):
                " Its folder “\(name)” cannot be read. Select it in Finder and choose File > Get Info to change its permissions."
            default: ""
        }
        note(
            "Your server ordered this account to be wiped from this Mac, which is not done yet. Bruma tries again.\(reason)",
            accountName: wipe.account.displayName, server: wipe.account.serverLabel, id: wipe.account.id
        )
    }

    private func tellWiped(_ wipe: PendingWipe) {
        let account = wipe.account
        dismissIfListed(wipe.account.id)
        let isReportable = wipe.isPasswordDeleted != true || passwordsToReport[account.id] != nil
        let message = RemovalPrompt.wiped(
            name: account.displayName, server: account.serverLabel, keptChanges: wipe.keepsChanges, outcome: wipe.outcome,
            isReported: !wipe.mayKeepExtensionPassword && isReportable,
            followsDamagedList: wipe.followsDamagedList, isPasswordDeleted: !isReportable
        )
        note(
            message, accountName: account.displayName, server: account.serverLabel, id: wipe.noticeID,
            location: wipe.outcome?.preserved, isWipeOrder: true
        )
    }

    private func readWipes() {
        do {
            wipes = try services.wipes.load()
            hasReadWipes = true
        } catch {
            logger.error("Could not read the ordered wipes: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
    }

    @discardableResult
    private func saveWipes(_ changed: [PendingWipe]) -> Bool {
        do {
            try services.wipes.save(changed)
            wipes = changed
            return true
        } catch {
            logger.error("Could not save an ordered wipe: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    @discardableResult
    private func update(_ wipe: PendingWipe) -> Bool {
        saveWipes(wipes.map { $0.account.id == wipe.account.id ? wipe : $0 })
    }

    /// Lists a message about a removal until the user dismisses it.
    @discardableResult
    func note(
        _ message: String, accountName: String, server: String, id: PreservedFiles.ID = UUID(), location: URL? = nil,
        isWipeOrder: Bool = false
    ) -> PreservedFiles.ID {
        let files = PreservedFiles(
            id: id, accountName: accountName, server: server, location: location, message: message, isWipeOrder: isWipeOrder
        )
        preservedFiles.removeAll { $0.id == files.id }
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
        // An account being wiped stays listed, so that a lost order leaves an account to ask the server about.
        let wiping = wipes.map(\.account)
        let listed = changed.filter { account in !wiping.contains { $0.id == account.id } } + wiping
        try services.store.save(listed)
        savedAccounts = listed
        accounts = changed
    }

    private func forget(_ id: Account.ID) throws {
        // Kept even if saving fails, so that the next save does not bring the account back.
        accounts?.removeAll { $0.id == id }
        if let accounts { try save(accounts) }
    }

    // MARK: - What waits

    var attention: AttentionState {
        AttentionState(accounts: sessions.map(\.attention), wipes: wipeNotices.map(\.id), isLoaded: isLoaded)
    }

    func announce(_ state: AttentionState) async {
        await announcer.announce(state)
    }

    // MARK: - New shares

    func requestNotificationPermission() async {
        await services.notifier.requestPermission()
    }

    /// "Show" on a notification, also one that started the app.
    func show(_ target: ShareTarget) async {
        await start()
        let session = sessions.first { $0.id == target.account }
        guard let path = target.path else {
            await session?.showInFinder()
            return
        }
        if await session?.showInFinder(itemAt: path) == true { return }
        await services.notifier.sayNotThereYet(
            name: String(path.split(separator: "/").last ?? ""), account: target.account,
            browser: session.flatMap { Self.address(ofFile: target.fileID, on: $0.account) }
        )
    }

    private func forgetShares(of id: Account.ID) {
        do {
            try services.seenShares.forget(id)
        } catch {
            logger.error("Could not forget the shares of an account: \(error.logCode, privacy: .public)")
        }
    }

    // MARK: - Checking

    var canCheckForChanges: Bool { !isPaused && sessions.contains(where: \.canCheckForChanges) }

    /// An account whose upload waits for room can be checked.
    var canRetryUploads: Bool {
        !isPaused && sessions.contains { $0.canCheckForChanges && $0.status.problems.contains(where: \.isQuota) }
    }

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
        for account in sessions.map(\.account) + accountsToRevoke + wipes.map(\.account) {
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
    private func revokePassword(of server: any AccountServer, isOfRemovedAccount: Bool = false) async -> Bool {
        // A task of its own, because a cancelled sign-in must still revoke its password.
        let revocation = Task { try await server.revokePassword() }
        guard case let .failure(error) = await revocation.result else { return true }
        logger.error("Could not revoke a password: \(error.logCode, privacy: .public), \(String(describing: error), privacy: .private)")
        // A cancelled sign-in has no retry which would use up the wait.
        if isOfRemovedAccount { revocationThrottle = max(revocationThrottle, (error as? ServerError)?.throttlePause ?? .zero) }
        return error as? ServerError == .unauthorized
    }

    private static let removalQuestionLimit = Duration.seconds(5)
    private static let folderLimit = Duration.seconds(60)
    private static let firstFolderPause = Duration.seconds(2)
    private static let longestFolderPause = Duration.seconds(60)
    private static let firstRevocationPause = Duration.seconds(60)
    private static let longestRevocationPause = Duration.seconds(3600)

    /// Tries again until the server no longer accepts any password of a removed account.
    private func followRevocations(startingAfter pause: Duration) {
        guard !hasReadAccountsToRevoke || !accountsToRevoke.isEmpty, revocations == nil else { return }
        revocations = Task { [weak self, sleep = services.sleep, throttle = revocationThrottle] in
            var pause = max(pause, throttle)
            while !Task.isCancelled {
                if pause > .zero { await sleep(pause) }
                guard !Task.isCancelled, let self, await !revokeWaitingPasswords() else { return }
                pause = max(min(max(pause * 2, Self.firstRevocationPause), Self.longestRevocationPause), revocationThrottle)
            }
        }
    }

    /// Returns whether nothing is left to do.
    private func revokeWaitingPasswords() async -> Bool {
        revocationThrottle = .zero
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
                guard await revokePassword(of: server, isOfRemovedAccount: true) else { return false }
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

    func engineHeld(reason: String, domain: String) {
        session(ofDomain: domain)?.engineHeld(reason: reason)
    }

    func engineExcluded(path: String, name: String, reason: String, domain: String) {
        session(ofDomain: domain)?.engineExcluded(SyncProblem(path: path, name: name, reason: reason))
    }

    func openInBrowser(fileID: String, domain: String) {
        let account = session(ofDomain: domain)?.account
        if let address = account.flatMap({ Self.address(toOpen: fileID, on: $0) }) { NSWorkspace.shared.open(address) }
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

    /// What "Open in Browser" opens. The main folder has no ID and stands for all files.
    static func address(toOpen fileID: String, on account: Account) -> URL? {
        fileID.isEmpty ? account.server.appending(path: "index.php/apps/files") : address(ofFile: fileID, on: account)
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
