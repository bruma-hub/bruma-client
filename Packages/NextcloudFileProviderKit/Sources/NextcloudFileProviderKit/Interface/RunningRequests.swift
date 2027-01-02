//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
import NextcloudKit
import os

/// The requests to the server which have not ended. Forgetting an account cancels them and waits for them, a rejected password leaves them waiting for the sign-in.
final class RunningRequests: Sendable {
    private struct Transfer {
        weak var request: Request?
    }

    private struct State {
        var isClosed = false
        var isSignedOut = false
        var signOuts = 0
        var transfers: [Transfer] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let running = DispatchGroup()

    var isSignedOut: Bool { state.withLock { $0.isSignedOut } }

    /// Tells ``outcome(of:sent:)`` which sign-outs came before a request.
    var signOuts: Int { state.withLock { $0.signOuts } }

    /// Until ``open()`` nothing is sent.
    func signOut() {
        state.withLock { state in
            state.isSignedOut = true
            state.signOuts += 1
        }
    }

    /// After a sign-out an answer of the server stands, and a request which was cut off waits for the sign-in instead of counting as canceled. A 403 also waits: without the account nobody can ask whether it is one of the terms, and so it says nothing about permissions.
    func outcome(of error: NKError, sent signOuts: Int) -> NKError {
        guard error != .success, signOuts != self.signOuts else { return error }
        if error == .serverHold || error.errorCode == 403 { return .notSignedIn }
        let statusCodes = 100 ..< 1000
        return statusCodes.contains(error.errorCode) ? error : .cutOffBySignOut
    }

    /// - Returns: `false` while closed or signed out; else ``end()`` has to follow.
    func begin() -> Bool {
        state.withLock { state in
            guard !state.isClosed, !state.isSignedOut else { return false }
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
            state.isSignedOut = false
            return state.transfers
        }
        transfers.forEach { $0.request?.cancel() }
    }

    func open() {
        state.withLock { state in
            state.isClosed = false
            state.isSignedOut = false
        }
    }

    func whenEnded(_ handler: @escaping @Sendable () -> Void) {
        running.notify(queue: .global(), execute: handler)
    }
}

extension NKError {
    /// Nothing was sent or changed, and the account waits for a sign-in.
    static var notSignedIn: NKError { NKError(statusCode: 401, fallbackDescription: "Unauthorized") }

    /// The request was under way, so it may have reached the server.
    static var cutOffBySignOut: NKError { NKError(errorCode: NSURLErrorUserAuthenticationRequired, errorDescription: "Unauthorized") }
}
