// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

/// New terms of service and a server version that is not supported, as an account hears of them from its checks.
@MainActor @Suite("Holding back for the server", .timeLimit(.minutes(1)))
struct ServerHoldTests {
    private let world: AccountWorld
    private let model: AppModel
    private let account: Account

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        model = AppModel(services: world.services)
    }

    private var engine: FakeEngine { get throws { try #require(world.engine(of: account.id)) } }
    private var session: AccountSession { get throws { try #require(model.sessions.first) } }
    private func stopAll() { model.sessions.forEach { $0.stop() } }

    private func startUpToDate() async throws {
        await model.start()
        await world.clock.settle()
        await world.checkClock.settle()
        try #require(await eventually { model.state == .upToDate })
    }

    private func check(answering failure: ServerError?) async {
        world.servers.state.withLock { $0.checkFailure = failure }
        await world.checkClock.pass()
    }

    @Test func newTermsHoldTheEngineUntilTheyAreAccepted() async throws {
        try await startUpToDate()
        defer { stopAll() }

        await check(answering: .termsRequired)

        #expect(await eventually { model.state == .termsRequired })
        #expect(await eventually { (try? engine.serverHolds.last) == "terms" })
        #expect(world.servers.state.withLock { $0.wipeChecks } == 0)
        world.folders.clearRetries()

        await check(answering: nil)

        #expect(await eventually { model.state == .upToDate })
        #expect(try engine.serverHolds.last == .some(nil))
        #expect(await eventually { !world.folders.retries.isEmpty })
    }

    @Test func anUnsupportedVersionHoldsTheEngineUntilItIsSupportedAgain() async throws {
        world.servers.state.withLock { $0.versionFailure = .unsupportedVersion(19) }
        await model.start()
        defer { stopAll() }
        await world.clock.settle()
        await world.checkClock.settle()

        #expect(await eventually { model.state == .serverUnsupported(19) })
        #expect(await eventually { (try? engine.serverHolds.last) == "unsupportedVersion" })
        #expect(world.servers.checks == 0)

        world.servers.state.withLock { $0.versionFailure = nil }
        await world.checkClock.pass()

        #expect(await eventually { model.state == .upToDate })
        #expect(try engine.serverHolds.last == .some(nil))
    }

    @Test func aFailureThatCannotTellLeavesTheEngineHeld() async throws {
        try await startUpToDate()
        defer { stopAll() }
        await check(answering: .termsRequired)
        try #require(await eventually { (try? engine.serverHolds.last) == "terms" })
        let told = try engine.serverHolds.count

        await check(answering: .unreachable)

        #expect(await eventually { model.state == .offline })
        #expect(try engine.serverHolds.count == told)
    }

    @Test func theVersionIsAskedAgainAfterAQuarterOfAnHour() async throws {
        try await startUpToDate()
        defer { stopAll() }
        let asked = world.servers.state.withLock { $0.versionChecks }
        await world.checkClock.pass()
        #expect(world.servers.state.withLock { $0.versionChecks } == asked)

        world.servers.state.withLock { $0.versionFailure = .unsupportedVersion(19) }
        world.now += 900
        await world.checkClock.pass()

        #expect(await eventually { model.state == .serverUnsupported(19) })
    }

    @Test func openTermsAreFoundThoughTheListingSucceeds() async throws {
        world.servers.state.withLock { $0.termsState = .open }
        await model.start()
        defer { stopAll() }
        await world.clock.settle()
        await world.checkClock.settle()

        #expect(await eventually { model.state == .termsRequired })
        #expect(await eventually { (try? engine.serverHolds.last) == "terms" })
        #expect(try !engine.serverHolds.contains(nil))
    }

    @Test func termsTheExtensionNoticesAreCheckedAtOnce() async throws {
        try await startUpToDate()
        defer { stopAll() }
        world.servers.state.withLock { $0.termsState = .open }
        let told = try engine.serverHolds.count

        model.engineHeld(reason: "terms", domain: account.id.uuidString)

        #expect(await eventually { model.state == .termsRequired })
        #expect(try engine.serverHolds.dropFirst(told).allSatisfy { $0 == "terms" })
    }

    @Test func anUnansweredTermsQuestionReleasesNothing() async throws {
        world.servers.state.withLock { $0.termsState = .open }
        await model.start()
        defer { stopAll() }
        await world.clock.settle()
        await world.checkClock.settle()
        try #require(await eventually { model.state == .termsRequired })

        world.servers.state.withLock { $0.termsState = .unknown }
        await world.checkClock.pass()
        await world.checkClock.pass()

        #expect(model.state == .termsRequired)
        #expect(try !engine.serverHolds.contains(nil))
    }

    @Test func aServerWhichNamesNoVersionReleasesNothing() async throws {
        world.servers.state.withLock { $0.isVersionSaid = false }
        try await startUpToDate()
        defer { stopAll() }

        #expect(try engine.serverHolds.isEmpty)

        world.now += 900
        await world.checkClock.pass()

        #expect(await eventually { (try? engine.serverHolds) == [nil] })
    }
}
