// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ClientCore
import FileProvider
import NextcloudFileProviderXPC
import OSLog

protocol AccountServer: Sendable {
    func currentUser() async throws(ServerError) -> ServerUser
    func requireSupportedVersion() async throws(ServerError) -> Bool
    func termsState() async throws(ServerError) -> TermsState
    func rootFolder(userID: String) async throws(ServerError) -> RootFolder
    func revokePassword() async throws(ServerError)
    func isWipeOrdered() async throws(ServerError) -> Bool
    func avatar(userID: String) async throws(ServerError) -> Data?
    func reportWipe() async throws(ServerError)
    func pushEndpoint() async throws(ServerError) -> URL?
    func sharedWithMe(userID: String) async throws(ServerError) -> [SharedItem]
    func pendingShares() async throws(ServerError) -> Set<String>
}

extension ServerAPI: AccountServer {}

/// What accounts use outside themselves; replaced in tests.
struct AccountServices {
    let store: AccountStore
    let preservedFiles: PreservedFilesStore
    /// Removed accounts whose app password the server may still accept.
    let accountsToRevoke: AccountStore
    let passwords: any PasswordStore
    let folders: any FolderService
    let ignoredPatterns: () throws -> [String]
    let server: (_ address: URL, _ loginName: String, _ password: String) -> any AccountServer
    let engine: @MainActor (_ domain: NSFileProviderDomain, _ events: any EngineEvents) -> any EngineLink
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    var sleepBetweenServerChecks: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The patterns the person added to `ignoredPatterns`, the app's own.
    var savedAddedPatterns: () -> [String] = { [] }
    var saveAddedPatterns: ([String]) -> Void = { _ in }
    var savedDeletionWarning: () -> DeletionWarning = { .standard }
    var saveDeletionWarning: (DeletionWarning) -> Void = { _ in }
    /// Wipes the server ordered and this Mac has not finished.
    var wipes: WipeStore
    var keepsChangesOnWipe: () -> Bool = { UserDefaults.standard.bool(forKey: PendingWipe.keepsChangesKey) }
    var saveKeepsChangesOnWipe: (Bool) -> Void = { UserDefaults.standard.set($0, forKey: PendingWipe.keepsChangesKey) }
    var sleepBetweenWipeChecks: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The limit for the question a removal by hand asks first.
    var sleepBeforeGivingUpOnRemovalQuestion: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The limit after which a request about a folder counts as one macOS may never answer.
    var sleepBeforeSayingMacOSIsSlow: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    let openPushSocket: @Sendable (URL) async throws(ServerError) -> any PushSocket
    let systemSleep: @MainActor () -> AsyncStream<SystemSleep>
    var sleepForPush: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0, tolerance: $0 / 10) }
    var pushJitter: @Sendable () -> Double = { .random(in: 0.5 ... 1.5) }

    let seenShares: SeenShares
    let notifier: any ShareNotifying
    /// What notifications have said and is not over.
    var savedAttention: () -> Set<String> = { Set(UserDefaults.standard.stringArray(forKey: "toldAttention") ?? []) }
    var saveAttention: (Set<String>) -> Void = { UserDefaults.standard.set($0.sorted(), forKey: "toldAttention") }
    var sleepBetweenShareSearches: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// While macOS reads the folder of an item that is to be shown.
    var sleepBeforeLookingAgain: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Whether the user paused syncing, for all accounts.
    var savedIsPaused: () -> Bool = { false }
    var saveIsPaused: (Bool) -> Void = { _ in }
    var now: () -> Date = { .now }

    /// What the engine is told to ignore.
    func allIgnoredPatterns() throws -> [String] {
        try IgnoredPatterns(builtIn: ignoredPatterns(), added: savedAddedPatterns()).sent
    }

    // Off the main actor: the Keychain can wait for the user to unlock it.
    @concurrent static func offMainActor<Value: Sendable>(
        _ work: @Sendable () throws -> Value
    ) async throws -> Value {
        try work()
    }
}

/// One account at work: keeps the engine that serves its folder connected and signed in, follows changes on the
/// server and knows how far the folder is synced.
@MainActor @Observable final class AccountSession: Identifiable {
    nonisolated let id: Account.ID
    private(set) var account: Account
    private(set) var isFolderEnabled = false
    private(set) var isFolderMissing = false
    /// The engine confirmed that it has the account.
    private(set) var isConnected = false
    /// The server refused the password, or there is none.
    private(set) var isSignInRequired = false
    /// The account works, but the engine could not save its password and would lose it on a restart.
    private(set) var isPasswordUnsaved = false
    /// The engine holds every change back. Set only once it answered, both ways.
    private(set) var isPaused = false
    /// The connection loop sleeps for a server that asked to be left alone, and must not be woken.
    @ObservationIgnored private var isWaitingOutThrottle = false
    /// The engine has not answered to the choice as it is now, so it is sent until it does.
    @ObservationIgnored private var isPauseUnconfirmed = true
    /// The loop was woken out of such a wait, and asks the server nothing until it is over.
    @ObservationIgnored private var isThrottleWaitCutShort = false
    /// Monitoring runs without anything that asks the server.
    @ObservationIgnored private var isMonitoringHeld = false
    /// Until when the server asked to be left alone, which a pause does not end.
    @ObservationIgnored private var throttleEnd: Date?
    /// Set while the engine cannot use its database. The account does not sync until it is answered.
    private(set) var databaseProblem: DatabaseProblem?
    /// Said until macOS has read the folder.
    private(set) var hasAskedMacOS = false
    /// Why the last request did not reach macOS, for the panel.
    private(set) var askMacOSFailure: String?
    @ObservationIgnored private var formerPasswordReleases: [@MainActor () async -> Void] = []
    /// What repairs could not keep, until `dismissDatabaseLosses` says that it was shown.
    private(set) var databaseLosses: DatabaseProblem.Losses?
    /// The latest first, as the engine last told it.
    private(set) var recentTransfers: [RecentTransfer] = []
    /// The user's picture, only in memory, so that a removal or a wipe leaves none of it behind.
    private(set) var avatar: Data?
    @ObservationIgnored private var avatarAnsweredAt: Date?
    /// A failed request is not repeated before the next start of the app.
    @ObservationIgnored private var hasAvatarFailed = false
    @ObservationIgnored private var isLoadingAvatar = false
    /// As the server said it last; nil before it did.
    private(set) var storage: Storage?
    /// As the engine said it last; nil while it did not say.
    private(set) var keepsEverything: Bool?
    /// What was asked for and is not done yet.
    private(set) var requestedKeepsEverything: Bool?
    private(set) var keepEverythingFailure: String?
    @ObservationIgnored private var lastKeepRequest = 0
    /// A renewed connection would drop the answer the engine still works on.
    private(set) var isAnsweringDatabase = false
    private var endedDatabaseAnswers = 0
    /// Uploads and downloads together; nil when there are none.
    private(set) var transfers: TransferProgress?
    /// Packages and ignored files, which stay on this Mac on purpose. They do not count as problems.
    var excludedItems: [SyncProblem] { excludedByPath.values.map(\.item).sorted { $0.path < $1.path } }

    private struct ExcludedItem {
        let item: SyncProblem
        /// The value of `serverChecks` then.
        let reportedAtCheck: Int
    }

