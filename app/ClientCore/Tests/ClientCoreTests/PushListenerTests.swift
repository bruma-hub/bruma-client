// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Synchronization
import Testing

private final class Socket: PushSocket {
    private let messages = AsyncStream.makeStream(of: String.self)
    private let state = Mutex((sent: [String](), isClosed: false, pings: 0, isHalfOpen: false))
    var sent: [String] { state.withLock { $0.sent } }
    var isClosed: Bool { state.withLock { $0.isClosed } }
    var pings: Int { state.withLock { $0.pings } }

    func push(_ message: String) { messages.continuation.yield(message) }
    /// Nothing answers a ping any more, and nothing says that the connection is gone.
    func loseTheOtherEnd() { state.withLock { $0.isHalfOpen = true } }
    func send(_ text: String) async throws(ServerError) { state.withLock { $0.sent.append(text) } }

    func receive() async throws(ServerError) -> String {
        for await message in messages.stream { return message }
        throw .unreachable
    }

    func ping() async throws(ServerError) {
        if isClosed { throw .unreachable }
        let isHalfOpen = state.withLock {
            $0.pings += 1
            return $0.isHalfOpen
        }
        guard isHalfOpen else { return }
        while !isClosed { try? await Task.sleep(for: .milliseconds(2)) }
        throw .unreachable
    }

    func close() {
        state.withLock { $0.isClosed = true }
        messages.continuation.finish()
    }
}

/// The push server, as one listener sees it.
private final class Server: Sendable {
    struct State {
        var endpoint = URL(string: "wss://cloud.example.com/push/ws")
        var isReachable = true
        var opens = 0
        var sockets: [Socket] = []
        var events = 0
    }

    let state = Mutex(State())
    let sleeps = Sleeps()
    var opens: Int { state.withLock { $0.opens } }
    var events: Int { state.withLock { $0.events } }
    var socket: Socket? { state.withLock { $0.sockets.last } }

    func listener() -> PushListener {
        PushListener(
            endpoint: { () throws(ServerError) in self.state.withLock { $0.endpoint } },
            open: { _ throws(ServerError) in
                let socket = self.state.withLock { state -> Socket? in
                    state.opens += 1
                    guard state.isReachable else { return nil }
                    let socket = Socket()
                    state.sockets.append(socket)
                    return socket
                }
                guard let socket else { throw .unreachable }
                return socket
            },
            credentials: { ("ana", "app-secret") },
            onEvent: { self.state.withLock { $0.events += 1 } },
            sleep: { await self.sleeps.sleep($0) }, jitter: { 1 }
        )
    }

    /// The socket of the given connection, once it has signed in.
    func signedIn(_ number: Int) async throws -> Socket {
        try #require(await eventually { self.state.withLock { $0.sockets.count == number } && self.socket?.sent.count == 2 })
        return try #require(socket)
    }
}

/// How long a listener with nothing to do sleeps.
private let idle = Duration.seconds(86400)

@Suite(.timeLimit(.minutes(1)))
struct PushListenerTests {
    private let server = Server()

    private func running(_ test: (PushListener) async throws -> Void) async rethrows {
        let listener = server.listener()
        let run = Task { await listener.run() }
        defer { run.cancel() }
        try await test(listener)
    }

    @Test func itSignsInWithTheLoginAndThePassword() async throws {
        try await running { _ in
            let socket = try await server.signedIn(1)
            #expect(socket.sent == ["ana", "app-secret"])
        }
    }

    @Test func beingSignedInAndEveryMessageAsksForALook() async throws {
        try await running { listener in
            let socket = try await server.signedIn(1)
            for message in ["authenticated", "something else", "notify_file", "notify_file_id [1]", "notify_notification"] {
                socket.push(message)
            }
            #expect(await eventually { server.events >= 4 })
            #expect(await listener.isConnected)

            // The wait for the next connection comes after every message and the look for the drop.
            socket.close()
            #expect(await eventually { server.sleeps.isWaiting(for: .seconds(5)) })
            #expect(server.events == 5)
        }
    }

    @Test func aDroppedConnectionAsksForOneLook() async throws {
        try await running { listener in
            let socket = try await server.signedIn(1)
            socket.push("authenticated")
            #expect(await eventually { server.events == 1 })
            socket.close()
            #expect(await eventually { server.events == 2 })
            #expect(await !listener.isConnected)
        }
    }

