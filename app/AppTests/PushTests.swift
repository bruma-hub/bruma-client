// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import Foundation
import Testing

@MainActor @Suite("Push", .timeLimit(.minutes(1)))
struct PushTests {
    private let world: AccountWorld
    private let account: Account
    private let events = IgnoredEvents()
    private let session: AccountSession

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        world.servers.state.withLock { $0.pushEndpoint = URL(string: "wss://cloud.example.com/push/ws") }
        session = AccountSession(account: account, services: world.services, events: events)
    }

    private var engine: FakeEngine { get throws { try #require(world.engine(of: account.id)) } }

    private var socket: FakePushSocket { get throws { try #require(world.push.sockets.last) } }

    private func start() async {
        await session.start()
        await world.clock.settle()
        await world.checkClock.settle()
    }

    /// Signed in, and the look that follows is done.
    private func startWithPush() async throws {
        await start()
        try #require(await eventually { world.push.sockets.last?.sent.count == 2 })
        let checks = world.servers.checks
        let pauses = world.checkClock.pauses.count
        try socket.push("authenticated")
        try #require(await eventually { world.servers.checks == checks + 1 && world.checkClock.pauses.count == pauses + 1 })
    }

    @Test func aPushMessageHasMacOSLook() async throws {
        try await startWithPush()
        await world.checkClock.pass()
        let signals = try engine.signals
        world.servers.state.withLock { $0.etag = "b" }

        try socket.push("notify_file")

        #expect(await eventually { (try? engine.signals) == signals + 1 })
        session.stop()
    }

    @Test func withPushAndNothingWaitingTheServerIsNotAskedEveryTick() async throws {
        try await startWithPush()
        // The events of these tests reach nobody, and without the engine's word the account stays "connecting".
        session.engineReported(.idle)
        try #require(await eventually { SyncState.of(session.status) == .upToDate })
        let checks = world.servers.checks

        for _ in 1 ... 9 { await world.checkClock.pass() }
        #expect(world.servers.checks == checks)
        await world.checkClock.pass()

        #expect(world.servers.checks == checks + 1)
        #expect(SyncState.of(session.status) == .upToDate)
        session.stop()
    }

    @Test func withAnItemWaitingItIsAskedEveryTick() async throws {
        world.prepareEngine = {
            $0.list([SyncProblem(path: "a", name: "a", failure: .serverUnreachable, itemIdentifier: "1")])
        }
        try await startWithPush()
        let checks = world.servers.checks

        for _ in 1 ... 3 { await world.checkClock.pass() }

        #expect(world.servers.checks == checks + 3)
        session.stop()
    }

    @Test func withoutPushItIsAskedEveryTick() async {
        world.servers.state.withLock { $0.pushEndpoint = nil }
        await start()
        let checks = world.servers.checks

        for _ in 1 ... 3 { await world.checkClock.pass() }

        #expect(world.servers.checks == checks + 3)
        #expect(world.push.sockets.isEmpty)
        #expect(await eventually { world.servers.state.withLock { $0.endpointRequests } == 1 })
        session.stop()
    }

    @Test func aPushedCheckDoesNotHurryTheRetries() async throws {
        try await startWithPush()
        await world.checkClock.pass()
        world.folders.clearRetries()
        // The pushed check is the first to see it, and a scheduled one would retry at once.
        try engine.list([SyncProblem(path: "a", name: "a", failure: .serverUnreachable, itemIdentifier: "1")])
        let checks = world.servers.checks
        let pauses = world.checkClock.pauses.count

        try socket.push("notify_file")
        #expect(await eventually { world.servers.checks == checks + 1 && world.checkClock.pauses.count == pauses + 1 })
        #expect(!world.folders.retries.contains { $0.contains(.serverUnreachable) })

        await world.checkClock.pass()
        #expect(await eventually { world.folders.retries.contains { $0.contains(.serverUnreachable) } })
        session.stop()
    }

    @Test func sleepClosesTheConnectionAndWakingOpensItAndChecks() async throws {
        try await startWithPush()
        await world.checkClock.pass()
        let former = try socket

        world.push.send(.willSleep)
        #expect(await eventually { former.isClosed })
        #expect(world.push.sockets.count == 1)
        let checks = world.servers.checks
        world.push.send(.didWake)

        #expect(await eventually { world.push.sockets.count == 2 && world.servers.checks == checks + 1 })
        session.stop()
    }

    @Test func aRefusedPasswordIsNoticedWithinTenTicksAndStopsPush() async throws {
        try await startWithPush()
        session.onWipeOrdered = { [journal = world.journal] in journal.note("wipe \($0)") }
        world.servers.state.withLock {
            $0.checkFailure = .unauthorized
            $0.ordersWipe = ["secret"]
        }

        for _ in 1 ... 10 { await world.checkClock.pass() }

        #expect(session.isSignInRequired)
        #expect(await eventually { world.journal.entries.contains("wipe secret") })
        #expect(await eventually { (try? socket.isClosed) == true })
        #expect(world.push.sockets.count == 1)
        session.stop()
    }

    @Test func aLimitingServerSilencesPush() async throws {
        try await startWithPush()
        world.servers.state.withLock { $0.checkFailure = .throttled(retryAfter: .seconds(600)) }

        for _ in 1 ... 10 { await world.checkClock.pass() }

        #expect(await eventually { world.pushClock.pauses.contains(.seconds(600)) })
        #expect(try socket.isClosed)
        #expect(world.push.sockets.count == 1)
        session.stop()
    }

    @Test func aFolderThatIsTurnedOffStopsPush() async throws {
        try await startWithPush()

        world.folders.set(account.id, enabled: false)
        await session.refreshFolder()

        #expect(await eventually { (try? socket.isClosed) == true })
        session.stop()
    }

    @Test func aLimitingServerIsHeardAtTheUpgrade() throws {
        let response = try #require(HTTPURLResponse(
            url: URL(string: "https://cloud.example.com/push/ws")!, statusCode: 429, httpVersion: nil,
            headerFields: ["Retry-After": "120"]
        ))

        #expect(URLSessionPushSocket.failure(after: response) == .throttled(retryAfter: .seconds(120)))
        #expect(URLSessionPushSocket.failure(after: nil) == .unreachable)
    }
}