    private var excludedByPath: [String: ExcludedItem] = [:]
    private var hasReadFolder = false
    private var problems = ProblemList()
    private var engineStatus = EngineStatus()
    private var uncountedItems: Set<String> = []
    /// The items the engine was asked about and answered for.
    private var checkedItems: Set<String> = []
    private var lastItemCheck = 0
    private var serverError: ServerError?
    /// Why nothing is to be sent, as the last check that could tell said it; nil before one did.
    private var holdVerdict: String??
    /// The verdict the engine of this connection has.
    private var sentHold: String??
    /// Nil and in the past mean that it is asked with the next check.
    private var nextVersionCheck: Date?
    private var nextTermsCheck: Date?
    /// Only once it named a supported version may the engine be released.
    private var isVersionKnown = false
    private var unsupported: ServerError?
    private var unnamedSince: Date?
    private var areTermsOpen = false
    /// The server answered a check since the session started.
    private var hasServerAnswered = false
    /// macOS knows about the last change that was noticed on the server.
    private var areChangesSignalled = false
    /// Nil while macOS has not listed the waiting items.
    private var isPendingListComplete: Bool?
    private var pendingItems: PendingItems?

    private static let mostSeparateShareNotices = 3
    private static let looksForItem = 5
    private static let checkInterval = Duration.seconds(15)
    private static let versionInterval: TimeInterval = 900
    /// As long as between two checks of a server that cannot be synced with.
    private static let termsInterval: TimeInterval = 60
    private static let slowInterval = Duration.seconds(60)
    private static let failuresBeforeSlowing = 3
    private static let checksBetweenSaves = 4
    private static let firstWipeWatch = Duration.seconds(60)
    private static let wipeWatchInterval = Duration.seconds(900)
    /// A server can refuse with 403 at every check; 401 is already checked less often.
    private static let refusalsBetweenWipeChecks = 30

    /// Run with the app password for which the server has just confirmed a wipe.
    @ObservationIgnored var onWipeOrdered: (@MainActor (_ password: String) async -> Void)?
    @ObservationIgnored private var wipeCheck: Task<Void, Never>?
    @ObservationIgnored private var wipeWatch: Task<Void, Never>?
    @ObservationIgnored private var refusals = 0

