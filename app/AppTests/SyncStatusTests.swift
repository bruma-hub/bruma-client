// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers

/// The state of accounts as the user sees it.
@MainActor @Suite("Sync status", .timeLimit(.minutes(1)))
struct SyncStatusTests {
    private let world: AccountWorld
    private let model: AppModel
    private let account: Account
    private let problem = SyncProblem(path: "Docs/a.txt", name: "a.txt", reason: "x")

    private static let everyRetry: Set<NSFileProviderError.Code> = [.serverUnreachable, .notAuthenticated, .cannotSynchronize, .insufficientQuota]

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        model = AppModel(services: world.services)
    }

    private var engine: FakeEngine { get throws { try #require(world.engine(of: account.id)) } }
    private func stopAll() { model.sessions.forEach { $0.stop() } }
    private func report(_ status: String) { model.engineReported(status: status, domain: account.id.uuidString) }

    private func start() async throws -> AccountSession {
        await model.start()
        await world.clock.settle()
        await world.checkClock.settle()
        return try #require(model.sessions.first)
    }

    private func startUpToDate() async throws -> AccountSession {
        let session = try await start()
        #expect(await eventually { model.state == .upToDate && world.folders.retries == [[.excludedFromSync]] })
        world.folders.clearRetries()
        return session
    }

    @Test func whatTheUserCancelledIsSaidInPlaceOfUpToDate() async throws {
        let session = try await startUpToDate()
        defer { stopAll() }
        try engine.canceledUploads = [OnlyHere(id: "a", name: "a.txt", path: "a.txt", revision: 1, date: .now)]
        session.engineFailuresChanged()
        #expect(await eventually { model.state == .onlyOnThisMac(1) })
    }

    private func check(answering failure: ServerError?) async {
        world.servers.state.withLock { $0.checkFailure = failure }
        await world.checkClock.pass()
    }

    // MARK: - Overall state

    @Test func startsConnectingAndEndsUpToDate() async throws {
        #expect(model.state == .connecting)
        _ = try await startUpToDate()
        #expect(try engine.signals == 1)
        stopAll()
    }

    @Test func withoutAccountsThereIsNoAccount() async throws {
        try world.store.save([])
        world.folders.state.withLock { $0.enabled = [:] }
        await model.start()
        #expect(model.state == .noAccount)
    }

    @Test func anUnreadableAccountListIsNotInOrder() async throws {
        try Data("{ not json".utf8).write(to: world.fileURL)
        await model.start()
        #expect(model.state == .needsAttention)
        #expect(!model.canAddAccount)
    }

    @Test func aRequestThatDoesNotReachMacOSSaysSo() async {
        let session = AccountSession(account: account, services: world.services, events: model)

        await #expect(throws: (any Error).self) { try await session.askMacOSAgain() }

        #expect(session.askMacOSFailure != nil)
        #expect(!session.hasAskedMacOS)
    }

    @Test func aFolderIsOffOnlyWhenMacOSSaysSo() async throws {
        world.folders.set(account.id, enabled: false)
        let session = AccountSession(account: account, services: world.services, events: model)
        #expect(SyncState.of(session.status) == .connecting)
        await session.start()
        #expect(SyncState.of(session.status) == .folderOff)
        await world.clock.settle()
        #expect(world.servers.checks == 0)
        session.stop()
    }

    @Test func aFolderThatIsTurnedOffIsNoLongerChecked() async throws {
        _ = try await startUpToDate()
        world.folders.set(account.id, enabled: false)
        #expect(await eventually { model.state == .folderOff })
        #expect(await eventually { !world.checkClock.isWaitedFor })

        world.folders.set(account.id, enabled: true)
        #expect(await eventually { model.state == .upToDate })
        #expect(world.servers.checks == 2)
        stopAll()
    }

    enum Gap: CaseIterable { case serverCheck, pendingItems, signal, report, connection, list }

    @Test(arguments: Gap.allCases)
    func isNotUpToDateWhileSomethingIsUnknown(gap: Gap) async throws {
        world.prepareEngine = {
            if gap == .signal { $0.canSignal = false }
            if gap == .report { $0.activity = nil }
            if gap == .connection { $0.setup = .answer(.databaseUnavailable) }
            if gap == .list { $0.report = nil }
        }
        if gap == .serverCheck { world.servers.state.withLock { $0.checkFailure = .cancelled } }
        if gap == .pendingItems { world.folders.state.withLock { $0.refusesToListPending = true } }

        _ = try await start()
        #expect(model.state == .connecting)

        try engine.canSignal = true
        try engine.setup = .answer(nil)
        try engine.list([])
        world.folders.state.withLock { $0.refusesToListPending = false }
        await check(answering: nil)
        if gap == .report { report("SYNC_FINISHED") }
        if gap == .connection { await world.clock.pass() }
        #expect(await eventually { model.state == .upToDate })
        stopAll()
    }

    @Test func aLostConnectionIsNotUpToDate() async throws {
        let session = try await startUpToDate()
        try engine.isAnswering = false
        try engine.setup = .answer(.databaseUnavailable)
        await world.clock.pass()
        #expect(!session.isConnected)
        #expect(model.state == .connecting)
        stopAll()
    }

    @Test func followsTheEngine() async throws {
        _ = try await startUpToDate()
        report("SYNC_STARTED")
        #expect(model.state == .syncing)
        report("SOMETHING_ELSE")
        #expect(model.state == .syncing)
        report("SYNC_FINISHED")
        #expect(model.state == .upToDate)
        model.engineReported(status: "SYNC_STARTED", domain: UUID().uuidString)
        #expect(model.state == .upToDate)
        stopAll()
    }

    // MARK: - Items that stay on this Mac

    private func exclude(_ path: String, reason: String) {
        let name = String(path.split(separator: "/").last ?? "")
        model.engineExcluded(path: path, name: name, reason: reason, domain: account.id.uuidString)
    }

    @Test func excludedItemsAreListedOnceAndAreNoProblems() async throws {
        let session = try await startUpToDate()
        exclude("/Docs/.DS_Store", reason: "ignored")
        exclude("/Notes.rtfd", reason: "package")
        exclude("/Docs/.DS_Store", reason: "ignored")

        #expect(session.excludedItems == [
            SyncProblem(path: "Docs/.DS_Store", name: ".DS_Store", reason: "ignored"),
            SyncProblem(path: "Notes.rtfd", name: "Notes.rtfd", reason: "package"),
        ])
        #expect(model.excludedItems == session.excludedItems)
        #expect(model.problems.isEmpty)
        #expect(model.state == .upToDate)
        stopAll()
    }

    @Test func aLaterReasonReplacesTheEarlierOne() async throws {
        let session = try await startUpToDate()
        exclude("/Notes.rtfd", reason: "ignored")
        exclude("/Notes.rtfd", reason: "package")
        #expect(session.excludedItems.map(\.reason) == ["package"])
        stopAll()
    }

    private func set(_ states: [String: ReportedItemState]) {
        world.folders.state.withLock { $0.reportedItems = states }
        world.folders.announcePendingItems()
    }

    private static let request: Set<NSFileProviderError.Code> = [.excludedFromSync]

    /// Also when the folder above it was renamed or moved to the Trash. macOS says nothing about the item then.
    @Test func aMissingItemIsDroppedAndMacOSIsAskedOnceWhereItIs() async throws {
        let session = try await startUpToDate()
        exclude("/Projects/Doc.rtfd", reason: "package")
        exclude("/a.part", reason: "ignored")

        world.folders.state.withLock { $0.refusesToFindItems = true }
        await check(answering: nil)
        #expect(session.excludedItems.map(\.path) == ["Projects/Doc.rtfd", "a.part"])
        #expect(world.folders.retries.isEmpty)

        world.folders.state.withLock { $0.refusesToFindItems = false }
        set(["Projects/Doc.rtfd": .missing])
        #expect(await eventually { session.excludedItems.map(\.path) == ["a.part"] && world.folders.retries == [Self.request] })
        exclude("/Work/Doc.rtfd", reason: "package")
        for _ in 0 ..< 3 { await check(answering: nil) }
        #expect(session.excludedItems.map(\.path) == ["Work/Doc.rtfd", "a.part"])
        #expect(world.folders.retries == [Self.request])
        stopAll()
    }

    /// Asking again each time would never end.
    @Test func anItemReportedWhereItIsMissingIsAskedForOnlyOnce() async throws {
        let session = try await startUpToDate()
        set(["a.part": .missing])
        for _ in 0 ..< 3 {
            exclude("/a.part", reason: "ignored")
            await check(answering: nil)
            #expect(await eventually { session.excludedItems.isEmpty })
        }
        #expect(world.folders.retries == [Self.request])
        stopAll()
    }

    @Test func anItemReportedDuringTheCheckIsKept() async throws {
        let session = try await startUpToDate()
        exclude("/a.part", reason: "ignored")
        let gate = StepGate()
        world.folders.state.withLock { $0.whileFindingItems = { await gate.wait() } }
        set(["a.part": .missing])
        #expect(await eventually { gate.isReached })
        exclude("/a.part", reason: "again")
        let reads = world.folders.pendingReads
        world.folders.state.withLock {
            $0.reportedItems = [:]
            $0.whileFindingItems = nil
        }
        world.folders.announcePendingItems()
        gate.open()
        #expect(await eventually { world.folders.pendingReads > reads })
        #expect(session.excludedItems.map(\.reason) == ["again"])
        stopAll()
    }

    /// For example a package that was replaced by a file. macOS marks an item as excluded only after it was reported.
    @Test func anItemThatIsSyncedMeanwhileIsDropped() async throws {
        let session = try await startUpToDate()
        set(["Report.pages": .synced])
        exclude("/Report.pages", reason: "package")
        await check(answering: nil)
        #expect(session.excludedItems.count == 1)

        await check(answering: nil)
        #expect(await eventually { session.excludedItems.isEmpty })
        #expect(world.folders.retries.isEmpty)
        stopAll()
    }

    /// Reports are lost while the app is closed or not connected, and the list is not saved.
    @Test func everyConnectionAsksForTheExcludedItems() async throws {
        _ = try await startUpToDate()
        try engine.isAnswering = false
        await world.clock.pass()
        try engine.isAnswering = true
        await world.clock.pass()
        #expect(await eventually { world.folders.retries == [Self.request] })
        stopAll()
    }

    @Test func aRefusedRequestForTheExcludedItemsIsRepeated() async throws {
        world.folders.state.withLock { $0.refusesToRetry = true }
        _ = try await start()
        #expect(await eventually { !world.folders.retries.isEmpty })
        world.folders.state.withLock { $0.refusesToRetry = false }
        world.folders.clearRetries()

        for _ in 0 ..< 2 { await check(answering: nil) }
        #expect(world.folders.retries == [Self.request])
        stopAll()
    }

    /// Without the mark of macOS, which only a File Provider folder has.
    @Test func whatIsNotThereIsMissing() throws {
        let folder = world.directory.appending(path: "folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "file"))
        #expect(DomainService.state(ofItemAt: folder.appending(path: "none")) == .missing)
        #expect(DomainService.state(ofItemAt: folder.appending(path: "none/Doc.rtfd")) == .missing)
        #expect(DomainService.state(ofItemAt: folder.appending(path: "file/Doc.rtfd")) == .missing)
        #expect(DomainService.state(ofItemAt: folder.appending(path: "file")) == nil)
    }

    // MARK: - Server

    @Test(arguments: [(ServerError.unreachable, SyncState.offline), (.unavailable, .serverUnavailable)])
    func followsTheServer(error: ServerError, state: SyncState) async throws {
        _ = try await startUpToDate()
        await check(answering: error)
        #expect(model.state == state)
        #expect(world.folders.retries.isEmpty)

        await check(answering: .cancelled)
        #expect(model.state == state)

        await check(answering: nil)
        #expect(model.state == .upToDate)
        #expect(world.folders.retries == [Self.everyRetry])

        await check(answering: nil)
        #expect(world.folders.retries.count == 1)
        stopAll()
    }

    @Test func aCancelledCheckChangesNothing() async throws {
        _ = try await startUpToDate()
        await check(answering: .cancelled)
        #expect(model.state == .upToDate)
        stopAll()
    }

    @Test func aPasswordThatCannotBeReadLeavesTheServerUnchecked() async throws {
        let session = try await startUpToDate()
        world.passwords.state.withLock { $0.refusesToRead = true }
        await check(answering: nil)
        #expect(model.state == .connecting)
        #expect(!session.isSignInRequired)

        world.passwords.state.withLock { $0.refusesToRead = false }
        await check(answering: nil)
        #expect(model.state == .upToDate)
        stopAll()
    }

    @Test func aServerThatIsBackEndsThePauseBeforeConnecting() async throws {
        world.prepareEngine = { $0.isReachable = false }
        world.servers.state.withLock { $0.checkFailure = .unreachable }
        let session = try await start()
        #expect(model.state == .offline)

        try engine.isReachable = true
        await check(answering: nil)

        #expect(await eventually { session.isConnected })
        stopAll()
    }

    @Test func aChangedETagIsSignalledAndAFailedSignalIsRepeated() async throws {
        _ = try await startUpToDate()
        await check(answering: nil)
        #expect(try engine.signals == 1)

        world.servers.state.withLock { $0.etag = "b" }
        try engine.canSignal = false
        await check(answering: nil)
        #expect(try engine.signals == 2)
        #expect(model.state == .connecting)

        try engine.canSignal = true
        await check(answering: nil)
        #expect(try engine.signals == 3)
        #expect(model.state == .upToDate)
        stopAll()
    }

    @Test func aRefusedPasswordRequiresSigningInUntilACheckSucceeds() async throws {
        let session = try await startUpToDate()
        await check(answering: .unauthorized)
        #expect(session.isSignInRequired)
        #expect(!session.isConnected)
        #expect(model.state == .signInRequired)
        #expect(try engine.forgets == 1)
        #expect(world.checkClock.pauses.last == .seconds(900))

        await check(answering: .unauthorized)
        #expect(try engine.forgets == 1)
        await check(answering: .unreachable)
        #expect(model.state == .signInRequired)

        await check(answering: nil)
        #expect(await eventually { model.state == .upToDate })
        #expect(try engine.configured.count == 2)
        #expect(!session.isSignInRequired)
        stopAll()
    }

    @Test func aPasswordRefusedDuringSetupMakesTheEngineForgetIt() async throws {
        world.prepareEngine = { $0.setup = .answer(.invalidCredentials) }
        world.servers.state.withLock { $0.failure = .unauthorized }
        await model.start()
        #expect(await eventually { model.state == .signInRequired })
        #expect(await eventually { (try? engine.forgets) == 1 })
        stopAll()
    }

    @Test(arguments: [false, true])
    func anEngineThatWasNotConnectedStillForgetsARefusedPassword(isReachable: Bool) async throws {
        world.prepareEngine = { $0.isReachable = false }
        world.servers.state.withLock { $0.checkFailure = .unauthorized }
        world.passwords.state.withLock { $0.refusesToRead = true }
        _ = try await start()
        #expect(try engine.connects == 1)
        world.passwords.state.withLock { $0.refusesToRead = false }
        try engine.isReachable = isReachable
        await world.checkClock.pass()
        #expect(model.state == .signInRequired)
        #expect(await eventually { (try? engine.connects) == 2 })
        #expect(await eventually { (try? engine.forgets) == (isReachable ? 1 : 0) })

        // Repeated at the next refusal only if it was not delivered.
        try engine.isReachable = true
        await world.checkClock.pass()
        #expect(await eventually { (try? engine.forgets) == 1 })
        #expect(try engine.connects == (isReachable ? 2 : 3))
        #expect(try engine.configured.isEmpty)
        stopAll()
    }

    @Test func aQueuedCheckDoesNotRunAfterTheSessionStopped() async throws {
        let session = try await startUpToDate()
        let gate = StepGate()
        world.servers.state.withLock { $0.whileChecking = { await gate.wait() } }
        let checks = world.servers.checks, signals = try engine.signals
        let first = Task { await session.checkForChanges() }
        #expect(await eventually { gate.isReached })
        let second = Task { await session.checkForChanges() }
        // The main actor runs the second one up to its place in the queue before this goes on.
        await Task.yield()
        session.stop()
        gate.open()
        await first.value
        await second.value
        #expect(world.servers.checks == checks + 1)
        #expect(try engine.signals == signals)
    }

    @Test func whatWasKnownBeforeTheFolderWasOffIsForgotten() async throws {
        let session = try await startUpToDate()
        await check(answering: .unreachable)
        world.folders.set(account.id, enabled: false)
        #expect(await eventually { model.state == .folderOff })
        let gate = StepGate()
        world.servers.state.withLock { $0.whileChecking = { await gate.wait() } }
        world.folders.set(account.id, enabled: true)
        #expect(await eventually { gate.isReached })
        #expect(SyncState.of(session.status) == .connecting)
        session.stop()
        gate.open()
    }

    @Test func aStoppedSessionIgnoresLateAnswers() async throws {
        let session = try await startUpToDate()
        let monitoring = session.monitoring
        let gate = StepGate()
        world.folders.state.withLock {
            $0.pending = PendingItems(problems: [problem], isComplete: true)
            $0.whileListingPending = { await gate.wait() }
        }
        world.folders.announcePendingItems()
        #expect(await eventually { gate.isReached })
        session.stop()
        gate.open()
        await monitoring?.value
        #expect(session.status.problems.isEmpty)
        #expect(!session.isStarted)
    }

    // MARK: - Problems

    @Test func waitingItemsWithAnErrorAreProblemsUntilMacOSDropsThem() async throws {
        _ = try await startUpToDate()
        world.folders.setPending([problem])
        #expect(await eventually { model.state == .notSynced(1) })
        #expect(model.problems == [problem])

        report("SYNC_STARTED")
        report("SYNC_FINISHED")
        #expect(model.state == .notSynced(1))

        world.folders.setPending([])
        #expect(await eventually { model.state == .upToDate })
        stopAll()
    }

    /// Lets macOS list the waiting items and waits until the app has taken over the list.
    private func list(_ problems: [SyncProblem] = [], isComplete: Bool = true) async {
        let marker = SyncProblem(path: "marker", name: "marker", reason: "")
        world.folders.setPending([marker])
        #expect(await eventually { model.problems.contains(marker) })
        world.folders.setPending(problems, isComplete: isComplete)
        if isComplete { #expect(await eventually { !model.problems.contains(marker) }) }
    }

    private static let unread = SyncProblem(path: "", name: "", failure: .temporary, isReading: true)

    /// The engine's list changes, and the engine says so.
    private func change(_ problems: [SyncProblem]) throws {
        try engine.list(problems)
        model.engineFailuresChanged(domain: account.id.uuidString)
    }

    // macOS does not list the first upload of a new file.
    @Test func theEnginesListDecidesWithoutMacOS() async throws {
        world.prepareEngine = { [problem] in $0.list([problem]) }
        _ = try await start()
        #expect(await eventually { model.state == .notSynced(1) })
        #expect(model.problems == [problem])
        await list()
        for status in ["SYNC_STARTED", "SYNC_FINISHED"] { report(status) }
        #expect(model.state == .notSynced(1), "Another item's success proves nothing.")

        try change([])
        #expect(await eventually { model.state == .upToDate })
        stopAll()
    }

    /// Nothing is left of the first run but what the engine and macOS say.
    @Test func aFailureIsKnownAfterBothProcessesRestart() async throws {
        world.prepareEngine = { [problem] in $0.list([problem]) }
        _ = try await start()
        #expect(await eventually { model.state == .notSynced(1) })
        stopAll()

        let restarted = AppModel(services: world.services)
        #expect(restarted.state == .connecting)
        await restarted.start()
        #expect(await eventually { restarted.state == .notSynced(1) })
        restarted.sessions.forEach { $0.stop() }
    }

    @Test func aFullServerIsKnownFromTheEnginesList() async throws {
        _ = try await startUpToDate()
        try change([SyncProblem(path: "b.mov", name: "b.mov", failure: .storageFull)])
        #expect(await eventually { model.state == .storageFull })
        try change([])
        #expect(await eventually { model.state == .upToDate })
        stopAll()
    }

    /// Between the engine's report and its list nothing says which item failed.
    @Test func aReportedFailureIsShownUntilTheListArrives() async throws {
        _ = try await startUpToDate()
        let gate = StepGate()
        try engine.whileListing = { await gate.wait() }
        report("SYNC_FAILED")
        report("SYNC_STARTED")
        report("SYNC_FINISHED")
        #expect(model.state == .notSynced(nil))
        #expect(await eventually { gate.isReached })
        #expect(model.state == .notSynced(nil))
        gate.open()
        #expect(await eventually { model.state == .upToDate })
        stopAll()
    }

    @Test func anItemTheEngineDoesNotCountIsAddedToItsTotal() async throws {
        let sent = (0 ..< 500).map { SyncProblem(path: "\($0)", name: "\($0)", reason: "x", itemIdentifier: "\($0)") }
        world.prepareEngine = { $0.report = EngineReport(problems: sent, total: 501, hasReadRemoteChanges: true) }
        _ = try await start()
        #expect(await eventually { model.state == .notSynced(501) })

        world.folders.setPending([SyncProblem(path: "other", name: "other", reason: "x", itemIdentifier: "other")])
        world.folders.announcePendingItems()

        #expect(await eventually { model.state == .notSynced(502) })
        stopAll()
    }

    @Test func anOlderCountOfTheEngineDoesNotReplaceANewerOne() async throws {
        let sent = (0 ..< 500).map { SyncProblem(path: "\($0)", name: "\($0)", reason: "x", itemIdentifier: "\($0)") }
        let other = SyncProblem(path: "other", name: "other", reason: "x", itemIdentifier: "other")
        world.prepareEngine = { $0.report = EngineReport(problems: sent, total: 501, hasReadRemoteChanges: true) }
        _ = try await start()
        #expect(await eventually { model.state == .notSynced(501) })

        let gate = StepGate()
        try engine.whileCounting = { await gate.wait() }
        world.folders.setPending([other])
        world.folders.announcePendingItems()
        #expect(await eventually { gate.isReached })
        #expect(model.state == .notSynced(nil), "Not answered, so no number.")
        // The engine counts the item by now, and says so to a later question, while the first answer is still on its way.
        try engine.whileCounting = nil
        try engine.countedItems = ["other"]
        let asked = try engine.countings
        model.engineFailuresChanged(domain: account.id.uuidString)
        #expect(await eventually { (try? engine.countings) == asked + 1 })
        await world.clock.settle()
        gate.open()
        await world.clock.settle()

        #expect(model.state == .notSynced(501))
        stopAll()
    }

    @Test func aListThatCannotBeReadIsNotUpToDate() async throws {
        _ = try await startUpToDate()
        try engine.report = nil
        await check(answering: nil)
        #expect(model.state == .connecting)
        try engine.list([])
        await check(answering: nil)
        #expect(model.state == .upToDate)
        stopAll()
    }

    @Test func aStartIsUpToDateOnlyWhenTheListWasRead() async throws {
        let gate = StepGate()
        world.prepareEngine = { $0.whileListing = { await gate.wait() } }
        await model.start()
        #expect(await eventually { gate.isReached })
        await world.checkClock.settle()
        #expect(model.state == .connecting)
        gate.open()
        #expect(await eventually { model.state == .upToDate })
        #expect(world.folders.retries.allSatisfy { $0 == [.excludedFromSync] })
        stopAll()
    }

    @Test func anEngineThatStartsAgainIsAskedAgain() async throws {
        _ = try await startUpToDate()
        await world.clock.pass()
        let gate = StepGate()
        try engine.whileListing = { await gate.wait() }
        try engine.interrupt()
        #expect(await eventually { gate.isReached })
        #expect(model.state == .connecting)
        gate.open()
        #expect(await eventually { model.state == .upToDate })
        stopAll()
    }

    /// Turning the folder off and on quickly must not leave the state at "Connecting".
    @Test func aFolderThatWasOffForAMomentIsUpToDateAgain() async throws {
        let session = try await startUpToDate()
        world.folders.set(account.id, enabled: false)
        #expect(await eventually { !session.isFolderEnabled })
        world.folders.set(account.id, enabled: true)
        #expect(await eventually { model.state == .upToDate })
        stopAll()
    }

    // MARK: - Changes that could not be read

    @Test func aNewDatabaseIsSyncingUntilTheServerWasReadOnce() async throws {
        world.prepareEngine = { $0.list([], hasReadRemoteChanges: false) }
        _ = try await start()
        #expect(await eventually { model.state == .syncing })
        try change([])
        #expect(await eventually { model.state == .upToDate })
        stopAll()
    }

    @Test(arguments: [true, false])
    func changesThatWereNotReadAreSignalledAgainLessAndLess(isFailure: Bool) async throws {
        _ = try await startUpToDate()
        try engine.list(isFailure ? [Self.unread] : [], hasReadRemoteChanges: false)
        model.engineFailuresChanged(domain: account.id.uuidString)
        #expect(await eventually { model.state == (isFailure ? .notSynced(nil) : .syncing) })
        let signals = try engine.signals
        for _ in 0 ..< 8 { await check(answering: nil) }
        #expect(try engine.signals == signals + 4)
        #expect(world.folders.retries.isEmpty)

        try change([])
        for _ in 0 ..< 3 { await check(answering: nil) }
        #expect(try engine.signals == signals + 4)
        #expect(model.state == .upToDate)
        stopAll()
    }

    @Test func changesMissedDuringAnOutageAreSignalledWhenItEnds() async throws {
        _ = try await startUpToDate()
        try change([Self.unread])
        await check(answering: .unreachable)
        #expect(model.state == .offline)
        let signals = try engine.signals
        await check(answering: nil)
        #expect(try engine.signals == signals + 1)
        stopAll()
    }

    @Test func moreItemsThanMacOSListsAreStillSyncing() async throws {
        _ = try await startUpToDate()
        world.folders.setPending([], isComplete: false)
        #expect(await eventually { model.state == .syncing })
        stopAll()
    }

    @Test func itemsThatWaitForTheServerAreRetriedLessAndLess() async throws {
        _ = try await startUpToDate()
        await check(answering: nil)
        #expect(world.folders.retries.isEmpty)

        await list([SyncProblem(path: "a", name: "a", reason: "", waitsForServer: true)])
        for _ in 0 ..< 8 { await check(answering: nil) }
        #expect(world.folders.retries == Array(repeating: [.serverUnreachable], count: 4))

        await model.checkForChanges()
        #expect(world.folders.retries.last == Self.everyRetry)
        stopAll()
    }

    @Test func otherItemsAreNotRetriedByThemselves() async throws {
        _ = try await startUpToDate()
        await list([problem])
        for _ in 0 ..< 3 { await check(answering: nil) }
        #expect(world.folders.retries.isEmpty)
        stopAll()
    }

    @Test func newFilesThatWaitForTheServerAreRetriedToo() async throws {
        _ = try await startUpToDate()
        try change([SyncProblem(path: "new", name: "new", failure: .serverUnreachable)])
        #expect(await eventually { model.state == .notSynced(1) })
        for _ in 0 ..< 3 { await check(answering: nil) }
        #expect(world.folders.retries == Array(repeating: [.serverUnreachable], count: 2))
        stopAll()
    }

    @Test func whatOnlyTheEngineSawRefusedGoesOnOnceTheServerAcceptsThePassword() async throws {
        let session = try await startUpToDate()
        try change([SyncProblem(path: "a", name: "a", failure: .signInRequired)])
        #expect(await eventually { model.state == .notSynced(1) })
        await check(answering: nil)
        #expect(world.folders.retries == [[.serverUnreachable, .notAuthenticated]])
        #expect(!session.isSignInRequired)
        stopAll()
    }

    // MARK: - Check for Changes

    @Test func checkForChangesSignalsAndRetriesEverything() async throws {
        _ = try await startUpToDate()
        world.folders.setPending([problem], announcing: false)
        await model.checkForChanges()
        #expect(try engine.signals == 2)
        #expect(world.folders.retries == [Self.everyRetry])
        #expect(await eventually { model.state == .notSynced(1) })
        stopAll()
    }

    @Test func checkForChangesDuringAnOutageRetriesOnceTheServerAnswers() async throws {
        _ = try await startUpToDate()
        world.servers.state.withLock { $0.checkFailure = .unreachable }
        await model.checkForChanges()
        #expect(world.folders.retries.isEmpty)
        await check(answering: nil)
        #expect(world.folders.retries == [Self.everyRetry])
        stopAll()
    }

    // MARK: - Transfers

    @Test func followsTheTransfers() async throws {
        let session = try await startUpToDate()
        let progress = TransferProgress(completedBytes: 1, totalBytes: 5, fileCount: 2)
        world.folders.setTransfers(progress)
        #expect(await eventually { model.transfers == progress })
        world.folders.setTransfers(nil)
        #expect(await eventually { session.transfers == nil })
        world.folders.setTransfers(progress)
        #expect(await eventually { session.transfers == progress })
        session.stop()
        #expect(model.transfers == nil)
    }
}

struct FailedItemTests {
    private final class Item: NSObject, NSFileProviderItem {
        let itemIdentifier: NSFileProviderItemIdentifier
        let parentItemIdentifier = NSFileProviderItemIdentifier.rootContainer
        let filename: String
        let uploadingError, downloadingError: (any Error)?
        var contentType = UTType.data

        init(_ name: String, uploading: (any Error)? = nil, downloading: (any Error)? = nil) {
            itemIdentifier = .init(name)
            filename = name
            uploadingError = uploading
            downloadingError = downloading
        }
    }

    private final class Pages: NSObject, NSFileProviderEnumerator {
        let pages: [[Item]]
        let failure: (any Error)?
        init(_ pages: [[Item]], failure: (any Error)? = nil) {
            self.pages = pages
            self.failure = failure
        }

        func invalidate() {}
        func enumerateItems(for observer: any NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
            let index = Int(page.rawValue.first ?? 0)
            observer.didEnumerate(pages[index])
            if index + 1 < pages.count {
                observer.finishEnumerating(upTo: NSFileProviderPage(Data([UInt8(index + 1)])))
            } else if let failure {
                observer.finishEnumeratingWithError(failure)
            } else {
                observer.finishEnumerating(upTo: nil)
            }
        }
    }

    @Test func readsTheItemsWithAnErrorFromEveryPage() async throws {
        let pages = Pages([
            [Item("waiting"), Item("up", uploading: NSFileProviderError(.insufficientQuota))],
            [Item("down", downloading: NSFileProviderError(.serverUnreachable))],
        ])
        let failed = try await DomainService.failedItems(from: pages)
        #expect(failed.map(\.name) == ["up", "down"])
        #expect(failed.map(\.error.code) == [-1003, -1004])
    }

    @Test func allThatWaitsIsNamedAndFoldersAreToldApart() async throws {
        let folder = Item("folder")
        folder.contentType = .folder
        let pages = Pages([
            [folder, Item("file")],
            [Item("failed", uploading: NSFileProviderError(.serverUnreachable)), Item("kept", uploading: NSFileProviderError(.excludedFromSync))],
        ])
        let list = try await DomainService.pendingList(from: pages)
        #expect(list.waiting == ["folder", "file", "failed"])
        #expect(list.folders == ["folder"])
    }

    @Test func pathsAreBelowTheFolderAndAMissingAnswerIsNotWaitedForTwice() async {
        let items = ["a", "b", "c", "d"].map { FailedItem(identifier: .init($0), name: $0, error: Refused() as NSError) }
        var asked: [String] = []
        let paths = await DomainService.paths(of: items) { identifier in
            asked.append(identifier.rawValue)
            switch identifier.rawValue {
                case "a": return URL(filePath: "/root/Docs/a")
                case "b": throw Refused()
                case "c": throw EngineError.timedOut
                default: return URL(filePath: "/root")
            }
        }
        #expect(paths == ["Docs/a", "b", "c", "d"])
        #expect(asked.count == 4)
    }

    @Test func macOSIsAskedOnceWhereAWaitingItemIs() async {
        func item(_ name: String, in parent: String) -> FailedItem {
            FailedItem(identifier: .init(name), name: name, error: Refused() as NSError, parent: .init(parent))
        }
        let known = ItemPaths()
        var asked: [String] = []
        func paths(_ items: [FailedItem]) async -> [String] {
            await DomainService.paths(of: items, known: known) { identifier in
                asked.append(identifier.rawValue)
                return URL(filePath: identifier == .rootContainer ? "/root" : "/root/Docs/" + identifier.rawValue)
            }
        }
        #expect(await paths([item("a", in: "docs"), item("b", in: "docs")]) == ["Docs/a", "Docs/b"])
        #expect(asked.count == 3)
        #expect(await paths([item("a", in: "docs"), item("b", in: "docs")]) == ["Docs/a", "Docs/b"])
        #expect(asked.count == 3)
        // Moved, so asked about again.
        _ = await paths([item("a", in: "other"), item("b", in: "docs")])
        #expect(asked.count == 5)
    }

    /// A rename of a folder above an item changes nothing macOS says about the item itself.
    @Test func whereAnItemIsIsAskedAgainAfterSomeMinutes() async {
        let items = [FailedItem(identifier: .init("a"), name: "a", error: Refused() as NSError, parent: .init("sub"))]
        let known = ItemPaths()
        var folder = "A"
        var asked = 0
        let start = Date()
        func paths(after seconds: TimeInterval) async -> [String] {
            await DomainService.paths(of: items, known: known, now: start + seconds) { identifier in
                asked += 1
                return URL(filePath: identifier == .rootContainer ? "/root" : "/root/\(folder)/sub/a")
            }
        }
        #expect(await paths(after: 0) == ["A/sub/a"])
        folder = "B"
        #expect(await paths(after: ItemPaths.Answer.lifetime - 1) == ["A/sub/a"])
        #expect(asked == 2)
        #expect(await paths(after: ItemPaths.Answer.lifetime) == ["B/sub/a"])
        #expect(asked == 4)
    }

    @Test func aListThatFailsIsNoList() async {
        await #expect(throws: Refused.self) {
            try await DomainService.failedItems(from: Pages([[], []], failure: Refused()))
        }
    }
}
