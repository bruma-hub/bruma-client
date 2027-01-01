//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import os

///
/// Sends the lock requests for one document one after another.
///
/// macOS offers and deletes the lock files of a document at the same time. The server gives a file two locks when two LOCKs meet, and an UNLOCK removes only one of them. An UNLOCK that arrives after a new LOCK releases that one.
///
final class LockRequestTurns: Sendable {
    /// Who waits for each document that has a request on its way.
    private let waiting = OSAllocatedUnfairLock(initialState: [String: [CheckedContinuation<Void, Never>]]())

    /// Every call needs one of ``end(_:)``.
    func begin(_ document: String) async {
        await withCheckedContinuation { continuation in
            let isFree = waiting.withLock { waiting in
                guard waiting[document] == nil else {
                    waiting[document]?.append(continuation)
                    return false
                }
                waiting[document] = []
                return true
            }
            if isFree {
                continuation.resume()
            }
        }
    }

    func end(_ document: String) {
        let next: CheckedContinuation<Void, Never>? = waiting.withLock { waiting in
            guard waiting[document]?.isEmpty == false else {
                waiting[document] = nil
                return nil
            }
            return waiting[document]?.removeFirst()
        }
        next?.resume()
    }
}
