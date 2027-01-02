// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

/// Runs the check for new shares when something changed, but not more than once a minute.
public actor ShareWatcher {
    private static let interval = Duration.seconds(60)

    private let check: @Sendable () async -> Void
    private let sleep: @Sendable (Duration) async -> Void
    private var isDue = false
    private var checks: Task<Void, Never>?

    public init(
        check: @escaping @Sendable () async -> Void,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.check = check
        self.sleep = sleep
    }

    /// Checks at once, or after the minute since the last check, once for all calls until then.
    public func changed() {
        isDue = true
        guard checks == nil else { return }
        checks = Task {
            while isDue {
                isDue = false
                await check()
                await sleep(Self.interval)
            }
            checks = nil
        }
    }
}
