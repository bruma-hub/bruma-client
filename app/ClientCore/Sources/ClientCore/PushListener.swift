// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A connection to the server's push messages.
public protocol PushSocket: Sendable {
    func send(_ text: String) async throws(ServerError)
    func receive() async throws(ServerError) -> String
    func ping() async throws(ServerError)
    /// Also ends what waits in `receive` and `ping`.
    func close()
}

/// Keeps one connection to the server's push messages and says when to look for changes. It logs nothing.
public actor PushListener {
    private static let firstBackoff = 5
    private static let longestBackoff = 900
    private static let pingInterval = Duration.seconds(30)
    private static let endpointInterval = Duration.seconds(3600)
    private static let idleInterval = Duration.seconds(86400)
    // A refused password that is repeated often makes the server slow down every client on this network.
    private static let refusalLimit = 3

    /// Whether the server accepted the sign-in on a connection that is still open.
    public private(set) var isConnected = false

    private let endpoint: @Sendable () async throws(ServerError) -> URL?
    private let open: @Sendable (URL) async throws(ServerError) -> any PushSocket
    private let credentials: @Sendable () async -> (login: String, password: String)?
    private let onEvent: @Sendable () async -> Void
    private let sleep: @Sendable (Duration) async -> Void
    private let jitter: @Sendable () -> Double

    private var backoff = firstBackoff
    private var mustBackOff = false
    private var isRefused = false
    private var refusals = 0
    private var serverPause: Duration?
    private var isWaitingForServer = false
    private var isSuspended = false
    /// The wait or the connection of the moment. Cancelled to start over.
    private var step: Task<Void, Never>?

    /// - Parameters:
    ///   - endpoint: Where to connect, `nil` if the server has no push that may be used.
    ///   - onEvent: Something may have changed on the server.
    ///   - jitter: A factor for each wait, so that many clients do not come back at once.
    public init(
        endpoint: @escaping @Sendable () async throws(ServerError) -> URL?,
        open: @escaping @Sendable (URL) async throws(ServerError) -> any PushSocket,
        credentials: @escaping @Sendable () async -> (login: String, password: String)?,
        onEvent: @escaping @Sendable () async -> Void,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0, tolerance: $0 / 10) },
        jitter: @escaping @Sendable () -> Double = { .random(in: 0.5 ... 1.5) }
    ) {
        self.endpoint = endpoint
        self.open = open
        self.credentials = credentials
        self.onEvent = onEvent
        self.sleep = sleep
        self.jitter = jitter
    }

    /// Listens until the task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            let step = Task { await self.advance() }
            self.step = step
            await withTaskCancellationHandler { await step.value } onCancel: { step.cancel() }
        }
        isConnected = false
    }

    /// A check with the same password succeeded.
    public func serverAccepted() {
        guard isRefused, refusals < Self.refusalLimit else { return }
        isRefused = false
        mustBackOff = false
        startOver()
    }

    /// The server limits attempts.
    public func pause(for duration: Duration) {
        serverPause = duration
        isConnected = false
        step?.cancel()
    }

    /// Closes the connection until `restart`, for a Mac that goes to sleep.
    public func suspend() {
        isSuspended = true
        isConnected = false
        startOver()
    }

    /// Connects without waiting, unless the server limits attempts or refused the password.
    public func restart() {
        isSuspended = false
        isConnected = false
        mustBackOff = false
        backoff = Self.firstBackoff
        startOver()
    }

    // A wait the server asked for is not cut short.
    private func startOver() {
        if !isWaitingForServer { step?.cancel() }
    }

    private func advance() async {
        if Task.isCancelled { return }
        if let pause = serverPause {
            isWaitingForServer = true
            await sleep(pause)
            isWaitingForServer = false
            // Cancelled means that a newer wait replaces this one.
            if !Task.isCancelled { serverPause = nil }
        } else if isSuspended || isRefused {
            // Until something cancels this step.
            await sleep(Self.idleInterval)
        } else if mustBackOff {
            let wait = Duration.seconds(Double(backoff) * jitter())
            backoff = min(backoff * 2, Self.longestBackoff)
            await sleep(wait)
            mustBackOff = false
        } else {
            await connect()
        }
    }

    private func connect() async {
        do throws(ServerError) {
            guard let url = try await endpoint() else {
                if !Task.isCancelled { await sleep(Self.endpointInterval) }
                return
            }
            guard !Task.isCancelled else { return }
            guard let user = await credentials() else {
                mustBackOff = true
                return
            }
            guard !Task.isCancelled else { return }
            let socket = try await open(url)
            await listen(to: socket, login: user.login, password: user.password)
        } catch {
            if !Task.isCancelled { failed(error) }
        }
    }

    private func listen(to socket: any PushSocket, login: String, password: String) async {
        let keepingAlive = Task { await self.keepAlive(socket) }
        defer {
            keepingAlive.cancel()
            socket.close()
        }
        await withTaskCancellationHandler {
            await self.receive(from: socket, login: login, password: password)
        } onCancel: {
            socket.close()
        }
        let wasConnected = isConnected
        isConnected = false
        // So that a server which is gone is noticed now and not at the next check.
        if wasConnected, !isRefused, !Task.isCancelled { await onEvent() }
    }

    /// Returns when the connection is of no more use.
    private func receive(from socket: any PushSocket, login: String, password: String) async {
        do throws(ServerError) {
            guard !Task.isCancelled else { return }
            try await socket.send(login)
            try await socket.send(password)
            while true {
                let message = try await socket.receive()
                guard !Task.isCancelled else { return }
                switch message {
                    case "err: Invalid credentials":
                        refuse()
                        return
                    case "authenticated":
                        isConnected = true
                        refusals = 0
                    case "notify_file", "notify_notification": break
                    default:
                        guard message.hasPrefix("notify_file_id ") else { continue }
                }
                await onEvent()
            }
        } catch {
            if !Task.isCancelled { failed(error) }
        }
    }

    private func keepAlive(_ socket: any PushSocket) async {
        while !Task.isCancelled {
            await sleep(Self.pingInterval)
            guard !Task.isCancelled else { return }
            // A server that has not confirmed the sign-in by now is not going to.
            guard isConnected else {
                socket.close()
                return
            }
            let limit = Task { [sleep] in
                await sleep(Self.pingInterval)
                if !Task.isCancelled { socket.close() }
            }
            defer { limit.cancel() }
            do throws(ServerError) {
                try await socket.ping()
            } catch {
                socket.close()
                return
            }
            // A server that closes right after the sign-in must not be asked again every few seconds.
            if !Task.isCancelled, isConnected { backoff = Self.firstBackoff }
        }
    }

    // Every end of a connection or of a try is followed by a wait.
    private func failed(_ error: ServerError) {
        mustBackOff = true
        if let pause = error.throttlePause {
            serverPause = pause
        } else if error == .unauthorized {
            refuse()
        }
    }

    private func refuse() {
        isRefused = true
        refusals += 1
    }
}
