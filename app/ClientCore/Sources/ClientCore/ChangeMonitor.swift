// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Notices changes on the server by the ETag of the top-level folder and has macOS look at them.
public actor ChangeMonitor {
    private let interval: Duration
    // A refused password that is repeated often makes the server slow down every client on this network.
    private static let refusedInterval = Duration.seconds(900)
    private static let pushedPause = Duration.seconds(5)
    // Push can miss a change, and a refused password or an ordered wipe must be noticed soon.
    private static let quietTicksPerRequest = 10

    private enum Cause { case tick, asked, pushed }

    private let fetchETag: @Sendable () async throws(ServerError) -> String
    private let signal: @Sendable () async -> Bool
    private let report: @Sendable (ServerError?, _ isScheduled: Bool) async -> Void
    private let sleep: @Sendable (Duration) async -> Void
    private let needsRequest: @Sendable () async -> Bool

    private var signalledETag: String?
    private var isRefused = false
    private var isForbidden = false
    /// An answer asked to be left alone, and the pause for it has not begun.
    private var isPauseDue = false
    private var throttlePause: Duration?
    private var lastCheck: Task<Void, Never>?
    private var nap: Task<Void, Never>?
    private var isLastAnswerGood = false
    private var quietTicks = 0
    private var isPoked = false
    private var pushedChecks: Task<Void, Never>?

    /// - Parameters:
    ///   - signal: Tells macOS to look for changes, and returns whether macOS accepted it.
    ///   - report: Receives the result of every check, `nil` for a success, and whether the check was not
    ///     one that `poke` asked for. Not called for cancelled ones.
    ///   - needsRequest: `false` while the server would say when something changes and nothing waits. A scheduled
    ///     check then asks it only every tenth time.
    public init(
        interval: Duration = .seconds(30),
        fetchETag: @escaping @Sendable () async throws(ServerError) -> String,
        signal: @escaping @Sendable () async -> Bool,
        report: @escaping @Sendable (ServerError?, _ isScheduled: Bool) async -> Void,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        needsRequest: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.interval = interval
        self.fetchETag = fetchETag
        self.signal = signal
        self.report = report
        self.sleep = sleep
        self.needsRequest = needsRequest
    }

    /// Checks until the task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            await checkInTurn(.tick)
            if Task.isCancelled { break }
            // Such an answer to another check starts the pause over, from that answer on.
            repeat {
                isPauseDue = false
                let pause = max(interval, throttlePause ?? (isRefused ? Self.refusedInterval : .zero))
                let nap = Task { [sleep] in await sleep(pause) }
                self.nap = nap
                await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
            } while isPauseDue && !Task.isCancelled
        }
        pushedChecks?.cancel()
    }

    /// Always signals, except with a refused password or a server that limits attempts.
    public func checkNow() async {
        await checkInTurn(.asked)
    }

    /// Asks soon, as the server said that something changed. Calls in quick succession become one check, and none is
    /// made with a refused password or access, or a server that limits attempts.
    public func poke() {
        isPoked = true
        guard pushedChecks == nil else { return }
        pushedChecks = Task {
            while isPoked, !Task.isCancelled {
                isPoked = false
                await checkInTurn(.pushed)
                await sleep(Self.pushedPause)
            }
            pushedChecks = nil
        }
    }

    /// Another request was told to wait, and no check is made before that time is over either.
    public func serverLimits(_ error: ServerError) async {
        guard let pause = error.throttlePause else { return }
        throttlePause = pause
        isPauseDue = true
        nap?.cancel()
        await report(error, false)
    }

    // One at a time, so that an older answer never replaces a newer one.
    private func checkInTurn(_ cause: Cause) async {
        let previous = lastCheck
        let check = Task {
            await previous?.value
            await self.check(cause)
        }
        lastCheck = check
        await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
    }

    private func check(_ cause: Cause) async {
        if cause == .pushed, isRefused || isForbidden || throttlePause != nil { return }
        // It was waiting for its turn while another check was told to leave the server alone.
        if cause == .tick, isPauseDue { return }
        if cause == .tick, isLastAnswerGood, signalledETag != nil, quietTicks + 1 < Self.quietTicksPerRequest,
           await !needsRequest() {
            guard !Task.isCancelled else { return }
            quietTicks += 1
            await report(nil, true)
            return
        }
        quietTicks = 0
        isLastAnswerGood = false
        let etag: String
        do {
            etag = try await fetchETag()
        } catch {
            guard error != .cancelled, !Task.isCancelled else { return }
            isRefused = error == .unauthorized
            isForbidden = error == .unexpectedResponse(403)
            throttlePause = error.throttlePause ?? error.holdPause
            if isRefused || throttlePause != nil {
                isPauseDue = true
                nap?.cancel()
            }
            if cause == .asked, !isRefused, throttlePause == nil, await !signal() { signalledETag = nil }
            await report(error, cause != .pushed)
            return
        }
        guard !Task.isCancelled else { return }
        isLastAnswerGood = true
        isRefused = false
        isForbidden = false
        isPauseDue = false
        // The server answers again, so the wait for its limit ends early.
        if throttlePause != nil { nap?.cancel() }
        throttlePause = nil
        if cause == .asked || etag != signalledETag {
            signalledETag = await signal() ? etag : nil
        }
        await report(nil, cause != .pushed)
    }
}
