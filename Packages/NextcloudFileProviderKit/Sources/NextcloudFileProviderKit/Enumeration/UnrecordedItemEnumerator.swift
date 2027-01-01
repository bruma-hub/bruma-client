//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

/// Enumerates an item the metadata database does not know. The server is asked for the item first, which the system does not allow while it requests an enumerator.
final class UnrecordedItemEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    /// Records the item if the server has it, and returns the enumerator for it.
    private let makeEnumerator: @Sendable () async throws -> Enumerator
    private let anchor: NSFileProviderSyncAnchor
    private let lock = NSLock()
    private var enumerator: Enumerator?
    private var isInvalidated = false

    init(storeIdentity: String, makeEnumerator: @escaping @Sendable () async throws -> Enumerator) {
        self.makeEnumerator = makeEnumerator
        anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: storeIdentity)
    }

    private func recordedEnumerator() async throws -> Enumerator {
        if let enumerator = lock.withLock({ enumerator }) {
            return enumerator
        }
        let created = try await makeEnumerator()
        return lock.withLock {
            let current = enumerator ?? created
            enumerator = current
            if isInvalidated {
                current.invalidate()
            }
            return current
        }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        Task {
            do {
                try await recordedEnumerator().enumerateItems(for: observer, startingAt: page)
            } catch {
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        Task {
            do {
                try await recordedEnumerator().enumerateChanges(for: observer, from: anchor)
            } catch {
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(anchor)
    }

    func invalidate() {
        lock.withLock {
            isInvalidated = true
            enumerator?.invalidate()
        }
    }
}
