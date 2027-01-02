//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation

/// Hands every request to another enumerator and records how it ended, see ``FailureLog``.
final class FailureRecordingEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private let base: any NSFileProviderEnumerator
    private let record: @Sendable ((any Error)?) -> Void

    init(_ base: any NSFileProviderEnumerator, record: @escaping @Sendable ((any Error)?) -> Void) {
        self.base = base
        self.record = record
    }

    func enumerateItems(for observer: any NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        base.enumerateItems(for: ItemObserver(observer, record: record), startingAt: page)
    }

    func enumerateChanges(for observer: any NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        base.enumerateChanges?(for: ChangeObserver(observer, record: record), from: anchor)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        nonisolated(unsafe) let completionHandler = completionHandler
        base.currentSyncAnchor? { completionHandler($0) }
    }

    func invalidate() {
        base.invalidate()
    }

    private final class ItemObserver: NSObject, NSFileProviderEnumerationObserver {
        private let base: any NSFileProviderEnumerationObserver
        private let record: @Sendable ((any Error)?) -> Void

        init(_ base: any NSFileProviderEnumerationObserver, record: @escaping @Sendable ((any Error)?) -> Void) {
            self.base = base
            self.record = record
        }

        /// Zero means that the system suggests none.
        var suggestedPageSize: Int {
            base.suggestedPageSize ?? 0
        }

        func didEnumerate(_ updatedItems: [any NSFileProviderItemProtocol]) {
            base.didEnumerate(updatedItems)
        }

        func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
            if nextPage == nil {
                record(nil)
            }
            base.finishEnumerating(upTo: nextPage)
        }

        func finishEnumeratingWithError(_ error: any Error) {
            record(error)
            base.finishEnumeratingWithError(PausedRead.forSystem(error))
        }
    }

    private final class ChangeObserver: NSObject, NSFileProviderChangeObserver {
        private let base: any NSFileProviderChangeObserver
        private let record: @Sendable ((any Error)?) -> Void

        init(_ base: any NSFileProviderChangeObserver, record: @escaping @Sendable ((any Error)?) -> Void) {
            self.base = base
            self.record = record
        }

        /// Zero means that the system suggests none.
        var suggestedBatchSize: Int {
            base.suggestedBatchSize ?? 0
        }

        func didUpdate(_ updatedItems: [any NSFileProviderItemProtocol]) {
            base.didUpdate(updatedItems)
        }

        func didDeleteItems(withIdentifiers deletedItemIdentifiers: [NSFileProviderItemIdentifier]) {
            base.didDeleteItems(withIdentifiers: deletedItemIdentifiers)
        }

        func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
            if !moreComing {
                record(nil)
            }
            base.finishEnumeratingChanges(upTo: anchor, moreComing: moreComing)
        }

        func finishEnumeratingWithError(_ error: any Error) {
            record(error)
            base.finishEnumeratingWithError(PausedRead.forSystem(error))
        }
    }
}