    @ObservationIgnored private let services: AccountServices
    @ObservationIgnored private weak let events: (any EngineEvents)?
    @ObservationIgnored private var folder: AccountFolder?
    @ObservationIgnored private var engine: (any EngineLink)?
    @ObservationIgnored private var isInterrupted = false
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?
    // Kept until the next pause, so that a change that arrives between two pauses is not missed.
    @ObservationIgnored private var isWoken = false
    @ObservationIgnored private var monitor: ChangeMonitor?
    @ObservationIgnored private(set) var monitoring: Task<Void, Never>?
    @ObservationIgnored private var pushListener: PushListener?
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var shareWatcher: ShareWatcher?
    /// The ETag the last check read, and the one the last search for new shares followed; nil to search again.
    @ObservationIgnored private var rootETagRead: String?
    @ObservationIgnored private var rootETagSearched: String?
    /// Handed to macOS in this run, so that a second search does not hand them over while the first still does.
    @ObservationIgnored private var announcedShares: Set<String> = []
    /// The account is being removed: nothing about its shares is saved or shown from now on.
    @ObservationIgnored private var areShareNoticesEnded = false
    /// The engine reported a failure since the last scheduled check.
    @ObservationIgnored private var hasNewFailure = false
    // Changes whenever monitoring starts or stops, so that late answers are recognized.
    @ObservationIgnored private var monitoringRun = 0
    @ObservationIgnored private var pendingReads: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var retryPace = RetryPace()
    @ObservationIgnored private var mustRetryAll = false
    @ObservationIgnored private var serverChecks = 0
    @ObservationIgnored private var mustRequestExcludedItems = false
    // Asked for once and not seen since, so that an item reported at a wrong path does not cause endless requests.
    @ObservationIgnored private var missingPaths: Set<String> = []
    @ObservationIgnored private var pathsReportedDuringCheck: Set<String> = []
    @ObservationIgnored private(set) lazy var pendingActions = PendingActionsController(
        folders: services.folders, folder: { [weak self] in self?.folder }, engine: { [weak self] in self?.engine }
    )
    // The engine restores a refused password by itself, so it must hear that the password is no longer valid.
    @ObservationIgnored private var mustEngineForget = false
    @ObservationIgnored private var forgetting: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "", category: "AccountSession"
    )

    init(account: Account, services: AccountServices, events: any EngineEvents) {
        id = account.id
        self.account = account
        self.services = services
        self.events = events
    }

    var isStarted: Bool { work != nil }

    /// Whether the server says when something changes.
    var hasPush: Bool {
        get async { await pushListener?.isConnected ?? false }
    }

    var folderState: FolderState { isFolderMissing ? .missing : status.isFolderEnabled ? .on : .off }

    /// Of this account alone.
    var state: SyncState {
        .overall([status], needsAttention: isPasswordUnsaved || databaseLosses != nil)
    }

    /// Whether lists of accounts mark it.
    var needsAttention: Bool {
        StatusText.tint(SyncState.of(status)) == .yellow || isPasswordUnsaved || databaseLosses != nil
    }

    var attention: AttentionAccount {
        let report = engineStatus.report
        return AttentionAccount(
            id: id, name: account.displayName, server: account.serverLabel, status: status, questions: report?.questions ?? [],
            unlistedQuestions: report?.unlistedQuestions ?? 0,
            isComplete: isConnected && hasServerAnswered && report != nil && pendingItems != nil
        )
    }

    var status: AccountStatus {
        let problems = allProblems
        // Until the engine answered for what only macOS lists, the total can be too low.
        let isTotalUnknown = engineStatus.report.map {
            $0.isCut && ($0.isTotalUnknown || !checkedItems.isSuperset(of: $0.unsentItems(of: problems)))
        } ?? false
        // What a pause holds back beyond the cut list is no error either.
        let heldBeyondList = isPaused ? engineStatus.report?.unlistedWaitingForServer.subtracting(problems.map(\.id)) ?? [] : []
        let unlisted = engineStatus.report?.unlistedProblems(beyond: problems, uncounted: uncountedItems) ?? 0
        return AccountStatus(
            // Until macOS has said it, the folder is not known to be off.
            isFolderEnabled: isFolderEnabled || !hasReadFolder,
            needsSignIn: isSignInRequired, serverError: serverError, engine: confirmedActivity,
            problems: problems, unlistedProblems: max(0, unlisted - heldBeyondList.count),
            isTotalUnknown: isTotalUnknown,
            askedItems: Set((engineStatus.report?.questions ?? []).filter { !$0.isHeld }.map(\.id)),
            waitingUploads: engineStatus.report?.waitingUploads ?? [], onlyHere: engineStatus.report?.onlyHere.count ?? 0,
            databaseProblem: databaseProblem, isAwaitingImport: engineStatus.report?.isAwaitingImport ?? false, hasFolder: !isFolderMissing,
            kept: engineStatus.report?.kept, hasUnreadChanges: engineStatus.report?.hasReadRemoteChanges == false,
            isPaused: isPaused, pendingItems: waitingItems, heldBeyondList: heldBeyondList
        )
    }

    /// Nil while the engine did not answer: without it, the refused new files are not known.
    private var waitingItems: PendingItems? {
        guard let report = engineStatus.report, var pending = pendingItems else { return nil }
        pending.waitingFiles.subtract(report.onlyHere.map(\.id))
        return pending
    }

    var unlistedQuestions: Int { engineStatus.report?.unlistedQuestions ?? 0 }
    var unlistedWaiting: Int { engineStatus.report?.unlistedWaiting ?? 0 }

    private var allProblems: [SyncProblem] {
        problems.items(
            and: engineStatus.report?.problems ?? [], canceled: Set((engineStatus.report?.onlyHere ?? []).map(\.id))
        )
    }

    /// What the engine does, unless something it does not know of is missing.
    private var confirmedActivity: EngineActivity {
        let activity = engineStatus.activity(isPendingListComplete: isPendingListComplete)
        if activity == .failed { return .failed }
        return isConnected && hasServerAnswered && areChangesSignalled ? activity : .unknown
    }

    /// Returns without waiting for the engine, which can take minutes to answer.
    func start() async {
        stop()
        isSignInRequired = false
        work = Task { await keepConnected() }
        watchForWipes()
        await refreshFolder()
    }

    /// Also for a stopped session, whose account can still be ordered wiped while macOS holds up its folder.
    func watchForWipes() {
        wipeWatch?.cancel()
        wipeWatch = Task { [weak self, sleep = services.sleepBetweenWipeChecks] in
            var pause = Self.firstWipeWatch
            while !Task.isCancelled {
                await sleep(pause)
                pause = Self.wipeWatchInterval
                guard !Task.isCancelled else { return }
                await self?.watchForWipe()
            }
        }
    }

    func stop() {
        wipeWatch?.cancel()
        work?.cancel()
        work = nil
        connectionLost()
        stopMonitoring()
        stopForgetting()
        pendingActions.stop()
        engine?.invalidate()
    }

    /// - Parameter release: Run once the extension has the new password, as until then it sends the former one.
    func signInAgain(as account: Account, releasingFormerPassword release: (@MainActor () async -> Void)? = nil) async {
        self.account = account
        avatarAnsweredAt = nil
        if let release { formerPasswordReleases.append(release) }
        await start()
    }

    func releaseFormerPasswords() {
        let releases = formerPasswordReleases
        formerPasswordReleases = []
        for release in releases { Task { await release() } }
    }

    func refreshFolder() async {
        do {
            folder = try await services.folders.folders()[id]
        } catch {
            // Unknown is not turned off: keep the last known state.
            logger.error("Could not read the folder: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return
        }
        hasReadFolder = true
        isFolderMissing = folder == nil
        let isEnabled = folder?.isEnabled ?? false
        if isEnabled != isFolderEnabled {
            isFolderEnabled = isEnabled
            wake()
        }
        if !isEnabled {
            stopMonitoring()
            pendingActions.stop()
        } else if isStarted, monitoring == nil, let folder {
            startMonitoring(folder)
        }
    }

    /// Stops the session and makes the engine forget the account, connecting once more if necessary.
    func deletePassword() async -> Bool {
        wipeWatch?.cancel()
        work?.cancel()
        work = nil
        connectionLost()
        stopMonitoring()
        stopForgetting()
        pendingActions.stop()
        defer { engine?.invalidate() }

        if await engine?.deletePassword() == true { return true }
        guard let engine = currentEngine() else { return false }
        do {
            try await engine.connect()
        } catch {
            logger.error("No connection to delete the password: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return false
        }
        return await engine.deletePassword()
    }

    /// The URL is security-scoped.
    func location() async -> URL? {
        guard let folder else { return nil }
        return try? await services.folders.location(of: folder)
    }

    func showInFinder() async {
        if let location = await location() {
            let isAccessing = location.startAccessingSecurityScopedResource()
            defer { if isAccessing { location.stopAccessingSecurityScopedResource() } }
            if NSWorkspace.shared.open(location) { return }
        }
        // Finder is also where the user turns on a folder that has no location yet.
        guard let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else { return }
        _ = try? await NSWorkspace.shared.openApplication(at: finder, configuration: .init())
    }

    /// Only after a check has shown that the password works and the server answers.
    var canLoadAvatar: Bool { isStarted && !isPaused && !isSignInRequired && hasServerAnswered && serverError == nil }

    /// Asks once, and again only after signing in anew or a day.
    func loadAvatar() async {
        let isFresh = avatarAnsweredAt.map { services.now().timeIntervalSince($0) < 86400 } ?? false
        let isLeftAlone = throttleEnd.map { $0 > services.now() } ?? false
        guard canLoadAvatar, !mustBePaused, !isLeftAlone, !isFresh, !hasAvatarFailed, !isLoadingAvatar else { return }
        isLoadingAvatar = true
        defer { isLoadingAvatar = false }
        // A task of its own: the view that asked can go away, which must not count as a failure.
        await Task { await requestAvatar() }.value
    }

    private func requestAvatar() async {
        guard let password = try? await savedPassword(), canLoadAvatar, !mustBePaused else { return }
        do throws(ServerError) {
            let answer = try await services.server(account.server, account.loginName, password).avatar(userID: account.userID)
            avatarAnsweredAt = services.now()
            // A page in place of a picture is none.
            avatar = answer.flatMap { NSImage(data: $0) == nil ? nil : $0 }
        } catch {
            hasAvatarFailed = true
            if let pause = error.throttlePause { throttleEnd = services.now().addingTimeInterval(pause / .seconds(1)) }
        }
    }

    /// Returns false if the item is not in the folder, also after macOS was asked to look.
    func showInFinder(itemAt path: String) async -> Bool {
        guard let folder, isFolderEnabled else { return false }
        var hasAskedToLook = false
        for look in 1 ... Self.looksForItem {
            let state = (try? await services.folders.states(ofItemsAt: [path], in: folder))?[path]
            if state == .synced || state == .excluded, let root = await location() {
                services.notifier.reveal(itemAt: path, in: root)
                return true
            }
            // A share can be newer than what macOS has read. In a launch by the click the engine connects only now.
            if !hasAskedToLook, isConnected { hasAskedToLook = await engine?.signalChanges() ?? false }
            if look < Self.looksForItem { await services.sleepBeforeLookingAgain(.seconds(1)) }
        }
        return false
    }

    func openInBrowser() {
        NSWorkspace.shared.open(account.server)
    }

    // MARK: - Reports

    /// What a problem report says about the account. It starts nothing, here or in the engine.
    func reportAccount(logsDirectory: URL?) async -> ReportAccount {
        var reported = ReportAccount(account: account)
        reported.state = state
        reported.isFolderEnabled = status.isFolderEnabled
        reported.hasFolder = !isFolderMissing
        reported.isConnected = isConnected
        reported.needsSignIn = isSignInRequired
        reported.serverError = serverError
        reported.engine = confirmedActivity
        reported.isPasswordUnsaved = isPasswordUnsaved
        reported.isAwaitingImport = status.isAwaitingImport
        reported.databaseProblem = databaseProblem
        reported.databaseLosses = databaseLosses
        let isPaused = status.isPaused
        reported.problems = isPaused ? allProblems.filter { !$0.isHeldByPause } : allProblems
        reported.excluded = excludedItems
        reported.questions = engineStatus.report?.questions
        reported.onlyHere = engineStatus.report?.onlyHere
        reported.logsDirectory = logsDirectory
        // One unanswered request is enough to wait for.
        guard let engine, let facts = try? await engine.reportFacts() else { return reported }
        reported.facts = isPaused ? facts.withoutHeldFailures : facts
        reported.questions = (try? await engine.questions()) ?? reported.questions
        reported.onlyHere = (try? await engine.onlyHere()) ?? reported.onlyHere
        if let changes = try? await engine.changes() {
            reported.queue = changes + ((try? await engine.runningDownloads()) ?? [])
        }
        return reported
    }

    // MARK: - Connection

    private func keepConnected() async {
        var failures = 0
        var mustAskServer = false
        var throttlePause: Duration?
        while !Task.isCancelled {
            await refreshFolder()
            isWoken = false
            guard isFolderEnabled, let engine = currentEngine() else {
                await pause(for: Self.checkInterval)
                continue
            }
            do {
                // While paused nothing is asked; the engine confirms what is set up without the server.
                if mustAskServer, !mustBePaused {
                    if isThrottleWaitCutShort, let end = throttleEnd, end > services.now() {
                        // The link is from the last attempt.
                        try? await sendPause(to: engine)
                        throw ServerError.throttled(retryAfter: .seconds(end.timeIntervalSince(services.now())))
                    }
                    isThrottleWaitCutShort = false
                    try await askServer()
                }
                if isAnsweringDatabase {
                    await waitForDatabaseAnswer()
                    continue
                }
                try await connect(engine)
                mustAskServer = false
                failures = await staysConnected(engine) ? 0 : failures + 1
            } catch {
                if Task.isCancelled { return }
                failures += 1
                // The check for changes may not have heard it yet.
                throttlePause = (error as? ServerError)?.throttlePause
                logger.error("Not connected: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                if let error = error as? AccountSetupError {
                    // The engine can answer for the server before it gets to its database.
                    await readDatabaseProblem(engine)
                    mustAskServer = [.connection, .invalidCredentials].contains(error.code)
                    // The server itself decides whether the password is refused.
                    if error.code == .invalidCredentials {
                        do { try await askServer() } catch { throttlePause = (error as? ServerError)?.throttlePause }
                    }
                }
                // Repeating a refused password makes the server slow down every client on this network.
                if isSignInRequired { return }
            }
            if failures > 0 {
                let usual = failures < Self.failuresBeforeSlowing ? Self.checkInterval : Self.slowInterval
                let wait = max(serverError?.throttlePause ?? .zero, throttlePause ?? .zero)
                isWaitingOutThrottle = wait > .zero
                if isWaitingOutThrottle { throttleEnd = services.now().addingTimeInterval(wait / .seconds(1)) }
                await pause(for: max(usual, wait))
                isWaitingOutThrottle = false
                throttlePause = nil
            }
        }
    }

    private func currentEngine() -> (any EngineLink)? {
        if let engine { return engine }
        guard let folder, let events else { return nil }
        let created = services.engine(folder.domain, events)
        created.onInterruption = { [weak self] in
            guard let self else { return }
            isInterrupted = true
            // During setup the failure is reported there, and must not shorten the pause after it.
            if isConnected { wake() }
        }
        engine = created
        return created
    }

    private func connect(_ engine: any EngineLink) async throws {
        isInterrupted = false
        // The engine reports its activity again to every new connection.
        connectionLost()
        try await engine.connect()
        // Before the account, so that an engine which was restarted, or gets a new account, holds the same.
        do {
            try await sendPause(to: engine)
        } catch {
            // One of an earlier build does not answer it, and must get its account all the same unless it has to hold.
            if mustBePaused { throw error }
        }
        await sendHold(to: engine)
        try await sendAccount(to: engine)
        // The engine sets an account up only with its database.
        databaseProblem = nil
        isConnected = true
        // Resumed while the account was being set up, which nothing else would send before the first pause of the loop.
        if isPauseDue { try? await sendPause(to: engine) }
        // The check for changes can have answered while the account was set up.
        await sendHold(to: engine)
        await readFailures()
        await readDatabaseLosses(engine)
        try Task.checkCancellation()
        // Reports are lost while there is no connection.
        mustRequestExcludedItems = true
        pendingReads?.yield()
    }

    private func connectionLost() {
        isConnected = false
        sentHold = nil
        engineStatus.connectionLost()
        keepsEverything = nil
        // A restarted engine takes another request.
        hasAskedMacOS = false
        forgetUncountedItems()
    }

    /// Without a connection the engine gets the limit when the account is next sent to it.
    func sendDeletionWarning() {
        engine?.warnBeforeDeleting(services.savedDeletionWarning())
    }

    /// Without a connection the engine gets the list when the account is next sent to it.
    func sendIgnoredPatterns() {
        // Without the app's own list, the engine keeps the one it has.
        if let patterns = try? services.allIgnoredPatterns() { engine?.ignore(patterns) }
    }

    private func sendAccount(to engine: any EngineLink) async throws {
        // Before the account, so that the first folders carry it; also without a password.
        engine.warnBeforeDeleting(services.savedDeletionWarning())
        let password = try await savedPassword()
        try Task.checkCancellation()
        guard let password else {
            requireSignIn()
            throw ServerError.unauthorized
        }
        let credentials = EngineCredentials(
            loginName: account.loginName, userID: account.userID, password: password, server: account.server
        )
        var isSaved = true
        do {
            try await engine.configure(credentials, ignoring: services.allIgnoredPatterns())
        } catch let error as AccountSetupError where error.code == .credentialStorageUnavailable {
            isSaved = false
        }
        try Task.checkCancellation()
        isPasswordUnsaved = !isSaved
        // An unsaved one is read again by a restarted extension, which then still needs the former.
        if isSaved { releaseFormerPasswords() }
    }

    /// Returns when the connection is lost: whether it had passed a check before.
    private func staysConnected(_ engine: any EngineLink) async -> Bool {
        var checks = 0
        let earlierAnswers = endedDatabaseAnswers
        while !Task.isCancelled {
            if isAnsweringDatabase {
                await waitForDatabaseAnswer()
                continue
            }
            if isFolderEnabled, !isInterrupted { await pause(for: Self.checkInterval) }
            if isAnsweringDatabase { continue }
            guard isFolderEnabled, !isInterrupted, await engine.isAlive() else {
                // The answer can have been given while the engine was asked.
                if isAnsweringDatabase { continue }
                break
            }
            if isPauseDue {
                do {
                    try await sendPause(to: engine)
                } catch {
                    logger.error("Syncing was not paused or resumed: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                }
            }
            checks += 1
            if isPasswordUnsaved, checks.isMultiple(of: Self.checksBetweenSaves) {
                // An answer given while the save ran must not lose its connection.
                guard await savesPassword(with: engine) || isAnsweringDatabase else { break }
            }
        }
        if !Task.isCancelled {
            connectionLost()
            engine.invalidate()
        }
        // Losing a connection over an answer is no failure to pause after: what the answer lost waits to be told.
        return checks > 0 || endedDatabaseAnswers != earlierAnswers
    }

    /// Returns whether the account still works, saved or not.
    private func savesPassword(with engine: any EngineLink) async -> Bool {
        do {
            try await sendAccount(to: engine)
            return true
        } catch let error as AccountSetupError where error.code == .connection {
            // The engine keeps the account it has while the server cannot be reached.
            return true
        } catch {
            return false
        }
    }

    private func askServer() async throws {
        let password = try await savedPassword()
        do {
            guard let password else { throw ServerError.unauthorized }
            _ = try await services.server(account.server, account.loginName, password).currentUser()
        } catch {
            try Task.checkCancellation()
            if Self.isRefusal(error) { checkForWipe() }
            if error as? ServerError == .unauthorized { requireSignIn() }
            throw error
        }
    }

    private func savedPassword() async throws -> String? {
        try await AccountServices.offMainActor { [passwords = services.passwords, id] in
            try passwords.password(for: id)
        }
    }

    /// Stops sending the password. The connection stays open, because closing it could drop the last request.
    private func requireSignIn() {
        isSignInRequired = true
        if !mustBePaused { releaseWithoutConnection() }
        stopListening()
        stopSearchingShares()
        work?.cancel()
        connectionLost()
        pendingActions.stop()
        mustEngineForget = true
        makeEngineForget()
    }

    /// Connects once if necessary; the next refusal tries again.
    private func makeEngineForget() {
        guard mustEngineForget, let engine = currentEngine() else { return }
        if engine.forgetAccount() {
            mustEngineForget = false
            return
        }
        forgetting?.cancel()
        forgetting = Task {
            engineStatus.connectionLost()
            forgetUncountedItems()
            do {
                try await engine.connect()
            } catch {
                logger.error("No connection to forget the account: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                return
            }
            if !Task.isCancelled, engine.forgetAccount() { mustEngineForget = false }
        }
    }

    private func stopForgetting() {
        forgetting?.cancel()
        forgetting = nil
        mustEngineForget = false
    }

    // MARK: - Pause

    private var mustBePaused: Bool { services.savedIsPaused() }

    private var isPauseDue: Bool { isPauseUnconfirmed || !mustBePaused && isMonitoringHeld }

    /// Applies the saved choice. Asking the server stops at once, and starts again only when the engine has let go of what it held.
    func pauseChanged() {
        isPauseUnconfirmed = true
        if mustBePaused {
            restartMonitoring()
            pendingActions.stop()
        } else {
            releaseWithoutConnection()
        }
        if isWaitingOutThrottle, let engine {
            Task {
                do {
                    try await sendPause(to: engine)
                } catch {
                    // A lost link is only renewed by the loop. A resume can wait for that, a pause cannot.
                    guard mustBePaused, isWaitingOutThrottle else { return }
                    isThrottleWaitCutShort = true
                    wake()
                }
            }
        } else if mustBePaused || isConnected {
            // Without a connection, the next attempt sends a resume.
            wake()
        }
    }

    /// Nothing sends a resume where no connection is kept, and the engine holds nothing for such an account.
    private func releaseWithoutConnection() {
        guard work == nil || isSignInRequired || !isFolderEnabled else { return }
        isPaused = false
        if isMonitoringHeld { restartMonitoring() }
    }

    /// The engine keeps what it was told, so nothing is sent before the server was asked.
    private func sendHold(to engine: any EngineLink) async {
        guard let verdict = holdVerdict, sentHold != .some(verdict) else { return }
        do {
            try await engine.setServerHold(verdict)
            sentHold = .some(verdict)
        } catch {
            logger.error("Syncing was not held or released: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
    }

    private func sendPause(to engine: any EngineLink) async throws {
        let paused = mustBePaused
        try await engine.setSyncPaused(paused)
        // Changed meanwhile, so it is sent again.
        guard paused == mustBePaused, !Task.isCancelled else { return }
        isPaused = paused
        isPauseUnconfirmed = false
        if !paused, isMonitoringHeld { restartMonitoring() }
    }

    private func restartMonitoring() {
        guard monitoring != nil, let folder else { return }
        stopMonitoring()
        startMonitoring(folder)
    }

    // MARK: - Remote wipe

    private static func isRefusal(_ error: any Error) -> Bool {
        let error = error as? ServerError
        return error == .unauthorized || error == .unexpectedResponse(403)
    }

    /// A folder that is turned off or missing, or paused, is not checked for changes, so nothing else would hear of an order.
    private func watchForWipe() async {
        guard !isStarted || !isFolderEnabled || mustBePaused || isMonitoringHeld else { return }
        if !isSignInRequired {
            do {
                guard let password = try await savedPassword() else { return }
                _ = try await services.server(account.server, account.loginName, password).currentUser()
                return
            } catch {
                guard Self.isRefusal(error) else { return }
            }
        }
        checkForWipe()
    }

    /// Asks the server whether the refusal is an order to wipe. One question at a time.
    private func checkForWipe() {
        guard wipeCheck == nil else { return }
        wipeCheck = Task { [weak self] in
            let password = await self?.passwordOrderedToWipe()
            self?.wipeCheck = nil
            if let password { await self?.onWipeOrdered?(password) }
        }
    }

    private func passwordOrderedToWipe() async -> String? {
        do {
            guard let password = try await savedPassword() else { return nil }
            let server = services.server(account.server, account.loginName, password)
            return try await server.isWipeOrdered() ? password : nil
        } catch {
            logger.error("Could not ask about a wipe: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    // MARK: - Changes on the server

    /// Without this, ``checkForChanges()`` does nothing.
    var canCheckForChanges: Bool { !isPaused && !isSignInRequired && isFolderEnabled }

    /// Has macOS look for changes and try the items again that wait because of an error.
    func checkForChanges() async {
        guard let monitor else { return }
        mustRetryAll = true
        await monitor.checkNow()
    }

    private func startMonitoring(_ folder: AccountFolder) {
        monitoringRun += 1
        let run = monitoringRun
        serverError = nil
        nextVersionCheck = nil
        nextTermsCheck = nil
        unnamedSince = nil
        hasServerAnswered = false
        areChangesSignalled = false
        let (reads, pendingReads) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.pendingReads = pendingReads
        pendingReads.yield()
        let monitor = ChangeMonitor(
            fetchETag: { [weak self] () throws(ServerError) in
                guard let self else { throw .cancelled }
                return try await rootETag(in: run)
            },
            signal: { [weak self] in await self?.signalChanges(in: run) ?? false },
            report: { [weak self] in await self?.serverAnswered($0, isScheduled: $1, in: run) },
            sleep: services.sleepBetweenServerChecks,
            needsRequest: { [weak self] in await self?.needsServerRequest(in: run) ?? true }
        )
        // Without the monitor nothing asks the server: push and the share searches start from its answers.
        isMonitoringHeld = mustBePaused || isPaused
        self.monitor = isMonitoringHeld ? nil : monitor
        let isHeld = isMonitoringHeld
        let wait = throttleEnd.map { Duration.seconds($0.timeIntervalSince(services.now())) }
        let systemSleeps = services.systemSleep()
        monitoring = Task { [weak self, folders = services.folders] in
            await withDiscardingTaskGroup { group in
                if !isHeld {
                    group.addTask {
                        if let wait, wait > .zero { await monitor.serverLimits(.throttled(retryAfter: wait)) }
                        await monitor.run()
                    }
                }
                group.addTask {
                    for await change in systemSleeps { await self?.systemChanged(change, in: run) }
                }
                group.addTask {
                    for await _ in folders.pendingItemChanges() { pendingReads.yield() }
                }
                // Apart from the checks, because macOS can take long to say where the items are.
                group.addTask {
                    for await _ in reads {
                        await self?.readPendingItems(of: folder, in: run)
                        await self?.updateExcludedItems(of: folder, in: run)
                    }
                }
                group.addTask {
                    for await transfers in folders.transfers(of: folder) { await self?.follow(transfers, in: run) }
                }
            }
        }
    }

    private func stopMonitoring() {
        stopListening()
        stopSearchingShares()
        monitoringRun += 1
        monitoring?.cancel()
        monitoring = nil
        monitor = nil
        pendingReads = nil
        transfers = nil
        isPendingListComplete = nil
        pendingItems = nil
    }

    private func rootETag(in run: Int) async throws(ServerError) -> String {
        // A check can wait in line while the session stops.
        guard run == monitoringRun else { throw .cancelled }
        let password: String?
        do {
            password = try await savedPassword()
        } catch {
            logger.error("Could not read the password: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            // Not the server's answer, but without one the last answer is no longer known to hold.
            if run == monitoringRun { hasServerAnswered = false }
            throw .cancelled
        }
        guard run == monitoringRun else { throw .cancelled }
        guard let password else { throw .unauthorized }
        let server = services.server(account.server, account.loginName, password)
        try await requireSupportedVersion(of: server)
        let root: RootFolder
        do throws(ServerError) {
            root = try await server.rootFolder(userID: account.userID)
        } catch {
            if error == .unexpectedResponse(403) { try await requireSignedTerms(of: server, isRefused: true) }
            throw error
        }
        try await requireSignedTerms(of: server, isRefused: false)
        if run == monitoringRun {
            if let storage = root.storage { self.storage = storage }
            rootETagRead = root.etag
        }
        return root.etag
    }

    /// Also after the server was updated or taken back. An answer which says nothing changes nothing.
    private func requireSupportedVersion(of server: any AccountServer) async throws(ServerError) {
        if let next = nextVersionCheck, services.now() < next { return }
        let isNamed: Bool
        do throws(ServerError) {
            isNamed = try await server.requireSupportedVersion()
        } catch {
            if case .unsupportedVersion = error {
                unsupported = error
                nextVersionCheck = nil
            }
            throw error
        }
        if isNamed {
            unsupported = nil
            isVersionKnown = true
            unnamedSince = nil
        } else if let unsupported {
            throw unsupported
        } else {
            // A server which goes on naming none must not keep an engine held for good.
            let since = unnamedSince ?? services.now()
            unnamedSince = since
            if services.now().timeIntervalSince(since) >= Self.versionInterval { isVersionKnown = true }
        }
        nextVersionCheck = services.now().addingTimeInterval(isNamed ? Self.versionInterval : Self.termsInterval)
    }

    /// Asked every time while they are open.
    private func requireSignedTerms(of server: any AccountServer, isRefused: Bool) async throws(ServerError) {
        if !isRefused, !areTermsOpen, let next = nextTermsCheck, services.now() < next { return }
        switch try await server.termsState() {
            case .open: areTermsOpen = true
            case .signed: areTermsOpen = false
            case .unknown: break
        }
        nextTermsCheck = services.now().addingTimeInterval(Self.termsInterval)
        if areTermsOpen { throw .termsRequired }
    }

    /// The extension found this before a check did.
    func engineHeld(reason: String) {
        guard reason == ServerError.termsRequired.holdReason else { return }
        areTermsOpen = true
        holdVerdict = .some(reason)
        sentHold = .some(reason)
        Task { await monitor?.poke() }
    }

    private func signalChanges(in run: Int) async -> Bool {
        guard run == monitoringRun else { return false }
        let isSignalled = await currentEngine()?.signalChanges() ?? false
        if run == monitoringRun { areChangesSignalled = isSignalled }
        return isSignalled
    }

    // A check that push asked for moves no count of checks: retries keep their pace however often the server speaks.
    private func serverAnswered(_ error: ServerError?, isScheduled: Bool, in run: Int) async {
        guard run == monitoringRun else { return }
        let isBack = error == nil && serverError != nil
        serverError = error
        if let pause = error?.throttlePause {
            throttleEnd = services.now().addingTimeInterval(pause / .seconds(1))
        } else if error == nil {
            throttleEnd = nil
        }
        if isScheduled {
            serverChecks += 1
            hasNewFailure = false
        }
        if isScheduled || isBack || error != nil { pendingActions.serverAnswered(error) }
        pendingReads?.yield()
        if let pause = error?.throttlePause { await pushListener?.pause(for: pause) }
        // Any other failure says nothing new about it. Before the items are tried again below.
        if (error == nil && isVersionKnown && unsupported == nil) || error?.holdReason != nil {
            if error == .termsRequired { areTermsOpen = true }
            holdVerdict = .some(error?.holdReason)
            if isConnected, let engine { await sendHold(to: engine) }
        }
        guard run == monitoringRun else { return }
        guard error == nil else {
            if let error, Self.isRefusal(error) {
                if error == .unauthorized || refusals.isMultiple(of: Self.refusalsBetweenWipeChecks) { checkForWipe() }
                refusals += 1
            }
            if error == .unauthorized {
                if isSignInRequired { makeEngineForget() } else { requireSignIn() }
            }
            return
        }

        hasServerAnswered = true
        refusals = 0
        if isSignInRequired {
            isSignInRequired = false
            stopForgetting()
            work = Task { await keepConnected() }
        } else if isBack, !isConnected {
            wake()
        }
        // Only now, so that no password goes to push before a check has shown that it works.
        if listening == nil { startListening(in: run) }
        await pushListener?.serverAccepted()
        guard run == monitoringRun else { return }
        if shareWatcher == nil { shareWatcher = makeShareWatcher(in: run) }
        if rootETagRead != rootETagSearched {
            rootETagSearched = rootETagRead
            await shareWatcher?.changed()
        }
        if isConnected { await readFailures() }
        guard run == monitoringRun, let folder else { return }

        // The server accepted the password just now, so what it refused before can go on.
        let refused = Set(allProblems.filter(\.isRefusedLogin).map(\.id))
        let itemsWaiting = Set(allProblems.filter(\.waitsForServer).map(\.id)).union(refused)
        let hasUnreadChanges = engineStatus.report?.hasReadRemoteChanges == false || allProblems.contains(where: \.isReading)
        // No item has an empty identifier.
        let isDue = isScheduled && retryPace.isDue(for: hasUnreadChanges ? itemsWaiting.union([""]) : itemsWaiting)
        let wasAsked = isScheduled && mustRetryAll
        if wasAsked { mustRetryAll = false }
        if isBack || wasAsked {
            _ = await services.folders.retryItems(
                of: folder, waitingFor: [.serverUnreachable, .notAuthenticated, .cannotSynchronize, .insufficientQuota]
            )
        } else if isDue, !itemsWaiting.isEmpty {
            // An item can wait for this although the server never went away.
            let errors: [NSFileProviderError.Code] = refused.isEmpty ? [.serverUnreachable] : [.serverUnreachable, .notAuthenticated]
            _ = await services.folders.retryItems(of: folder, waitingFor: errors)
        }
        // "Check for Changes" has already signalled.
        if hasUnreadChanges, !wasAsked, isBack || isDue, run == monitoringRun { _ = await engine?.signalChanges() }
    }

    // MARK: - Push

    private func startListening(in run: Int) {
        guard run == monitoringRun, !isSignInRequired else { return }
        let listener = PushListener(
            endpoint: { [weak self] () throws(ServerError) in
                guard let self else { throw .cancelled }
                return try await pushEndpoint(in: run)
            },
            open: services.openPushSocket,
            credentials: { [weak self] in await self?.pushCredentials(in: run) },
            onEvent: { [weak self] in await self?.lookForPushedChanges(in: run) },
            sleep: services.sleepForPush, jitter: services.pushJitter
        )
        pushListener = listener
        listening = Task { await listener.run() }
    }

    /// Everything that ends push comes here.
    private func stopListening() {
        listening?.cancel()
        listening = nil
        pushListener = nil
    }

    /// The password, if it may be sent.
    private func passwordToSend(in run: Int) async -> String? {
        guard run == monitoringRun, !isSignInRequired else { return nil }
        let password = try? await savedPassword()
        guard run == monitoringRun, !isSignInRequired else { return nil }
        return password
    }

    private func pushEndpoint(in run: Int) async throws(ServerError) -> URL? {
        guard let password = await passwordToSend(in: run) else { throw .cancelled }
        return try await services.server(account.server, account.loginName, password).pushEndpoint()
    }

    private func pushCredentials(in run: Int) async -> (login: String, password: String)? {
        guard let password = await passwordToSend(in: run) else { return nil }
        return (account.loginName, password)
    }

    private func lookForPushedChanges(in run: Int) async {
        guard run == monitoringRun else { return }
        await monitor?.poke()
        // A share that waits to be accepted changes no folder.
        await shareWatcher?.changed()
    }

    /// Whether a scheduled check has to ask the server. Not while push is connected and nothing waits.
    private func needsServerRequest(in run: Int) async -> Bool {
        guard let pushListener, await pushListener.isConnected, run == monitoringRun else { return true }
        guard isConnected, hasServerAnswered, areChangesSignalled, serverError == nil, !hasNewFailure, !mustRetryAll,
              let report = engineStatus.report, report.hasReadRemoteChanges, !report.isCut,
              report.waitingDownloads.isEmpty, report.waitingUploads.isEmpty, report.kept != .checking
        else { return true }
        return allProblems.contains { !$0.waitsForUser || $0.isReading }
    }

    private func systemChanged(_ change: SystemSleep, in run: Int) async {
        guard run == monitoringRun else { return }
        switch change {
            case .willSleep:
                await pushListener?.suspend()
            case .didWake:
                await pushListener?.restart()
                await lookForPushedChanges(in: run)
        }
    }

    // MARK: - New shares

    private func makeShareWatcher(in run: Int) -> ShareWatcher {
        ShareWatcher(check: { [weak self] in await self?.searchShares(in: run) }, sleep: services.sleepBetweenShareSearches)
    }

    /// Everything that ends the searches comes here, as everything that ends push comes to `stopListening`.
    private func stopSearchingShares() {
        if let shareWatcher { Task { await shareWatcher.stop() } }
        shareWatcher = nil
        rootETagSearched = nil
    }

    func endShareNotices() {
        areShareNoticesEnded = true
    }

    private func maySearchShares(in run: Int) -> Bool {
        run == monitoringRun && !isSignInRequired && !areShareNoticesEnded
    }

    private func searchShares(in run: Int) async {
        guard maySearchShares(in: run) else { return }
        // Not while the server limits attempts or does not answer: the next check that it answers searches.
        guard serverError == nil else {
            rootETagSearched = nil
            return
        }
        guard let password = await passwordToSend(in: run) else { return }
        let server = services.server(account.server, account.loginName, password)
        do {
            let listed = try await server.sharedWithMe(userID: account.userID)
            // Also so that the list of a removed account is not saved again.
            guard maySearchShares(in: run) else { return }
            var news = try services.seenShares.news(of: listed, for: id).filter { !announcedShares.contains($0.id) }
            guard !news.isEmpty else { return }
            // There is nothing to show before a share is accepted; it stays unrecorded until then.
            let pending = try await server.pendingShares()
            guard maySearchShares(in: run) else { return }
            news.removeAll { pending.contains($0.id) }
            await announce(news, in: run)
        } catch let error as ServerError {
            guard run == monitoringRun else { return }
            // After another answer the next change on the server is soon enough.
            if error == .unreachable || error == .unavailable || error == .cancelled || error.throttlePause != nil {
                rootETagSearched = nil
            }
            await monitor?.serverLimits(error)
        } catch {
            logger.error("Could not keep the list of shares: \(error.logCode, privacy: .public)")
        }
    }

    private func announce(_ shares: [SharedItem], in run: Int) async {
        let notices = shares.count > Self.mostSeparateShareNotices
            ? [ShareNotice(summarizing: shares, account: id)]
            : shares.map { ShareNotice($0, account: id) }
        for notice in notices {
            // The question can stay open for long, and the account be gone by the answer: no names are shown then.
            await services.notifier.requestPermission()
            guard maySearchShares(in: run) else { return }
            announcedShares.formUnion(notice.shareIDs)
            let result = await services.notifier.announce(notice)
            guard result == .told else {
                announcedShares.subtract(notice.shareIDs)
                // An open question is not a reason to search again and again: the next change does.
                if result == .failed, run == monitoringRun { rootETagSearched = nil }
                continue
            }
            // The account can have been removed while macOS took it.
            guard !areShareNoticesEnded else {
                await services.notifier.withdraw(account: id)
                return
            }
            // Also if the session stopped meanwhile, as macOS has the notification.
            do {
                try services.seenShares.record(notice.shareIDs, for: id)
            } catch {
                logger.error("Could not keep the list of shares: \(error.logCode, privacy: .public)")
            }
        }
    }

    // MARK: - Items

    func engineReported(_ activity: EngineActivity) {
        engineStatus.reported(activity)
        if activity == .failed { engineFailuresChanged() }
        // Transfers ended since the last time, which announce nothing else.
        if activity == .idle { Task { await readRecentTransfers() } }
    }

    func engineFailuresChanged() {
        hasNewFailure = true
        if isConnected { Task { await readFailures() } }
    }

    /// "Keep everything downloaded". A later call overtakes an earlier one which is still listing.
    func setKeepsEverything(_ keeps: Bool) async {
        guard let engine else { return }
        lastKeepRequest += 1
        let request = lastKeepRequest
        requestedKeepsEverything = keeps
        keepEverythingFailure = nil
        var failure: String?
        do {
            try await engine.setKeepsEverythingDownloaded(keeps)
        } catch {
            failure = error.localizedDescription
        }
        let state = await engine.keepsEverythingDownloaded()
        guard request == lastKeepRequest else { return }
        requestedKeepsEverything = nil
        keepsEverything = state
        keepEverythingFailure = failure
    }

    /// Without an answer the former list stays.
    func readRecentTransfers() async {
        guard isConnected, let engine, let list = await engine.recentTransfers(), list != recentTransfers else { return }
        recentTransfers = list
    }

    private func readFailures() async {
        guard let engine else { return }
        let read = engineStatus.startReading()
        engineStatus.finishReading(read, await engine.openFailures())
        pendingActions.listChanged(engineStatus.report)
        if engineStatus.report?.isAwaitingImport == false { hasAskedMacOS = false }
        // Without its database the engine cannot list anything.
        if engineStatus.report == nil {
            await readDatabaseProblem(engine)
        } else if databaseProblem != nil {
            databaseProblem = nil
            await readDatabaseLosses(engine)
        }
        await checkUnsentItems()
        // Finder can have changed it, and then an earlier refusal says nothing any more.
        let keeps = await engine.keepsEverythingDownloaded()
        if keeps != keepsEverything { keepEverythingFailure = nil }
        keepsEverything = keeps
        // Last, because an engine that does not know the request does not answer it.
        await readRecentTransfers()
    }

    private func forgetUncountedItems() {
        uncountedItems = []
        checkedItems = []
        lastItemCheck += 1
    }

    /// macOS can list items which a cut report leaves out, and only the engine knows whether it has counted them.
    private func checkUnsentItems() async {
        // An engine which does not say its total does not know the question either.
        guard let engine, let report = engineStatus.report, report.isCut, !report.isTotalUnknown else { return }
        let unsent = report.unsentItems(of: allProblems)
        guard !unsent.isEmpty else { return }
        lastItemCheck += 1
        let check = lastItemCheck
        guard let counted = await engine.items(countedAmong: unsent), check == lastItemCheck else { return }
        checkedItems = Set(unsent)
        uncountedItems = checkedItems.subtracting(counted)
    }

    private func readDatabaseLosses(_ engine: any EngineLink) async {
        do {
            if let losses = try await engine.databaseLosses() { databaseLosses = losses }
        } catch {
            logger.error("Could not ask what a repair lost: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
    }

    func askMacOSAgain() async throws {
        askMacOSFailure = nil
        do {
            guard let engine else { throw EngineError.notConnected }
            try await engine.offerItemsAgain()
        } catch {
            askMacOSFailure = ActionMessage.text(for: error)
            throw error
        }
        hasAskedMacOS = true
    }

    func dismissDatabaseLosses() async {
        guard let losses = databaseLosses else { return }
        databaseLosses = nil
        do {
            // It comes back with the next connection if the engine does not hear this.
            try await engine?.acknowledgeDatabaseLosses(losses)
        } catch {
            logger.error("Could not say that the losses were shown: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
    }

    private func readDatabaseProblem(_ engine: any EngineLink) async {
        do {
            databaseProblem = try await engine.databaseProblem()
        } catch {
            // Not answered is not solved: keep what is known.
            logger.error("Could not ask about the database: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Returns what was lost, or nil if there is no such question anymore.
    @discardableResult
    func answerDatabaseProblem(with choice: DatabaseProblem.Choice) async throws -> DatabaseProblem.Losses? {
        guard let problem = databaseProblem, problem.choices.contains(choice), !isAnsweringDatabase, let engine else { return nil }
        if choice == .notNow { return DatabaseProblem.Losses() }
        isAnsweringDatabase = true
        defer {
            isAnsweringDatabase = false
            endedDatabaseAnswers += 1
            wake()
        }
        let lost: DatabaseProblem.Losses?
        do {
            lost = try await engine.answerDatabaseProblem(problem, with: choice)
        } catch {
            // The engine may have done it all the same.
            await readDatabaseLosses(engine)
            throw error
        }
        guard let lost else {
            await readDatabaseProblem(engine)
            return nil
        }
        databaseProblem = nil
        if !lost.isEmpty { databaseLosses = lost }
        await readDatabaseLosses(engine)
        return lost
    }

    private func readPendingItems(of folder: AccountFolder, in run: Int) async {
        var pending: PendingItems?
        do {
            pending = try await services.folders.pendingItems(of: folder)
        } catch {
            logger.error("Could not list the waiting items: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        guard run == monitoringRun else { return }
        isPendingListComplete = pending?.isComplete
        pendingItems = pending
        if let pending { problems.update(with: pending) }
        await checkUnsentItems()
    }

    func engineExcluded(_ item: SyncProblem) {
        excludedByPath[item.path] = ExcludedItem(item: item, reportedAtCheck: serverChecks)
        pathsReportedDuringCheck.insert(item.path)
    }

    /// Nobody tells the app that an excluded item was moved, deleted or replaced.
    private func updateExcludedItems(of folder: AccountFolder, in run: Int) async {
        await dropFormerExcludedItems(of: folder, in: run)
        // While paused the engine would refuse what macOS offers again.
        guard mustRequestExcludedItems, isConnected, run == monitoringRun, !isMonitoringHeld else { return }
        mustRequestExcludedItems = false
        if await !services.folders.retryItems(of: folder, waitingFor: [.excludedFromSync]) {
            mustRequestExcludedItems = true
        }
    }

    private func dropFormerExcludedItems(of folder: AccountFolder, in run: Int) async {
        guard !excludedByPath.isEmpty else { return }
        pathsReportedDuringCheck = []
        let states: [String: ReportedItemState]
        do {
            states = try await services.folders.states(ofItemsAt: Array(excludedByPath.keys), in: folder)
        } catch {
            logger.error("Could not look for the excluded items: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return
        }
        guard run == monitoringRun else { return }
        for (path, state) in states where !pathsReportedDuringCheck.contains(path) {
            guard let reportedAtCheck = excludedByPath[path]?.reportedAtCheck else { continue }
            switch state {
                case .excluded:
                    missingPaths.remove(path)
                case .missing:
                    excludedByPath[path] = nil
                    if missingPaths.insert(path).inserted { mustRequestExcludedItems = true }
                case .synced:
                    missingPaths.remove(path)
                    // macOS marks an item as excluded only some time after the report.
                    if serverChecks >= reportedAtCheck + 2 { excludedByPath[path] = nil }
            }
        }
    }

    private func follow(_ transfers: TransferProgress?, in run: Int) {
        if run == monitoringRun { self.transfers = transfers }
    }

    // MARK: - Pauses

    /// Suspends in every round, whatever woke the loop before: the answer needs the main actor to arrive.
    private func waitForDatabaseAnswer() async {
        while isAnsweringDatabase, !Task.isCancelled {
            isWoken = false
            await pause(for: Self.checkInterval)
        }
    }

    private func pause(for duration: Duration) async {
        guard !isWoken, !Task.isCancelled else {
            isWoken = false
            return
        }
        let sleep = services.sleep
        let current = Task { await sleep(duration) }
        pause = current
        await withTaskCancellationHandler { await current.value } onCancel: { current.cancel() }
        isWoken = false
    }

    private func wake() {
        isWoken = true
        pause?.cancel()
    }
}
