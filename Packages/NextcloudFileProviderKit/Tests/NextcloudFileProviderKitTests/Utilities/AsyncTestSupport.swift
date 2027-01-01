// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

// Only a guard against hangs: all tests run at once, so on a small or busy Mac one can wait for most of the run.
let asyncTestTimeout: Duration = .seconds(300)
let asyncTestTimeoutSeconds = TimeInterval(asyncTestTimeout.components.seconds)
let progressCancellationTimeout = asyncTestTimeout

/// For what nothing signals. Returns false if the condition still does not hold when only a hang can be the reason.
func waitForCondition(isolation _: isolated (any Actor)? = #isolation, _ condition: () throws -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + asyncTestTimeout
    while try !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    return try condition()
}

/// Returns false if cancellation never reaches the operation before the test timeout.
func waitForCancellation(timeout: Duration = asyncTestTimeout) async -> Bool {
    do {
        try await Task.sleep(for: timeout)
        return false
    } catch {
        return Task.isCancelled
    }
}

/// Observe completion of a task whose cancellation is driven by the test subject.
func observedNetworkTask(in session: URLSession, url: URL) -> (task: URLSessionTask, completion: AsyncStream<Int>) {
    let (completion, continuation) = AsyncStream<Int>.makeStream()
    let task = session.dataTask(with: url) { _, _, error in
        continuation.yield((error as NSError?)?.code ?? 0)
        continuation.finish()
    }
    return (task, completion)
}

/// Bounds a stream wait; cancelling its iterator releases the losing task.
func nextTestValue<Value: Sendable>(
    from stream: AsyncStream<Value>,
    timeout: Duration = asyncTestTimeout
) async throws -> Value? {
    try Task.checkCancellation()
    let value = try await withThrowingTaskGroup(of: Value?.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else {
            throw CancellationError()
        }
        return value
    }
    try Task.checkCancellation()
    return value
}

/// Bounds waiting for a task even when it ignores cancellation.
/// A separate waiter keeps `task.value` out of the timeout's task group.
func testTaskValue<Value: Sendable>(
    of task: Task<Value, Never>,
    timeout: Duration = asyncTestTimeout
) async throws -> Value {
    let (results, continuation) = AsyncStream<Value>.makeStream()
    let waiter = Task {
        let value = await task.value
        continuation.yield(value)
        continuation.finish()
    }
    defer {
        waiter.cancel()
        continuation.finish()
    }
    do {
        guard let value = try await nextTestValue(from: results, timeout: timeout) else {
            throw CancellationError()
        }
        return value
    } catch {
        task.cancel()
        throw error
    }
}
