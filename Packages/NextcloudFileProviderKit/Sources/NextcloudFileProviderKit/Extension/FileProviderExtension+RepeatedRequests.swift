//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import os

/// Has macOS send a change again which it was told to repeat, because it can wait long before it does so by itself.
final class RepeatedRequests: Sendable {
    static let delays: [Duration] = [.seconds(5), .seconds(15), .seconds(30)]

    private let tasks = OSAllocatedUnfairLock(initialState: [NSFileProviderItemIdentifier: Task<Void, Never>]())

    /// Runs `repeats`, once until the item's change has another answer.
    func start(of identifier: NSFileProviderItemIdentifier, _ repeats: @escaping @Sendable () async -> Void) {
        tasks.withLock { tasks in
            if tasks[identifier] == nil { tasks[identifier] = Task { await repeats() } }
        }
    }

    func end(of identifier: NSFileProviderItemIdentifier) {
        tasks.withLock { $0.removeValue(forKey: identifier) }?.cancel()
    }

    func endAll() {
        let all = tasks.withLock { tasks in
            defer { tasks = [:] }
            return tasks
        }
        all.values.forEach { $0.cancel() }
    }
}

extension FileProviderExtension {
    /// A few requests, spread over a minute, and then it is left to macOS.
    func noteChangeAnswer(_ error: (any Error)?, of identifier: NSFileProviderItemIdentifier) {
        // With an underlying error, the change waits for something else than its repetition.
        guard (error as? CocoaError)?.code == .fileWriteUnknown, (error as NSError?)?.userInfo[NSUnderlyingErrorKey] == nil else {
            repeatedRequests.end(of: identifier)
            return
        }
        let (request, wait, logger) = (requestRepeat, waitBeforeRepeat, logger)
        repeatedRequests.start(of: identifier) {
            for delay in RepeatedRequests.delays {
                guard (try? await wait(delay)) != nil, !Task.isCancelled else { return }
                do {
                    try await request(identifier)
                } catch {
                    logger.info("A change which was to be repeated was not taken.", [.item: identifier, .error: error])
                }
            }
        }
    }
}
