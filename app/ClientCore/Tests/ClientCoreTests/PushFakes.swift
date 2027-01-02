// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Synchronization

/// Pauses that end when the test says so.
final class Sleeps: Sendable {
    private struct State {
        var log: [Duration] = []
        var waiting: [Int: (duration: Duration, continuation: CheckedContinuation<Void, Never>)] = [:]
        var cancelled: Set<Int> = []
    }

    private let state = Mutex(State())
    var log: [Duration] { state.withLock { $0.log } }

    func isWaiting(for duration: Duration) -> Bool {
        state.withLock { $0.waiting.values.contains { $0.duration == duration } }
    }

    func sleep(_ duration: Duration) async {
        let id = state.withLock {
            $0.log.append(duration)
            return $0.log.count
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isCancelled = state.withLock {
                    let isCancelled = $0.cancelled.contains(id)
                    if !isCancelled { $0.waiting[id] = (duration, continuation) }
                    return isCancelled
                }
                if isCancelled { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock {
                $0.cancelled.insert(id)
                return $0.waiting.removeValue(forKey: id)
            }
            waiter?.continuation.resume()
        }
    }

    /// Ends the pauses of this length, once there is one. Returns false if none came.
    @discardableResult
    func release(_ duration: Duration) async -> Bool {
        guard await eventually({ self.isWaiting(for: duration) }) else { return false }
        let ended = state.withLock { state in
            let ended = state.waiting.filter { $0.value.duration == duration }
            for id in ended.keys { state.waiting[id] = nil }
            return ended.values.map { $0.continuation }
        }
        ended.forEach { $0.resume() }
        return true
    }
}

/// Waits for a condition that other tasks make true.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0 ..< 1000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}
