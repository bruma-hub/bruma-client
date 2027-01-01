//  SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import os

/// Asks macOS to download the kept files which are missing, and again for those it does not know yet.
final class KeptDownloadRequests: Sendable {
    private struct Refusal {
        var count = 0
        var notBefore = Date.distantPast
    }

    private struct State {
        var wantsAll = false
        /// The items macOS answered it does not know.
        var refusals = [String: Refusal]()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func askForAll() {
        state.withLock { $0.wantsAll = true }
    }

    /// - Parameters:
    ///   - listed: Whether folders were listed since the last run. Then everything is asked for at once.
    ///   - tell: Has macOS ask for changes. It refuses items it has not heard of.
    ///   - missing: Read only when there is something to ask for.
    func run(listed: Bool, at date: Date = Date(), tell: () -> Void, missing: () -> [String], download: (String) async throws -> Void) async {
        let (wantsAll, due) = state.withLock { state in
            let due = Set(state.refusals.filter { $0.value.notBefore <= date }.keys)
            defer { state.wantsAll = false }
            return (state.wantsAll, due)
        }
        guard listed || wantsAll || !due.isEmpty else { return }
        if listed || !due.isEmpty { tell() }
        let all = missing()
        // What is no longer missing needs no memory.
        state.withLock { state in
            let missing = Set(all)
            state.refusals = state.refusals.filter { missing.contains($0.key) }
        }
        for identifier in listed || wantsAll ? all : all.filter(due.contains) {
            do {
                try await download(identifier)
                state.withLock { $0.refusals[identifier] = nil }
            } catch NSFileProviderError.noSuchItem {
                // Further apart each time, and never given up.
                state.withLock { state in
                    var refusal = state.refusals[identifier] ?? Refusal()
                    refusal.notBefore = date.addingTimeInterval(min(30 * pow(2, Double(min(refusal.count, 10))), 900))
                    refusal.count += 1
                    state.refusals[identifier] = refusal
                }
            } catch {
                state.withLock { $0.refusals[identifier] = nil }
            }
        }
    }
}
