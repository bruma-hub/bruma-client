//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import os

///
/// Asks for a search for changes when the next lock of somebody else ends by itself, because the server may not announce it.
///
/// It lives with the domain. After a restart of the extension the next search plans it again.
///
final class LockEndSignal: Sendable {
    private let state = OSAllocatedUnfairLock<(planned: Task<Void, Never>?, isStopped: Bool)>(initialState: (nil, false))
    private let clock = OSAllocatedUnfairLock<@Sendable () -> Date>(initialState: { Date() })

    /// What decides which locks have ended. Tests hold it, so that a slow machine does not end a lock early.
    var now: @Sendable () -> Date {
        get { clock.withLock { $0 } }
        set { clock.withLock { $0 = newValue } }
    }

    func plan(at end: Date?, notifier: (any ChangeNotificationInterface)?) {
        let signal = end.map { end in
            Task {
                try? await Task.sleep(for: .seconds(end.timeIntervalSinceNow))
                guard !Task.isCancelled else { return }
                notifier?.notifyChange()
            }
        }
        state.withLock { state in
            state.planned?.cancel()
            state.planned = signal
            if state.isStopped {
                signal?.cancel()
            }
        }
    }

    /// For the end of the extension. A search that is still running plans nothing any more.
    func stop() {
        state.withLock { state in
            state.isStopped = true
            state.planned?.cancel()
        }
    }
}
