//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

/// An operation that failed and did not succeed since. There is one per item and operation, see ``FailureLog``.
struct OpenFailureRecord: Codable, Hashable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "openFailure"

    enum Columns {
        static let itemIdentifier = Column("itemIdentifier")
        static let operation = Column("operation")
        static let kind = Column("kind")
        static let date = Column("date")
    }

    let itemIdentifier: String
    /// A `SyncOperationKind`.
    let operation: Int
    let name: String
    let path: String?
    /// A `SyncFailureKind`.
    let kind: Int
    let date: TimeInterval
    /// Whether macOS moves the item to the Trash.
    var putsInTrash = false
    /// Whether an attempt sent all of it, and no answer tells what became of that.
    var mayBeDone = false

    var isDeletion: Bool { putsInTrash || operation == SyncOperationKind.delete.rawValue }
}

extension OpenFailure {
    convenience init(_ record: OpenFailureRecord) {
        self.init(
            itemIdentifier: record.itemIdentifier,
            operation: SyncOperationKind(rawValue: record.operation)!,
            kind: SyncFailureKind(rawValue: record.kind) ?? .temporary,
            name: record.name,
            path: record.path,
            date: Date(timeIntervalSinceReferenceDate: record.date)
        )
    }
}
