//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

/// The mark in `reportedRevision` which tells what the system knows of a row, changed in the caller's transaction. ``FilesDatabaseManager/markReported(_:answersOnlyDates:unless:)`` describes it.
enum ReportedMark {
    /// The mark of a row somebody else changed since the system had it. As ``ItemMetadataRecord/otherStateReportedRevision`` it is below every revision, so the row is reported in the same way.
    static let unseen: Int64 = -1

    /// An upload stores its ETag as the content version, which tells this Mac's own files when macOS did not receive the answer. Compared in SQL, because `==` between two columns would compare their names.
    static let hasVersionOfOwnUpload = ItemMetadataRecord.Columns.fileProviderContentVersion.sqlExpression == ItemMetadataRecord.Columns.etag.sqlExpression

    /// Moves a mark which covered the row's previous revision up to the current one.
    private static let carrySQL = """
    UPDATE \(ItemMetadataRecord.databaseTableName)
    SET reportedRevision = revision
    WHERE ocId = ? AND reportedRevision = ?
    """

    private static let revisionSQL = "SELECT revision FROM \(ItemMetadataRecord.databaseTableName) WHERE ocId = ?"

    /// The current revision of one row.
    static func revision(ocId: String, in db: Database) throws -> Int64? {
        try Int64.fetchOne(db.cachedStatement(sql: Self.revisionSQL), arguments: [ocId])
    }

    ///
    /// Keep a row reported across a rewrite which changed nothing the system sees.
    ///
    /// `unchangedSince` is the revision of the previous row state. When the system had that state, it has the rewritten one too, so the mark follows the new revision. A row the system never had, or had only in an older state, stays pending.
    ///
    static func carry(ocId: String, unchangedSince: Int64, in db: Database) throws {
        try db.cachedStatement(sql: Self.carrySQL).execute(arguments: [ocId, unchangedSince])
    }

    /// Keep that somebody else changed the row. A row the system never had has no mark, and no longer counts as uploaded here. Its content version stays the same, because the ETag stands for it.
    static func setUnseen(_ ocId: String, in db: Database) throws {
        let row = ItemMetadataRecord.filter(key: ocId)
        try row
            .filter(ItemMetadataRecord.reportedRevisionColumn != nil)
            .updateAll(db, ItemMetadataRecord.reportedRevisionColumn.set(to: Self.unseen))
        try row
            .filter(ItemMetadataRecord.reportedRevisionColumn == nil && Self.hasVersionOfOwnUpload)
            .updateAll(db, ItemMetadataRecord.Columns.fileProviderContentVersion.set(to: nil))
    }

    /// Compare what a listing stores with the row it replaces.
    static func setUnseen(_ listed: SendableItemMetadata, replacing previous: ItemMetadataRecord?, in db: Database) throws {
        if let previous, listed.isUnseenChange(of: previous) {
            try setUnseen(listed.ocId, in: db)
        }
    }
}
