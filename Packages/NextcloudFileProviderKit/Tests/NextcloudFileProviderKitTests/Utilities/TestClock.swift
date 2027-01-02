//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import os

/// A time which passes only when a test says so.
final class TestClock: Sendable {
    private struct State {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var step: TimeInterval = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var now: Date {
        state.withLock { state in
            state.now += state.step
            return state.now
        }
    }

    func advance(_ seconds: TimeInterval) { state.withLock { $0.now += seconds } }

    /// From now on this much time passes between two looks at the clock.
    func passOnEveryLook(_ seconds: TimeInterval) { state.withLock { $0.step = seconds } }
}
