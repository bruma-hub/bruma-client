// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

struct PendingCreateUploadRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "pendingCreateUpload"

    let account: String
    let itemIdentifier: String
    let remotePath: String
    let checksum: String
    var baseOcId: String?
    var baseEtag: String?
    var attemptIdentifier: String
    var startedAt: TimeInterval

    init(
        account: String,
        itemIdentifier: String,
        remotePath: String,
        checksum: String,
        baseOcId: String? = nil,
        baseEtag: String? = nil
    ) {
        self.account = account
        self.itemIdentifier = itemIdentifier
        self.remotePath = remotePath
        self.checksum = checksum
        self.baseOcId = baseOcId
        self.baseEtag = baseEtag
        attemptIdentifier = UUID().uuidString
        startedAt = Date().timeIntervalSince1970
    }

    // Marked here because a new column would keep older builds from opening the database.
    static let finishedPrefix = "finished:"

    /// The server answered with the version in `baseOcId` and `baseEtag`, and macOS may not have heard of it.
    var isFinished: Bool { attemptIdentifier.hasPrefix(Self.finishedPrefix) }

    /// - Returns: Nil if the server did not say which version it made.
    func finished(as file: SendableItemMetadata) -> PendingCreateUploadRecord? {
        guard !file.etag.isEmpty else { return nil }
        var record = self
        record.baseOcId = file.ocId
        record.baseEtag = file.etag
        record.attemptIdentifier = Self.finishedPrefix + UUID().uuidString
        // So that the limit discards by when they finished: a long upload starts long before.
        record.startedAt = Date().timeIntervalSince1970
        return record
    }
}
