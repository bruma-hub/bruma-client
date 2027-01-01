//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

/// A question about versions that are all on the server. The item is synced, so nothing is held and there is no failure beside it.
struct VersionQuestionRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "versionQuestion"

    enum Columns {
        static let itemIdentifier = Column("itemIdentifier")
        static let copyIdentifier = Column("copyIdentifier")
        static let copyDigest = Column("copyDigest")
        static let revision = Column("revision")
        static let progress = Column("progress")
        static let situation = Column("situation")
        static let date = Column("date")
    }

    let itemIdentifier: String
    /// Empty without a copy. Every copy of an item has a question of its own.
    let copyIdentifier: String
    /// A `QuestionSituation`.
    var situation: Int
    /// The names and paths when it was asked, for items the database does not know.
    let name: String
    let path: String?
    /// The ETag of the item.
    var version: String
    var copyName = ""
    var copyPath: String?
    var copyVersion = ""
    /// Of the user's edit.
    var copyDigest = ""
    /// Of the server's version, while it is being replaced.
    var replacedDigest: String?
    /// A `QuestionProgress`.
    var progress = QuestionProgress.asked.rawValue
    var revision: Int
    var date: TimeInterval

    var key: [String: String] { ["itemIdentifier": itemIdentifier, "copyIdentifier": copyIdentifier] }
}
