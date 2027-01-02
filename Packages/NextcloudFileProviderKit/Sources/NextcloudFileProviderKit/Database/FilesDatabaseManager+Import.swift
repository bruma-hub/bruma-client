//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import os

extension FilesDatabaseManager {
    /// How far remote changes were read, or `nil` when that cannot be read.
    var remoteChanges: StoreIdentityRecord.RemoteChanges? {
        database.read("Could not read how far remote changes were read.") { try StoreIdentityRecord.fetchOne($0) }?
            .flatMap { StoreIdentityRecord.RemoteChanges(rawValue: $0.remoteChanges) }
    }

    static let backingStoreLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "BackingStore")

    /// Readable in the unified log without private data: the first bytes of an identity name no user or file.
    static func comparison(of recorded: Data?, with current: Data, state: StoreIdentityRecord.RemoteChanges?) -> String {
        func shortened(_ identity: Data) -> String { identity.prefix(4).map { String(format: "%02x", $0) }.joined() }
        return "Backing store recorded \(recorded.map(shortened) ?? "none"), current \(shortened(current)), items \(state.map { "\($0)" } ?? "unknown")."
    }

    var isAwaitingImport: Bool {
        remoteChanges == .replaced || remoteChanges == .importing
    }

    /// macOS then lacks an item until it offers it under another identifier, so that it lacks one says nothing about a deletion.
    static func isAwaitingImport(in db: Database) throws -> Bool {
        let states = [StoreIdentityRecord.RemoteChanges.replaced, .importing].map(\.rawValue)
        return try !StoreIdentityRecord.filter(states.contains(Column("remoteChanges"))).isEmpty(db)
    }

    ///
    /// Must be called before any request uses the database.
    ///
    /// With another backing store than before, macOS offers all items again. It forgot every request which failed, also for items it no longer has. What the user decided stays, because the backing store can also change while macOS keeps what it had.
    ///
    func noteBackingStore(_ current: Data) {
        database.write("Could not record what macOS knows about the items.") { db in
            guard var record = try StoreIdentityRecord.fetchOne(db) else { return }
            let comparison = Self.comparison(of: record.backingStore, with: current, state: .init(rawValue: record.remoteChanges))
            Self.backingStoreLog.notice("\(comparison, privacy: .public)")
            guard record.backingStore != current else { return }
            if record.backingStore != nil {
                logger.info("macOS offers all items again.")
                // A question stays listed with its failure.
                try db.execute(sql: """
                DELETE FROM openFailure WHERE NOT EXISTS (
                    SELECT 1 FROM pendingDecision WHERE pendingDecision.itemIdentifier = openFailure.itemIdentifier
                        AND pendingDecision.operation = openFailure.operation AND pendingDecision.state <= \(PendingDecisionRecord.State.answered.rawValue)
                )
                """)
                try Self.keepCancellationsForImport(in: db)
                record.remoteChanges = StoreIdentityRecord.RemoteChanges.importing.rawValue
            }
            record.backingStore = current
            try record.update(db)
        }
    }

    var recordedBackingStore: Data? {
        database.read("Could not read what macOS knows about the items.") { try StoreIdentityRecord.fetchOne($0)?.backingStore } ?? nil
    }

    /// Whether macOS did not begin yet to offer the items a replaced database lost.
    func needsImport(into backingStore: Data?) -> Bool {
        database.read("Could not read whether the items must be offered again.") { db in
            guard let record = try StoreIdentityRecord.fetchOne(db), let known = record.backingStore else { return false }
            return known == backingStore && record.remoteChanges == StoreIdentityRecord.RemoteChanges.replaced.rawValue
        } ?? false
    }

    /// macOS is about to be asked for all items. Its answer is another backing store, so until then no end of an import counts.
    ///
    /// - Parameter onlyIfAwaited: Whether to do nothing unless items are awaited already.
    /// - Returns: What to restore if macOS refuses, or `nil` if nothing was done.
    func awaitImport(onlyIfAwaited: Bool = false) throws -> StoreIdentityRecord.RemoteChanges? {
        try database.write(durability: .full) { db in
            let previous = try StoreIdentityRecord.fetchOne(db).flatMap { StoreIdentityRecord.RemoteChanges(rawValue: $0.remoteChanges) }
            if onlyIfAwaited, previous != .replaced, previous != .importing { return nil }
            _ = try StoreIdentityRecord.updateAll(db, Column("remoteChanges").set(to: StoreIdentityRecord.RemoteChanges.replaced.rawValue))
            return previous
        }
    }

    /// Unless the backing store changed meanwhile, which says that an import runs.
    func restoreRemoteChanges(_ previous: StoreIdentityRecord.RemoteChanges, backingStore: Data?) {
        database.write("Could not restore how far remote changes were read.", durability: .full) { db in
            _ = try StoreIdentityRecord
                .filter(Column("remoteChanges") == StoreIdentityRecord.RemoteChanges.replaced.rawValue && Column("backingStore") == backingStore)
                .updateAll(db, Column("remoteChanges").set(to: previous.rawValue))
        }
    }

    /// - Returns: `false` if nothing was written, or the backing store of a request did not change yet.
    func finishImport() -> Bool {
        database.write("Could not record that all items were offered.") { db in
            let states = StoreIdentityRecord.RemoteChanges.self
            // A request whose backing store is not recorded yet is not carried out, so this is not its end.
            guard try StoreIdentityRecord.filter(Column("remoteChanges") == states.replaced.rawValue).isEmpty(db) else { return false }
            try StoreIdentityRecord
                .filter(Column("remoteChanges") == states.importing.rawValue)
                .updateAll(db, Column("remoteChanges").set(to: states.unread.rawValue))
            try Self.forgetCancelledUploadsNotImported(in: db)
            return true
        } ?? false
    }
}
