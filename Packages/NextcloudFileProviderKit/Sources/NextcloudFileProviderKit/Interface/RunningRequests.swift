//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
import os

/// The requests to the server which have not ended. Forgetting an account cancels them and waits for them.
final class RunningRequests: Sendable {
    private struct Transfer {
        weak var request: Request?
    }

    private struct State {
        var isClosed = false
        var transfers: [Transfer] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let running = DispatchGroup()

    /// - Returns: `false` while closed; else ``end()`` has to follow.
    func begin() -> Bool {
        state.withLock { state in
            guard !state.isClosed else { return false }
            running.enter()
            return true
        }
    }

    func end() { running.leave() }

    /// Takes a transfer, which can be made only after ``close()`` was called.
    func follow(_ request: Request) {
        let isClosed = state.withLock { state in
            state.transfers.removeAll { $0.request == nil }
            state.transfers.append(Transfer(request: request))
            return state.isClosed
        }
        if isClosed { request.cancel() }
    }

    func close() {
        let transfers = state.withLock { state in
            state.isClosed = true
            return state.transfers
        }
        transfers.forEach { $0.request?.cancel() }
    }

    func open() { state.withLock { $0.isClosed = false } }

    func whenEnded(_ handler: @escaping @Sendable () -> Void) {
        running.notify(queue: .global(), execute: handler)
    }
}
