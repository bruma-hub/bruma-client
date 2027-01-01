//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import os

/// Asks macOS where it shows an item. It never answers for one in a trashed folder it cannot read, and nothing else may wait for that.
final class ItemLocator: Sendable {
    typealias Lookup = @Sendable (NSFileProviderItemIdentifier) async throws -> URL

    private struct Running {
        let id = UUID()
        let startedAt = ContinuousClock.now
        var waiting: [UUID: CheckedContinuation<URL, any Error>]
        /// The time was over for somebody who waited.
        var isUnanswered = false
    }

    private let limit: Duration
    private let pause: Duration
    private let askMacOS: Lookup
    private let wait: @Sendable (Duration) async -> Void
    private let running = OSAllocatedUnfairLock<[NSFileProviderItemIdentifier: Running]>(initialState: [:])

    /// - Parameters:
    ///   - limit: How long to wait for an answer.
    ///   - pause: How long macOS is not asked again after a request without an answer. It never ends that request, also when the folder was restored since.
    ///   - wait: Ends after the time given to it. It is started once for everybody who waits for an answer.
    init(
        limit: Duration = .seconds(10), pause: Duration = .seconds(600), wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        askMacOS: @escaping Lookup
    ) {
        self.limit = limit
        self.pause = pause
        self.wait = wait
        self.askMacOS = askMacOS
    }

    /// - Throws: The error of macOS, or that the time is over, from which nothing follows about the item.
    func locate(_ identifier: NSFileProviderItemIdentifier) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let caller = UUID()
            let (isPaused, lookup) = running.withLock { running -> (Bool, UUID?) in
                if let current = running[identifier] {
                    guard current.isUnanswered else {
                        running[identifier]?.waiting[caller] = continuation
                        return (false, nil)
                    }
                    guard current.startedAt.duration(to: .now) >= pause else { return (true, nil) }
                }
                let new = Running(waiting: [caller: continuation])
                running[identifier] = new
                return (false, new.id)
            }
            guard !isPaused else { return continuation.resume(throwing: URLError(.timedOut)) }
            if let lookup {
                Task { await run(lookup, for: identifier) }
            }
            Task {
                await wait(limit)
                running.withLock { running -> CheckedContinuation<URL, any Error>? in
                    guard let continuation = running[identifier]?.waiting.removeValue(forKey: caller) else { return nil }
                    running[identifier]?.isUnanswered = true
                    return continuation
                }?.resume(throwing: URLError(.timedOut))
            }
        }
    }

    private func run(_ lookup: UUID, for identifier: NSFileProviderItemIdentifier) async {
        let answer: Result<URL, any Error>
        do {
            answer = try await .success(askMacOS(identifier))
        } catch {
            answer = .failure(error)
        }
        let waiting = running.withLock { running -> [CheckedContinuation<URL, any Error>] in
            guard running[identifier]?.id == lookup else { return [] }
            return running.removeValue(forKey: identifier).map { Array($0.waiting.values) } ?? []
        }
        waiting.forEach { $0.resume(with: answer) }
    }
}
