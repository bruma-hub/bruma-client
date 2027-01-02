// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Network
import Synchronization
import Testing

/// A server on this Mac which keeps what it receives, and answers a request with the given text or hangs up.
private final class LoopbackListener: Sendable {
    private let listener: NWListener
    private let answer: String?
    private let state = Mutex((connections: 0, received: Data()))
    private let ends = AsyncStream.makeStream(of: Void.self)
    var connections: Int { state.withLock { $0.connections } }
    var received: String { String(decoding: state.withLock { $0.received }, as: UTF8.self) }

    init(answer: String?) throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        self.answer = answer
    }

    func start() async throws -> UInt16 {
        let (ports, port) = AsyncStream.makeStream(of: UInt16.self)
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
                case .ready:
                    if let number = listener?.port?.rawValue { port.yield(number) }
                    port.finish()
                case .failed, .cancelled: port.finish()
                default: break
            }
        }
        listener.newConnectionHandler = { connection in
            self.state.withLock { $0.connections += 1 }
            connection.start(queue: .global())
            if self.answer == nil { connection.cancel() } else { self.read(connection, isAnswered: false) }
        }
        listener.start(queue: .global())
        for await number in ports { return number }
        throw CocoaError(.featureUnsupported)
    }

    /// Returns once the client has closed its connection.
    func clientClosed() async {
        for await _ in ends.stream { return }
    }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection, isAnswered: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            let isRequestComplete = self.state.withLock {
                $0.received.append(data ?? Data())
                return $0.received.range(of: Data("\r\n\r\n".utf8)) != nil
            }
            if !isAnswered, isRequestComplete, let answer = self.answer {
                connection.send(content: Data(answer.utf8), contentContext: .finalMessage, completion: .idempotent)
            }
            if isComplete || error != nil {
                connection.cancel()
                self.ends.continuation.yield()
            } else {
                self.read(connection, isAnswered: isAnswered || isRequestComplete)
            }
        }
    }
}

/// The real socket, against servers on this Mac.
@Suite(.timeLimit(.minutes(1)))
struct PushSocketTests {
    private static func answer(_ status: String, _ header: String) -> String {
        "HTTP/1.1 \(status)\r\n\(header)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }

    /// Signs in as the listener of push does.
    private func signIn(at port: UInt16) async throws(ServerError) {
        let socket = URLSessionPushSocket(url: URL(string: "ws://127.0.0.1:\(port)/push/ws")!, userAgent: "Tests")
        defer { socket.close() }
        try await socket.send("ana")
        try await socket.send("app-secret")
        _ = try await socket.receive()
    }

    @Test func aRedirectIsNotFollowedAndGetsNoPassword() async throws {
        let elsewhere = try LoopbackListener(answer: nil)
        defer { elsewhere.stop() }
        let other = try await elsewhere.start()
        let server = try LoopbackListener(
            answer: Self.answer("302 Found", "Location: http://127.0.0.1:\(other)/push/ws")
        )
        defer { server.stop() }
        let port = try await server.start()

        await #expect(throws: ServerError.unreachable) { try await signIn(at: port) }
        await server.clientClosed()

        #expect(elsewhere.connections == 0)
        #expect(server.connections == 1)
        // The request to switch protocols and nothing after it: messages are only sent once the server agreed.
        #expect(server.received.hasPrefix("GET /push/ws HTTP/1.1\r\n"))
        #expect(server.received.components(separatedBy: "\r\n\r\n").dropFirst() == [""])
        #expect(!server.received.contains("Authorization") && !server.received.contains("app-secret"))
    }

    @Test func aLimitAtTheUpgradeIsHeard() async throws {
        let server = try LoopbackListener(answer: Self.answer("429 Too Many Requests", "Retry-After: 120"))
        defer { server.stop() }
        let port = try await server.start()

        await #expect(throws: ServerError.throttled(retryAfter: .seconds(120))) { try await signIn(at: port) }
    }
}
