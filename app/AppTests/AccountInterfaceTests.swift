// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

/// What the windows offer for an account: its picture, and buttons only while they do something.
@MainActor @Suite("Account interface", .timeLimit(.minutes(1)))
struct AccountInterfaceTests {
    private let world: AccountWorld
    private let model: AppModel
    private let account: Account

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        model = AppModel(services: world.services)
        world.servers.state.withLock { $0.avatar = Self.picture }
    }

    private func stopAll() { model.sessions.forEach { $0.stop() } }

    private static let picture = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

    private var requests: [String] { world.servers.state.withLock { $0.avatarRequests } }

    private func start() async throws -> AccountSession {
        await model.start()
        await world.clock.settle()
        await world.checkClock.settle()
        let session = try #require(model.sessions.first)
        #expect(await eventually { session.canLoadAvatar })
        return session
    }

    @Test func thePictureIsAskedForOnceWithTheAccountsPassword() async throws {
        let session = try await start()
        defer { stopAll() }

        await session.loadAvatar()
        await session.loadAvatar()

        #expect(session.avatar == Self.picture)
        #expect(requests == ["secret"])
    }

    @Test func nothingIsAskedWhilePaused() async throws {
        let session = try await start()
        defer { stopAll() }
        model.setPaused(true)
        await world.clock.settle()

        await session.loadAvatar()

        #expect(!session.canLoadAvatar && requests.isEmpty)
    }

    @Test func nothingIsAskedWhileTheServerDoesNotAnswer() async throws {
        let session = try await start()
        defer { stopAll() }
        world.servers.state.withLock { $0.checkFailure = .unreachable }
        await world.checkClock.pass()
        #expect(await eventually { !session.canLoadAvatar })

        await session.loadAvatar()

        #expect(requests.isEmpty)
    }

    @Test func aFailedRequestIsNotRepeated() async throws {
        world.servers.state.withLock { $0.avatarFailure = .unexpectedResponse(404) }
        let session = try await start()
        defer { stopAll() }

        await session.loadAvatar()
        await session.loadAvatar()

        #expect(session.avatar == nil)
        #expect(requests.count == 1)
    }

    @Test func whatIsNoPictureIsNotKept() async throws {
        world.servers.state.withLock { $0.avatar = Data("<html>".utf8) }
        let session = try await start()
        defer { stopAll() }

        await session.loadAvatar()

        #expect(session.avatar == nil)
    }

    @Test func checkingForChangesAndRetryingAreNotOfferedWhilePaused() async throws {
        let session = try await start()
        defer { stopAll() }
        #expect(await eventually { session.canCheckForChanges && model.canCheckForChanges })
        // Nothing waits for room, so there is nothing to retry.
        #expect(!model.canRetryUploads)

        model.setPaused(true)
        #expect(!model.canCheckForChanges)
    }
}
