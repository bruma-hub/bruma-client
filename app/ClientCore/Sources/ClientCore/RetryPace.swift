// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

/// Decides at each check whether failing items are retried: less and less often while the same ones fail.
public struct RetryPace: Sendable {
    // 15 minutes with a check every 30 seconds.
    private static let longestWait = 30

    private var known: Set<String> = []
    private var wait = 1
    private var remaining = 0
    private var quietChecks = 0

    public init() {}

    public mutating func isDue(for failing: Set<String>) -> Bool {
        remaining = max(0, remaining - 1)
        if failing.isEmpty {
            // An item that is being retried is not failing for a moment.
            quietChecks += 1
            if quietChecks > wait { self = RetryPace() }
            return false
        }
        quietChecks = 0
        if !failing.isSubset(of: known) {
            known.formUnion(failing)
            wait = 1
            remaining = 0
        }
        guard remaining == 0 else { return false }
        remaining = wait
        wait = min(wait * 2, Self.longestWait)
        return true
    }
}
