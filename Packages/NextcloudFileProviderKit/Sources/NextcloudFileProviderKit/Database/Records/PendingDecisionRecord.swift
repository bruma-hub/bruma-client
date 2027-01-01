//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

/// A question about a held change of one item, or that the user canceled its upload or deletion. The table has one more column, `serverVersion`, which nothing uses yet.
struct PendingDecisionRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "pendingDecision"

    enum Columns {
        static let itemIdentifier = Column("itemIdentifier")
        static let contentsDigest = Column("contentsDigest")
        static let date = Column("date")
        static let state = Column("state")
    }

    /// The database stores these values, so they never change.
    enum State: Int, Codable {
        case asked = 1
        case answered = 2
        /// The upload is canceled, and the server may have the contents. Nothing more is sent.
        case cancelling = 3
        /// Only on this Mac.
        case cancelled = 4
        /// The user wants the upload after all.
        case released = 5
        /// Canceled, and macOS offers every item again under another identifier.
        case cancelledBeforeImport = 6
        case deletionCancelled = 7
        /// As ``cancelledBeforeImport``, but the server may have the contents.
        case cancellingBeforeImport = 8
        /// As ``cancelling``, and an attempt is known to have sent the contents.
        case cancellingSent = 9
    }

    /// Nothing is asked.
    static let noSituation = 0

    let itemIdentifier: String
    /// A `QuestionSituation`, or ``noSituation``.
    let situation: Int
    /// A `SyncOperationKind`.
    var operation: Int
    var name: String
    var path: String?
    var baseVersion: Data?
    let contentsDigest: String?
    /// The server's own words, which macOS shows again.
    let reason: String?
    var state = State.asked
    /// A `QuestionChoice`.
    var choice: Int?
    let revision: Int
    let date: TimeInterval
}

extension PendingQuestion {
    convenience init(_ record: PendingDecisionRecord) {
        self.init(
            itemIdentifier: record.itemIdentifier,
            situation: QuestionSituation(rawValue: record.situation) ?? .permanent,
            name: record.name,
            path: record.path,
            revision: record.revision,
            date: Date(timeIntervalSinceReferenceDate: record.date),
            heldDigest: record.contentsDigest,
            keptCopy: nil
        )
    }
}
