//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import GRDB
import os

/// Keeps item sync times from being later than now, also after the system clock was set back.
final class SyncTimeCorrection: Sendable {
    private let database: MetadataDatabase

    /// Where the system announces that its clock was set.
    private let notificationCenter: NotificationCenter

    /// Written once by ``followClock()``, before the manager is shared, and read only by `deinit`.
    private nonisolated(unsafe) var clockChangeObserver: (any NSObjectProtocol)?

    private let lock = OSAllocatedUnfairLock(initialState: UUID())

    init(database: MetadataDatabase, notificationCenter: NotificationCenter) {
        self.database = database
        self.notificationCenter = notificationCenter
    }

    deinit {
        if let clockChangeObserver {
            notificationCenter.removeObserver(clockChangeObserver)
        }
    }

    ///
    /// Identifies the latest run of ``clampFutureSyncTimes()``, which replaces it on every run: when the database opens and whenever the system clock is set.
    ///
    /// A listing which records it at its start and finds another one in effect later may hold children whose stamps now predate that start. A value recorded by another manager, including one in another process, never matches. Stamps which another manager of the same database file sets back leave this value unchanged.
    ///
    var current: UUID {
        lock.withLock { $0 }
    }

    ///
    /// Set every `syncTime` later than now to now.
    ///
    /// Stamps come from the system clock and a write never lowers one. After the clock was set back, a row stamped while it was ahead looks written after every server read until the clock catches up, so each listing in which the server changed that row is discarded as stale. Each row set here is a new revision, so the system may be told about it once more. A new ``current`` tells the listings in progress that the stamps of the children they returned may now predate their start.
    ///
    func clampFutureSyncTimes() {
        // Replaced first, so a write which finds the previous one ran before any stamp was set back.
        lock.withLock { $0 = UUID() }
        let now = Date()
        let clamped = database.write("Could not set item sync times from the future to the current time.", durability: .relaxed) { db in
            try ItemMetadataRecord
                .filter(ItemMetadataRecord.syncedAfter(now))
                .updateAll(db, ItemMetadataRecord.Columns.syncTime.set(to: now.timeIntervalSinceReferenceDate))
        }

        if let clamped, clamped > 0 {
            database.logger.info("Set item sync times from the future to the current time.", [.name: "\(clamped) item(s)", .syncTime: now])
        }
    }

    func followClock() {
        clockChangeObserver = notificationCenter.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: nil) { [weak self] _ in
            self?.clampFutureSyncTimes()
        }
    }
}
