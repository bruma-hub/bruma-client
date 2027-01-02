// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

enum SystemSleep: Sendable { case willSleep, didWake }

extension SystemSleep {
    /// This Mac going to sleep and waking up, from the call on.
    @MainActor static func changes() -> AsyncStream<SystemSleep> {
        AsyncStream { continuation in
            let center = NSWorkspace.shared.notificationCenter
            let named: [(Notification.Name, SystemSleep)] = [
                (NSWorkspace.willSleepNotification, .willSleep), (NSWorkspace.didWakeNotification, .didWake),
            ]
            nonisolated(unsafe) let observers = named.map { name, change in
                center.addObserver(forName: name, object: nil, queue: nil) { _ in continuation.yield(change) }
            }
            continuation.onTermination = { _ in observers.forEach { center.removeObserver($0) } }
        }
    }
}