    @Test func reconnectingWaitsLongerEachTime() async {
        server.state.withLock { $0.isReachable = false }
        await running { _ in
            let waits = [5, 10, 20, 40, 80, 160, 320, 640, 900, 900].map { Duration.seconds($0) }
            for wait in waits { #expect(await server.sleeps.release(wait)) }
            #expect(Array(server.sleeps.log.prefix(waits.count)) == waits)
        }
    }

    @Test func onlyAnAnsweredPingStartsTheWaitsOver() async throws {
        try await running { _ in
            for (number, wait) in [(1, 5), (2, 10)] {
                let socket = try await server.signedIn(number)
                socket.push("authenticated")
                #expect(await eventually { server.events == number * 2 - 1 })
                socket.close()
                #expect(await server.sleeps.release(.seconds(wait)))
            }
            let socket = try await server.signedIn(3)
            socket.push("authenticated")
            #expect(await eventually { server.events == 5 })
            let waits: @Sendable () -> Int = { server.sleeps.log.filter { $0 == .seconds(30) }.count }
            #expect(await eventually { server.sleeps.isWaiting(for: .seconds(30)) })
            let before = waits()
            #expect(await server.sleeps.release(.seconds(30)))
            // The limit for the answer and the wait for the next ping, which begins after the answer.
            #expect(await eventually { waits() == before + 2 && server.sleeps.isWaiting(for: .seconds(30)) })
            #expect(socket.pings == 1)
            socket.close()
            #expect(await eventually { server.sleeps.isWaiting(for: .seconds(5)) })
        }
    }

    @Test func aPingWithoutAnAnswerEndsTheConnection() async throws {
        try await running { _ in
            let socket = try await server.signedIn(1)
            socket.push("authenticated")
            #expect(await eventually { server.events == 1 })
            socket.loseTheOtherEnd()

            #expect(await server.sleeps.release(.seconds(30)))
            #expect(await eventually { socket.pings == 1 })
            // The limit for the answer.
            #expect(await server.sleeps.release(.seconds(30)))

            #expect(await eventually { socket.isClosed && server.sleeps.isWaiting(for: .seconds(5)) })
        }
    }

    @Test func aSignInThatIsNeverConfirmedIsGivenUp() async throws {
        try await running { _ in
            let socket = try await server.signedIn(1)
            #expect(await server.sleeps.release(.seconds(30)))
            #expect(await eventually { socket.isClosed && server.sleeps.isWaiting(for: .seconds(5)) })
        }
    }

    @Test func aRefusedPasswordIsNotSentAgainUntilTheServerAcceptsIt() async throws {
        try await running { listener in
            for number in 1 ... 3 {
                let socket = try await server.signedIn(number)
                socket.push("err: Invalid credentials")
                #expect(await eventually { socket.isClosed && server.sleeps.isWaiting(for: idle) })
                #expect(server.opens == number)
                await listener.serverAccepted()
            }
            // A listener that started over would have ended this wait at once.
            #expect(server.sleeps.isWaiting(for: idle))
            #expect(server.opens == 3)
            #expect(server.sleeps.log.allSatisfy { $0 == idle || $0 == .seconds(30) })
        }
    }

    @Test func aLimitingServerIsLeftAlone() async throws {
        try await running { listener in
            let socket = try await server.signedIn(1)
            socket.push("authenticated")
            #expect(await eventually { await listener.isConnected })

            await listener.pause(for: .seconds(600))
            #expect(await !listener.isConnected)
            #expect(await eventually { socket.isClosed && server.sleeps.isWaiting(for: .seconds(600)) })
            await listener.restart()
            await listener.serverAccepted()
            #expect(server.sleeps.isWaiting(for: .seconds(600)))
            #expect(server.opens == 1)

            #expect(await server.sleeps.release(.seconds(600)))
            _ = try await server.signedIn(2)
        }
    }

    @Test func sleepingClosesTheConnectionAndWakingStartsOver() async throws {
        server.state.withLock { $0.isReachable = false }
        try await running { listener in
            #expect(await server.sleeps.release(.seconds(5)))
            #expect(await eventually { server.sleeps.isWaiting(for: .seconds(10)) })
            server.state.withLock { $0.isReachable = true }

            await listener.suspend()
            #expect(await eventually { server.sleeps.isWaiting(for: idle) })
            #expect(server.opens == 2)

            await listener.restart()
            let socket = try await server.signedIn(1)
            await listener.suspend()
            #expect(await eventually { socket.isClosed })
            await listener.restart()
            let next = try await server.signedIn(2)
            next.close()
            #expect(await eventually { server.sleeps.isWaiting(for: .seconds(5)) })
        }
    }

    @Test func withoutAnEndpointItAsksAgainAnHourLater() async throws {
        server.state.withLock { $0.endpoint = nil }
        try await running { _ in
            #expect(await eventually { server.sleeps.isWaiting(for: .seconds(3600)) })
            #expect(server.opens == 0)
            server.state.withLock { $0.endpoint = URL(string: "wss://cloud.example.com/push/ws") }
            #expect(await server.sleeps.release(.seconds(3600)))
            _ = try await server.signedIn(1)
        }
    }

    @Test func stoppingClosesTheConnection() async throws {
        let listener = server.listener()
        let run = Task { await listener.run() }
        let socket = try await server.signedIn(1)
        run.cancel()
        await run.value
        #expect(socket.isClosed)
        #expect(server.events == 0)
    }
}
