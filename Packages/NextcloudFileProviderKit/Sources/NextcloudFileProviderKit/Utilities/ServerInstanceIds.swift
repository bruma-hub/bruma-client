//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

/// Remembers each server's instance ID, which ends every item identifier the server builds.
///
/// All callers for an account share one request, so asking for many unknown items costs one, however many ask at once.
actor ServerInstanceIds {
    static let shared = ServerInstanceIds()

    private var known: [String: (instanceId: String, readAt: Date)] = [:]
    private var reads: [String: Task<Result<String, NKError>, Never>] = [:]
    private var searchLimiters: [String: ScanReadLimiter] = [:]

    /// Bounds the searches for unknown items. Each account has its own, so a server which stops answering does not hold up the others.
    func searchLimiter(forAccount account: String) -> ScanReadLimiter {
        let limiter = searchLimiters[account] ?? ScanReadLimiter()
        searchLimiters[account] = limiter
        return limiter
    }

    /// - Parameter read: Asks the server. It goes on when a caller is cancelled, because others can wait for it.
    func instanceId(
        forAccount account: String,
        read: @Sendable @escaping () async -> Result<String, NKError>
    ) async -> Result<String, NKError> {
        if let known = known[account], Date().timeIntervalSince(known.readAt) < CapabilitiesFetchInterval {
            return .success(known.instanceId)
        }
        let task = reads[account] ?? Task {
            let result = await read()
            finish(result, forAccount: account)
            return result
        }
        reads[account] = task

        // Waiting for the task itself would outlast a cancellation.
        let (results, continuation) = AsyncStream<Result<String, NKError>>.makeStream()
        Task {
            await continuation.yield(task.value)
            continuation.finish()
        }
        for await result in results {
            return result
        }
        return .failure(.cancelled)
    }

    private func finish(_ result: Result<String, NKError>, forAccount account: String) {
        reads[account] = nil
        if case let .success(instanceId) = result {
            known[account] = (instanceId, Date())
        }
    }
}
