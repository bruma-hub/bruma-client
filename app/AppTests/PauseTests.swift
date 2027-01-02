// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import Foundation
import Testing

/// What an account can be doing when syncing is paused.
enum PausedSituation: CaseIterable {
    case signedIn, offline, signingIn, signedOut, folderOff, removing, rebuilding, wiping
}

@MainActor @Suite("Pause", .timeLimit(.minutes(1)))
struct PauseTests {
    private let world: AccountWorld
    private let account: Account
    private let model: AppModel

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        model = AppModel(services: world.services)
    }

    private var session: AccountSession { get throws { try #require(model.sessions.first) } }

    private var engine: FakeEngine { get throws { try #require(world.engine(of: account.id)) } }

    private func start(_ model: AppModel) async throws {
        await model.start()
        try #require(await eventually { model.sessions.first?.isConnected == true })
        await world.clock.settle()
        await world.checkClock.settle()
    }

    private func pause() async throws {
        model.setPaused(true)
        try #require(await eventually { model.sessions.allSatisfy(\.isPaused) })
    }

    private func stop(_ model: AppModel) {
        model.sessions.forEach { $0.stop() }
    }

    @Test func pausingTellsEveryEngineAndStopsAskingTheServer() async throws {
        let other = try world.existingAccount(userID: "bo")
        world.servers.state.withLock { $0.pushEndpoint = URL(string: "wss://cloud.example.com/push/ws") }
        try await start(model)
        try #require(await eventually { !world.push.sockets.isEmpty })
        try #require(await eventually { model.sessions.allSatisfy(\.isConnected) })

        try await pause()

        for id in [account.id, other.id] {
            #expect(world.engine(of: id)?.syncPauses.last == true)
        }
        let checks = world.servers.checks
        let signals = try engine.signals
        await model.checkForChanges()
        for _ in 1 ... 3 { await world.clock.pass() }
        #expect(world.servers.checks == checks)
        #expect(try engine.signals == signals)
        #expect(model.state == .paused)
        #expect(await eventually { world.push.sockets.allSatisfy { $0.isClosed } })
        stop(model)
    }

    @Test func pendingFilesAreStillReadWhilePaused() async throws {
        try await start(model)
        try await pause()

        world.folders.setPending([SyncProblem(path: "a", name: "a", failure: .serverUnreachable, itemIdentifier: "1")])

        #expect(await eventually { (try? session.status.problems.map(\.id)) == ["1"] })
        #expect(model.state == .paused)
        stop(model)
    }

    @Test func aPauseTheExtensionDidNotAnswerIsTriedAgain() async throws {
        try await start(model)
        try engine.refusesToPause = true

        model.setPaused(true)
        await world.clock.settle()

        #expect(try !session.isPaused)
        try engine.refusesToPause = false
        await world.clock.pass { (try? session.isPaused) == true }
        #expect(await eventually { (try? session.isPaused) == true })
        stop(model)
    }

    @Test func pausingSurvivesARestart() async throws {
        try await start(model)
        try await pause()
        stop(model)
        world.journal.clear()
        let checks = world.servers.checks
        let later = AppModel(services: world.services)

        await later.start()

        #expect(await eventually { later.sessions.first?.isConnected == true && later.sessions.first?.isPaused == true })
        #expect(later.isPaused)
        #expect(world.journal.entries == ["pause", "configure"])
        await world.clock.settle()
        #expect(world.servers.checks == checks)
        stop(later)
    }

    @Test func anAccountAddedWhilePausedIsPausedFirst() async throws {
        try await start(model)
        try await pause()
        world.journal.clear()
        world.servers.state.withLock { $0.user = ServerUser(id: "cy", displayName: "Cy") }

        let added = try await model.addAccount(from: LoginResult(server: account.server, loginName: "cy", appPassword: "word"))

        #expect(await eventually { added.isConnected && added.isPaused })
        let entries = world.journal.entries
        #expect(entries.firstIndex(of: "pause").map { $0 < entries.firstIndex(of: "configure") ?? 0 } == true)
        #expect(!entries.contains("resume"))
        stop(model)
    }

    @Test func resumingReleasesBeforeItChecks() async throws {
        try await start(model)
        try await pause()
        world.journal.clear()
        try engine.refusesToPause = true
        let checks = world.servers.checks

        model.setPaused(false)
        await world.clock.settle()

        #expect(try session.isPaused)
        #expect(world.servers.checks == checks)
        try engine.refusesToPause = false
        await world.clock.pass { (try? session.isPaused) == false }
        #expect(await eventually { world.journal.entries.contains("signal") })
        #expect(world.journal.entries.filter { ["resume", "signal"].contains($0) } == ["resume", "signal"])
        stop(model)
    }

    @Test func resumingWaitsOutTheServersLimit() async throws {
        try await start(model)
        world.servers.state.withLock { $0.checkFailure = .throttled(retryAfter: .seconds(600)) }
        await world.checkClock.pass()
        try #require(await eventually { model.state == .serverThrottling })
        try await pause()
        world.servers.state.withLock { $0.checkFailure = nil }
        world.now += 100
        let checks = world.servers.checks

        model.setPaused(false)

        #expect(await eventually { world.checkClock.pauses.last == .seconds(500) })
        #expect(world.servers.checks == checks)
        stop(model)
    }

    @Test func aHeldChangeIsNotPartOfAProblemReport() async throws {
        try await start(model)
        try await pause()
        try engine.report = EngineReport(
            problems: [SyncProblem(path: "a", name: "a", failure: .serverUnreachable, itemIdentifier: "1")],
            total: 1, hasReadRemoteChanges: true
        )
        try session.engineFailuresChanged()
        try #require(await eventually { (try? session.status.problems.count) == 1 })

        let reported = try await session.reportAccount(logsDirectory: nil)

        #expect(reported.problems.isEmpty)
        #expect(reported.state == .paused)
        stop(model)
    }

    /// Passes the clocks of the checks until the ordered wipe is reported.
    private func expectAWipeToBeNoticed() async {
        world.servers.state.withLock {
            $0.failure = .unauthorized
            _ = $0.ordersWipe.insert("secret")
        }
        let isReported = { [servers = world.servers] in !servers.state.withLock { $0.reportedWipes }.isEmpty }
        for _ in 1 ... 3 where !isReported() {
            if world.checkClock.isWaitedFor { await world.checkClock.pass(unless: isReported) }
            if !isReported(), world.wipeClock.isWaitedFor { await world.wipeClock.pass(unless: isReported) }
        }
        #expect(await eventually(isReported))
    }

    private func pauseAndResume() async {
        model.setPaused(true)
        // Only a connected engine can confirm the pause.
        _ = await eventually { model.sessions.allSatisfy { $0.isPaused || !$0.isConnected || !$0.isFolderEnabled } }
        model.setPaused(false)
    }

    @Test(arguments: PausedSituation.allCases)
    func pausingAndResumingLeavesAnAccountAsItWas(situation: PausedSituation) async throws {
        let gate = StepGate()
        switch situation {
            case .signingIn:
                world.prepareEngine = { $0.whileConfiguring = { await gate.wait() } }
                await model.start()
                try #require(await eventually { gate.isReached })
            default:
                try await start(model)
        }
        var change: Task<Void, any Error>?
        switch situation {
            case .signedIn, .signingIn:
                break
            case .offline:
                world.servers.state.withLock { $0.failure = .unreachable }
                await world.checkClock.pass()
                try #require(await eventually { model.state == .offline })
            case .signedOut:
                world.servers.state.withLock { $0.failure = .unauthorized }
                await world.checkClock.pass()
                try #require(await eventually { model.state == .signInRequired })
            case .folderOff:
                world.folders.set(account.id, enabled: false)
                try #require(await eventually { model.state == .folderOff })
            case .removing:
                world.folders.state.withLock { $0.afterRemoving = { await gate.wait() } }
                let session = try session
                change = Task { _ = try await model.removeAccount(session, isServerAsked: true) }
                try #require(await eventually { gate.isReached })
            case .rebuilding:
                world.folders.state.withLock { $0.whileAdding = { await gate.wait() } }
                let session = try session
                change = Task { _ = try await model.rebuildFolder(of: session, isServerAsked: true) }
                try #require(await eventually { gate.isReached })
            case .wiping:
                world.folders.state.withLock { $0.refusesToRemove = true }
                world.servers.state.withLock {
                    $0.failure = .unauthorized
                    _ = $0.ordersWipe.insert("secret")
                }
                await world.checkClock.pass { model.sessions.isEmpty }
                try #require(await eventually { model.sessions.isEmpty })
        }
        let before = model.state

        await pauseAndResume()
        gate.open()
        try await change?.value

        switch situation {
            case .signedIn, .offline, .signedOut, .folderOff:
                #expect(await eventually { model.state == before })
                #expect(model.sessions.allSatisfy { !$0.isPaused })
                await expectAWipeToBeNoticed()
            case .signingIn, .rebuilding:
                #expect(await eventually { model.state == .upToDate })
                #expect(model.sessions.allSatisfy { !$0.isPaused })
                await expectAWipeToBeNoticed()
            case .removing:
                #expect(model.sessions.isEmpty)
            case .wiping:
                world.folders.state.withLock { $0.refusesToRemove = false }
                await world.wipeClock.pass { !world.servers.state.withLock { $0.reportedWipes }.isEmpty }
                #expect(await eventually { world.servers.state.withLock { $0.reportedWipes } == ["secret"] })
        }
        stop(model)
    }

    @Test func moreHeldChangesThanTheEngineListsReadAsPaused() async throws {
        try await start(model)
        try await pause()
        let listed = (1 ... 500).map { SyncProblem(path: "\($0)", name: "\($0)", failure: .serverUnreachable, itemIdentifier: "\($0)") }
        try engine.report = EngineReport(
            problems: listed, total: 600, hasReadRemoteChanges: true, itemCount: 600, unlistedWaitingForServer: Set((501 ... 600).map(String.init))
        )

        try session.engineFailuresChanged()

        #expect(await eventually { (try? session.status.filesWaiting) == 600 })
        #expect(model.state == .paused)
        #expect(try session.status.unlistedProblems == 0)
        stop(model)
    }

    @Test func anEngineWhichDoesNotAnswerAResumeStillGetsItsAccount() async throws {
        world.prepareEngine = { $0.refusesToPause = true }

        await model.start()

        #expect(await eventually { model.sessions.first?.isConnected == true })
        #expect(world.journal.entries.contains("configure"))
        stop(model)
    }

    @Test func aQuickPauseAndResumeDoNotCutShortTheWaitForTheServer() async throws {
        world.prepareEngine = { $0.setup = .answer(.connection) }
        world.servers.state.withLock { $0.userFailure = .throttled(retryAfter: .seconds(600)) }
        await model.start()
        try #require(await eventually { world.clock.isWaitedFor })
        await world.clock.pass()
        try #require(await eventually { world.clock.pauses.last == .seconds(600) })
        let requests = world.servers.requests
        let pauses = world.clock.pauses.count

        model.setPaused(true)
        model.setPaused(false)
        _ = await eventually { world.servers.requests != requests || world.clock.pauses.count != pauses }

        #expect(world.servers.requests == requests)
        #expect(world.clock.pauses.count == pauses)
        stop(model)
    }

    @Test func aResumeWhichFailedOnceIsSentAgain() async throws {
        try await start(model)
        try await pause()
        world.folders.set(account.id, enabled: false)
        try #require(await eventually { model.state == .folderOff })
        try engine.refusesToPause = true
        model.setPaused(false)
        world.folders.set(account.id, enabled: true)
        try #require(await eventually { model.sessions.first?.isConnected == true })

        try engine.refusesToPause = false
        await world.clock.pass()

        #expect(await eventually { (try? engine.syncPauses.last) == false })
        stop(model)
    }

    @Test func aPauseReachesAnEngineWhoseLinkWasLostDuringTheWaitForTheServer() async throws {
        world.prepareEngine = { $0.setup = .answer(.connection) }
        world.servers.state.withLock { $0.userFailure = .throttled(retryAfter: .seconds(600)) }
        await model.start()
        try #require(await eventually { world.clock.isWaitedFor })
        await world.clock.pass()
        try #require(await eventually { world.clock.pauses.last == .seconds(600) })
        let requests = world.servers.requests
        try engine.loseLink()

        model.setPaused(true)

        #expect(await eventually { (try? engine.syncPauses.last) == true })
        model.setPaused(false)
        await world.clock.pass()
        #expect(await eventually { (try? engine.syncPauses.last) == false })
        #expect(world.servers.requests == requests)
        #expect(await eventually { world.clock.pauses.last == .seconds(600) })
        stop(model)
    }

    @Test func aWipeOrderedWhilePausedIsCarriedOutAndReported() async throws {
        try await start(model)
        try await pause()
        world.servers.state.withLock {
            $0.failure = .unauthorized
            _ = $0.ordersWipe.insert("secret")
        }

        await world.wipeClock.pass { !world.servers.state.withLock { $0.reportedWipes.isEmpty } }

        #expect(await eventually { world.servers.state.withLock { $0.reportedWipes } == ["secret"] })
        stop(model)
    }
}
