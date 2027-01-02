// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import Foundation
import NextcloudFileProviderXPC
import Testing

@MainActor @Suite("Account session", .timeLimit(.minutes(1)))
struct AccountSessionTests {
    private let world: AccountWorld
    private let account: Account
    private let events = IgnoredEvents()
    private let session: AccountSession

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        session = AccountSession(account: account, services: world.services, events: events)
    }

    private var engine: FakeEngine { get throws { try #require(world.engine(of: account.id)) } }

    private func startAndSettle() async {
        await session.start()
        await world.clock.settle()
    }

    @Test func aDatabaseProblemIsKeptUntilItIsAnswered() async throws {
        let problem = DatabaseProblem(kind: .missing)
        world.prepareEngine = { ($0.setup, $0.fault) = (.answer(.databaseUnavailable), problem) }
        await startAndSettle()

        #expect(session.databaseProblem == problem)
        #expect(SyncState.of(session.status) == .databaseProblem)
        #expect(try await session.answerDatabaseProblem(with: .notNow) != nil)
        #expect(try await session.answerDatabaseProblem(with: .repair) == nil)
        await world.clock.pass()
        #expect(session.databaseProblem == problem)
        #expect(try engine.databaseAnswers.isEmpty)

        #expect(try await session.answerDatabaseProblem(with: .rebuild) != nil)

        #expect(try engine.databaseAnswers == [.rebuild])
        // Without time passing: the answer itself ends the pause.
        #expect(await eventually { session.isConnected && session.databaseProblem == nil })
        session.stop()
    }

    private func startWithDamage() async -> DatabaseProblem.Losses {
        let losses = DatabaseProblem.Losses(items: 2)
        world.prepareEngine = {
            ($0.setup, $0.fault, $0.faultLosses) = (.answer(.databaseUnavailable), DatabaseProblem(kind: .damaged(losses)), losses)
        }
        await startAndSettle()
        return losses
    }

    @Test func aLongAnswerIsNotCutOffByANewConnection() async throws {
        let losses = await startWithDamage()
        let (release, continuation) = AsyncStream<Void>.makeStream()
        try engine.whileAnswering = { for await _ in release { break } }
        let answer = Task { try await session.answerDatabaseProblem(with: .repair) }
        #expect(await eventually { (try? engine.databaseAnswers) == [.repair] })
        let connections = try engine.connects
        await world.clock.pass()

        #expect(try engine.connects == connections)
        continuation.yield()
        #expect(try await answer.value == losses)
        #expect(session.databaseLosses == losses)
        session.stop()
    }

    @Test func anAnswerGivenWhileThePasswordIsSavedIsNotCutOff() async throws {
        let losses = DatabaseProblem.Losses(items: 2)
        world.prepareEngine = {
            ($0.setup, $0.report) = (.answer(.credentialStorageUnavailable), nil)
            ($0.fault, $0.faultLosses) = (DatabaseProblem(kind: .damaged(losses)), losses)
        }
        await startAndSettle()
        let (saved, finishSaving) = AsyncStream<Void>.makeStream()
        let (answered, finishAnswering) = AsyncStream<Void>.makeStream()
        try engine.whileConfiguring = { for await _ in saved { break } }
        try engine.whileAnswering = { for await _ in answered { break } }
        var passes = 0
        while try engine.configured.count == 1, passes < 10 {
            await world.clock.pass { (try? engine.configured.count) == 2 }
            passes += 1
        }
        #expect(try engine.configured.count == 2)
        let answer = Task { try await session.answerDatabaseProblem(with: .repair) }
        #expect(await eventually { (try? engine.databaseAnswers) == [.repair] })

        try engine.setup = .answer(.databaseUnavailable)
        finishSaving.yield()
        await world.clock.settle()

        #expect(session.isConnected)
        finishAnswering.yield()
        #expect(try await answer.value == losses)
        session.stop()
    }

    /// A loop which does not suspend cannot be stopped by the time limit of the suite, so the process ends instead.
    @Test(arguments: [true, false])
    func theMainActorStaysFreeWhileAnAnswerIsPending(isInterrupted: Bool) async throws {
        let watchdog = Task.detached {
            try await Task.sleep(for: .seconds(45))
            fatalError("The main actor is not free while an answer about the database is pending.")
        }
        defer { watchdog.cancel() }
        // Damage found while the account is connected.
        let losses = DatabaseProblem.Losses(items: 2)
        world.prepareEngine = {
            ($0.report, $0.fault, $0.faultLosses) = (nil, DatabaseProblem(kind: .damaged(losses)), losses)
        }
        await startAndSettle()
        #expect(session.isConnected)
        let (release, continuation) = AsyncStream<Void>.makeStream()
        try engine.whileAnswering = { for await _ in release { break } }
        let answer = Task { try await session.answerDatabaseProblem(with: .repair) }
        #expect(await eventually { (try? engine.databaseAnswers) == [.repair] })
        let connections = try engine.connects

        if isInterrupted {
            try engine.interrupt()
        } else {
            world.folders.set(account.id, enabled: false)
            await session.refreshFolder()
        }
        await world.clock.pass()
        await world.clock.pass()

        #expect(try engine.connects == connections)
        continuation.yield()
        if isInterrupted {
            // The reply is gone with the connection; a new one tells what was lost, without a pause before it.
            await #expect(throws: EngineError.notConnected) { try await answer.value }
            #expect(await eventually { session.databaseLosses == losses && session.databaseProblem == nil })
        } else {
            #expect(try await answer.value == losses)
        }
        session.stop()
    }

    @Test func whatARepairLostIsToldAlsoWhenTheReplyGotLost() async throws {
        let losses = await startWithDamage()
        try engine.losesTheReply = true

        await #expect(throws: EngineError.notConnected) { try await session.answerDatabaseProblem(with: .repair) }

        #expect(await eventually { session.databaseProblem == nil && session.databaseLosses == losses })
        await session.dismissDatabaseLosses()
        #expect(session.databaseLosses == nil)
        #expect(try engine.unseenLosses == nil)
        session.stop()
    }

    @Test func theQuestionIsShownAlsoWhileTheServerCannotBeReached() async {
        let problem = DatabaseProblem(kind: .missing)
        world.prepareEngine = { ($0.setup, $0.fault) = (.answer(.connection), problem) }
        await startAndSettle()

        #expect(session.databaseProblem == problem)
        #expect(SyncState.of(session.status) == .databaseProblem)
        session.stop()
    }

    private static let download = RecentTransfer(id: "a", kind: .downloaded, name: "a.txt", path: "a.txt", date: Date(timeIntervalSinceReferenceDate: 0))

    @Test func theRecentListIsReadWithTheFailures() async {
        let download = Self.download
        world.prepareEngine = { ($0.activity, $0.recent) = (nil, [download]) }
        await startAndSettle()

        #expect(await eventually { session.recentTransfers == [download] })
        session.stop()
    }

    @Test func anIdleEngineHasTheRecentListReadAgain() async throws {
        await startAndSettle()
        #expect(session.recentTransfers.isEmpty)
        try engine.recent = [Self.download]

        session.engineReported(.idle)

        #expect(await eventually { session.recentTransfers == [Self.download] })
        session.stop()
    }

    @Test func noAnswerKeepsTheFormerList() async throws {
        let download = Self.download
        world.prepareEngine = { $0.recent = [download] }
        await startAndSettle()
        #expect(await eventually { session.recentTransfers == [download] })
        try engine.recent = nil

        await session.readRecentTransfers()

        #expect(session.recentTransfers == [download])
        session.stop()
    }

    @Test func connectsAndSendsTheAccount() async throws {
        await startAndSettle()

        #expect(session.isFolderEnabled)
        #expect(session.isConnected)
        #expect(!session.isPasswordUnsaved)
        #expect(try engine.configured.map(\.password) == ["secret"])
        session.stop()
        #expect(!session.isConnected)
    }

    @Test func startDoesNotWaitForTheEngineToAnswer() async throws {
        world.prepareEngine = { $0.setup = .never }

        await session.start()

        #expect(await eventually { world.engine(of: account.id)?.configured.count == 1 })
        #expect(!session.isConnected)
        session.stop()
    }

    @Test func waitsUntilTheFolderIsEnabled() async throws {
        world.folders.set(account.id, enabled: false)
        await startAndSettle()
        #expect(!session.isFolderEnabled)
        #expect(world.engine(of: account.id) == nil)

        world.folders.set(account.id, enabled: true)
        await session.refreshFolder()

        #expect(await eventually { session.isConnected })
        session.stop()
    }

    @Test func disconnectsWhenTheFolderIsTurnedOff() async throws {
        await startAndSettle()
        world.folders.set(account.id, enabled: false)
        await session.refreshFolder()

        #expect(await eventually { !session.isConnected })
        #expect(try !engine.isLinked)
        session.stop()
    }

    @Test func anUnreadableFolderListChangesNothing() async throws {
        await startAndSettle()
        world.folders.state.withLock { $0.refusesToList = true }
        await session.refreshFolder()
        #expect(session.isFolderEnabled)
        session.stop()
    }

    @Test func connectsAgainAfterAnInterruption() async throws {
        await startAndSettle()
        await world.clock.pass()

        try engine.interrupt()

        #expect(await eventually { (try? engine.configured.count) == 2 && session.isConnected })
        session.stop()
    }

    @Test func connectsAgainWhenTheEngineStopsAnswering() async throws {
        await startAndSettle()
        #expect(world.clock.pauses == [.seconds(15)])
        await world.clock.pass()
        #expect(try engine.connects == 1)
        try engine.isAnswering = false
        try engine.setup = .answer(.databaseUnavailable)

        await world.clock.pass()

        #expect(try engine.connects == 2)
        #expect(!session.isConnected)
        session.stop()
    }

    @Test func slowsDownAfterThreeFailuresAndRecovers() async throws {
        world.prepareEngine = { $0.isReachable = false }
        await startAndSettle()
        for _ in 0 ..< 4 { await world.clock.pass() }
        #expect(world.clock.pauses == [15, 15, 60, 60, 60].map { .seconds($0) })

        try engine.isReachable = true
        await world.clock.pass()

        #expect(session.isConnected)
        #expect(world.clock.pauses.last == .seconds(15))
        session.stop()
    }

    @Test func anEngineThatKeepsStoppingIsNotRestartedInALoop() async throws {
        await startAndSettle()
        for _ in 0 ..< 3 {
            #expect(await eventually { session.isConnected && world.clock.isWaitedFor })
            try engine.interrupt()
            #expect(await eventually { !session.isConnected && world.clock.isWaitedFor })
            await world.clock.pass()
        }
        #expect(try engine.connects == 4)
        session.stop()
    }

    @Test func anEngineThatStopsDuringSetupIsNotRestartedAtOnce() async throws {
        world.prepareEngine = { $0.setup = .interruption }
        await startAndSettle()
        #expect(try engine.connects == 1)
        #expect(world.clock.pauses == [.seconds(15)])
        session.stop()
    }

    @Test func sendsTheAccountAgainOnceTheServerAnswers() async throws {
        world.prepareEngine = { $0.setup = .answer(.connection) }
        world.servers.state.withLock { $0.failure = .unreachable }
        await startAndSettle()
        await world.clock.pass()
        #expect(try engine.configured.count == 1)
        #expect(!session.isConnected)
        #expect(!session.isSignInRequired)

        world.servers.state.withLock { $0.failure = nil }
        try engine.setup = .answer(nil)
        await world.clock.pass()

        #expect(try engine.configured.count == 2)
        #expect(session.isConnected)
        session.stop()
    }

    @Test(arguments: [ServerError.throttled(retryAfter: nil), .unexpectedResponse(200), .unreachable, .unavailable, .cancelled])
    func rejectedCredentialsAloneDoNotRequireSigningIn(answer: ServerError) async throws {
        world.prepareEngine = { $0.setup = .answer(.invalidCredentials) }
        world.servers.state.withLock { $0.failure = answer }
        await startAndSettle()
        #expect(!session.isSignInRequired)

        world.servers.state.withLock { $0.failure = nil }
        try engine.setup = .answer(nil)
        await world.clock.pass()
        #expect(session.isConnected)
        session.stop()
    }

    @Test func theCheckboxShowsWhatTheEngineSays() async throws {
        world.prepareEngine = { $0.keepsEverything = true }
        await startAndSettle()

        #expect(await eventually { session.keepsEverything == true })
        session.stop()
    }

    @Test func aRefusalToKeepEverythingIsSaidAndTheCheckboxStaysClear() async throws {
        struct NoRoom: LocalizedError { var errorDescription: String? { "No room." } }
        world.prepareEngine = { $0.keepFailure = NoRoom() }
        await startAndSettle()
        #expect(await eventually { session.keepsEverything == false })

        await session.setKeepsEverything(true)

        #expect(session.keepEverythingFailure == "No room.")
        #expect(session.keepsEverything == false && session.requestedKeepsEverything == nil)
        session.stop()
    }

    @Test func theCheckboxShowsWhatWasAskedWhileEverythingIsListed() async throws {
        await startAndSettle()
        let gate = StepGate()
        try engine.whileKeeping = { await gate.wait() }

        let keeping = Task { await session.setKeepsEverything(true) }
        #expect(await eventually { session.requestedKeepsEverything == true })

        gate.open()
        await keeping.value
        #expect(session.requestedKeepsEverything == nil && session.keepsEverything == true)
        session.stop()
    }

    @Test func theStorageSaidLastStaysWhileTheServerDoesNotAnswer() async throws {
        let storage = Storage(used: 250, total: 1000)
        world.servers.state.withLock { $0.storage = storage }
        await startAndSettle()
        await world.checkClock.settle()
        #expect(await eventually { session.storage == storage })

        world.servers.state.withLock { $0.checkFailure = .unreachable }
        await world.checkClock.pass()

        #expect(await eventually { session.status.serverError == .unreachable })
        #expect(session.storage == storage)
        session.stop()
    }

    @Test func aThrottlingServerIsAskedLaterAndNothingAsksToSignInAgain() async throws {
        world.prepareEngine = { $0.setup = .answer(.connection) }
        world.servers.state.withLock { $0.failure = .throttled(retryAfter: .seconds(600)) }
        await startAndSettle()
        await world.checkClock.settle()
        await world.clock.pass()

        #expect(SyncState.of(session.status) == .serverThrottling)
        #expect(!session.isSignInRequired)
        #expect(world.clock.pauses.last == .seconds(600))
        #expect(world.checkClock.pauses.last == .seconds(600))
        session.stop()
    }

    @Test func aPasswordTheServerRefusesRequiresSigningInAndIsNotSentAgain() async throws {
        world.prepareEngine = { $0.setup = .answer(.invalidCredentials) }
        world.servers.state.withLock { $0.failure = .unauthorized }
        await session.start()

        #expect(await eventually { session.isSignInRequired })
        #expect(!session.isConnected)
        #expect(world.clock.pauses.isEmpty)
        await world.checkClock.settle()
        // The connection and the check for changes each find out on their own, once at most.
        #expect(world.servers.requests <= 1)
        #expect(world.servers.checks == 1)
        session.stop()
    }

    @Test func aPasswordRefusedOnlyForTheUserRequiresSigningIn() async throws {
        world.prepareEngine = { $0.setup = .answer(.invalidCredentials) }
        world.servers.state.withLock {
            $0.userFailure = .unauthorized
            $0.checkFailure = .unreachable
        }
        await session.start()

        #expect(await eventually { session.isSignInRequired })
        await world.checkClock.settle()
        #expect(world.servers.requests == 1)
        #expect(world.clock.pauses.isEmpty)
        session.stop()
    }

    @Test func aMissingPasswordRequiresSigningIn() async throws {
        world.passwords.state.withLock { $0.saved = [:] }
        await session.start()
        #expect(await eventually { session.isSignInRequired })
        #expect(!session.isConnected)
        session.stop()
    }

    @Test func aPasswordTheEngineCouldNotSaveIsConnectedAndSavedLater() async throws {
        world.prepareEngine = { $0.setup = .answer(.credentialStorageUnavailable) }
        await startAndSettle()
        #expect(session.isConnected)
        #expect(session.isPasswordUnsaved)

        for _ in 0 ..< 4 { await world.clock.pass() }
        #expect(try engine.configured.count == 2)
        #expect(session.isConnected)
        #expect(session.isPasswordUnsaved)

        try engine.setup = .answer(.connection)
        for _ in 0 ..< 4 { await world.clock.pass() }
        #expect(session.isConnected)
        #expect(session.isPasswordUnsaved)

        try engine.setup = .answer(nil)
        for _ in 0 ..< 4 { await world.clock.pass() }
        #expect(!session.isPasswordUnsaved)
        #expect(try engine.connects == 1)
        session.stop()
    }

    @Test func stoppingDuringSetupLeavesItDisconnected() async throws {
        world.prepareEngine = { $0.setup = .never }
        await session.start()
        #expect(await eventually { world.engine(of: account.id)?.configured.count == 1 })

        session.stop()

        #expect(try !engine.isLinked)
        #expect(!session.isConnected)
        #expect(!session.isSignInRequired)
    }
}

