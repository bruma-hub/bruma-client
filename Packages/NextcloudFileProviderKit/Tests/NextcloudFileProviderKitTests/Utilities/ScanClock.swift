// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-2.0-or-later

@testable import NextcloudFileProviderKit
import os

/// Time for a listing budget, which passes only when a test says so.
final class ScanClock: Sendable {
    private let instant = OSAllocatedUnfairLock(initialState: ContinuousClock.now)

    var now: ContinuousClock.Instant {
        instant.withLock { $0 }
    }

    func advance(by duration: Duration) {
        instant.withLock { $0 += duration }
    }
}

extension WorkingSetScanLimits {
    /// For passes which must list everything, however slow the machine is.
    static let untimed = WorkingSetScanLimits(listingBudget: .seconds(3600), resumeDelay: Self.default.resumeDelay)

    func timed(by clock: ScanClock) -> WorkingSetScanLimits {
        var limits = self
        limits.now = { clock.now }
        return limits
    }
}
