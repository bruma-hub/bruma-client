// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Notices changes on the server by the ETag of the top-level folder and has macOS look at them.
public actor ChangeMonitor {
    private let interval: Duration
    // A refused password that is repeated often makes the server slow down every client on this network.
    private static let refusedInterval = Duration.seconds(900)

    private let fetchETag: @Sendable () async throws(ServerError) -> String
    private let signal: @Sendable () async -> Bool
    private let report: @Sendable (ServerError?) async -> Void
    private let sleep: @Sendable (Duration) async -> Void

    private var signalledETag: String?
    private var isRefused = false
    private var lastCheck: Task<Void, Never>?

    /// - Parameters:
    ///   - signal: Tells macOS to look for changes, and returns whether macOS accepted it.
    ///   - report: Receives the result of every check, `nil` for a success. Not called for cancelled ones.
    public init(
        interval: Duration = .seconds(30),
        fetchETag: @escaping @Sendable () async throws(ServerError) -> String,
        signal: @escaping @Sendable () async -> Bool,
        report: @escaping @Sendable (ServerError?) async -> Void,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.interval = interval
        self.fetchETag = fetchETag
        self.signal = signal
        self.report = report
        self.sleep = sleep
    }

    /// Checks until the task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            await checkInTurn(alwaysSignals: false)
            if Task.isCancelled { return }
            await sleep(isRefused ? max(interval, Self.refusedInterval) : interval)
        }
    }

    /// Always signals, except with a refused password.
    public func checkNow() async {
        await checkInTurn(alwaysSignals: true)
    }

    // One at a time, so that an older answer never replaces a newer one.
    private func checkInTurn(alwaysSignals: Bool) async {
        let previous = lastCheck
        let check = Task {
            await previous?.value
            await self.check(alwaysSignals: alwaysSignals)
        }
        lastCheck = check
        await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
    }

    private func check(alwaysSignals: Bool) async {
        let etag: String
        do {
            etag = try await fetchETag()
        } catch {
            guard error != .cancelled, !Task.isCancelled else { return }
            isRefused = error == .unauthorized
            if alwaysSignals, !isRefused, await !signal() { signalledETag = nil }
            await report(error)
            return
        }
        guard !Task.isCancelled else { return }
        isRefused = false
        if alwaysSignals || etag != signalledETag {
            signalledETag = await signal() ? etag : nil
        }
        await report(nil)
    }
}
