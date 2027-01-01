//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

/// The single row about the database file itself: a random identity minted when the file is first opened, and how far remote changes were read into it.
struct StoreIdentityRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "storeIdentity"

    var id = 1
    var identity: String
    /// A ``RemoteChanges``.
    var remoteChanges = RemoteChanges.unread.rawValue
    /// See ``ItemImport/backingStore``.
    var backingStore: Data?

    enum RemoteChanges: Int {
        /// Not yet, or the last search did not get to its end.
        case unread = 0
        /// The file replaced another one, so macOS can hold items this one does not know. It stays so whatever a search finds, until macOS offers all items again.
        case replaced = 1
        case read = 2
        /// macOS offers all items again, and did not say yet that it is done.
        case importing = 3
    }

    /// The file's identity, minting one when the row is missing.
    ///
    /// - Parameter isReplacement: Whether the domain had another file before.
    static func ensure(in db: Database, isReplacement: Bool) throws -> String {
        if let record = try fetchOne(db) {
            return record.identity
        }

        let record = StoreIdentityRecord(identity: UUID().uuidString, remoteChanges: (isReplacement ? RemoteChanges.replaced : .unread).rawValue)
        try record.insert(db)
        return record.identity
    }
}
