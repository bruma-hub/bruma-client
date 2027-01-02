// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

extension FilesDatabaseManager {
    /// No sweep takes them: one can run before macOS repeats a creation it has no answer to.
    static let keptFinishedCreations = 1000

    func pendingCreateUpload(itemIdentifier: String) -> PendingCreateUploadRecord? {
        database.read("Could not read the pending create upload.", [.item: itemIdentifier]) { db in
            try PendingCreateUploadRecord
                .filter(sql: "account = ? AND itemIdentifier = ?", arguments: [account.ncKitAccount, itemIdentifier])
                .fetchOne(db)
        } ?? nil
    }

    func pendingCreateUploadAttemptIdentifiers() -> [String] {
        database.read("Could not list pending create uploads.", [.account: account.ncKitAccount]) { db in
            try PendingCreateUploadRecord
                // A canceled upload is looked for with its attempt, and macOS still has an unsent edit to offer.
                .filter(Column("account") == account.ncKitAccount && !PendingDecisionRecord.identifiersOfCancelledUploads.contains(Column("itemIdentifier")))
                .filter(!UnsentEditRecord.identifiers.contains(Column("itemIdentifier")))
                .filter(sql: "attemptIdentifier NOT GLOB ?", arguments: [PendingCreateUploadRecord.finishedPrefix + "*"])
                .select(Column("attemptIdentifier"), as: String.self)
                .fetchAll(db)
        } ?? []
    }

    func discardPendingCreateUploads(attemptIdentifiers: [String]) {
        database.write("Could not discard acknowledged create uploads.", [.account: account.ncKitAccount]) { db in
            for identifiers in attemptIdentifiers.chunked(into: MetadataDatabase.inClauseChunkSize) {
                _ = try PendingCreateUploadRecord
                    .filter(Column("account") == account.ncKitAccount && identifiers.contains(Column("attemptIdentifier")))
                    .deleteAll(db)
            }
        }
    }

    func recordPendingCreateUpload(
        _ attempt: PendingCreateUploadRecord,
        replacing previous: PendingCreateUploadRecord? = nil
    ) -> Bool {
        database.write("Could not record the pending create upload.", [.item: attempt.itemIdentifier]) { db in
            let current = try PendingCreateUploadRecord
                .filter(sql: "account = ? AND itemIdentifier = ?", arguments: [attempt.account, attempt.itemIdentifier])
                .fetchOne(db)
            guard current?.attemptIdentifier == previous?.attemptIdentifier else {
                return false
            }
            try attempt.upsert(db)
            return true
        } ?? false
    }

    func discardPendingCreateUpload(_ attempt: PendingCreateUploadRecord) {
        database.write("Could not discard the pending create upload.", [.item: attempt.itemIdentifier]) { db in
            _ = try PendingCreateUploadRecord.filter(Column("attemptIdentifier") == attempt.attemptIdentifier).deleteAll(db)
        }
    }

    /// - Parameter conflict: The file this one is a conflict copy of. The question about them is stored with it, so that there is no copy without one.
    /// - Parameter edit: The item macOS offered it for, if that had another identifier on the server, and the digest of the contents.
    func saveCreatedFile(
        _ metadata: SendableItemMetadata, attempt: PendingCreateUploadRecord?, conflict: (item: SendableItemMetadata, digest: String, situation: QuestionSituation)? = nil, edit: (ocId: String, digest: String)? = nil
    ) -> Bool {
        database.write("Could not save the created file.", [.item: metadata.ocId]) { db in
            if let attempt {
                let current = PendingCreateUploadRecord.filter(Column("attemptIdentifier") == attempt.attemptIdentifier)
                guard try current.fetchCount(db) == 1 else { return false }
                // Changed since the offer was compared with it. The next offer finds that.
                if attempt.isFinished, try hasLocalWork(onItem: metadata.ocId, in: db) { return false }
                // macOS offers only an item it made itself again, if it does not get this answer.
                if conflict == nil, edit == nil, let finished = attempt.finished(as: metadata) {
                    try finished.update(db)
                    try discardOldestFinishedCreations(in: db)
                } else {
                    try current.deleteAll(db)
                }
            }
            try rows.insertItemMetadata(metadata, in: db)
            if let conflict {
                try askAboutConflict(of: conflict.item, keptAs: metadata, digest: conflict.digest, situation: conflict.situation, in: db)
            }
            if let edit {
                try rows.retireItem(edit.ocId, uploadedAs: metadata, digest: edit.digest, in: db)
            }
            return true
        } ?? false
    }

    /// Whether something was done to the item that the server does not have yet, or a question about it is open.
    func holdsLocalWork(onItem identifier: String) -> Bool {
        transfers.hasActiveItemModification(ocId: identifier)
            || database.read("Could not find out whether an item has local changes.", [.item: identifier]) { try hasLocalWork(onItem: identifier, in: $0) } ?? true
    }

    private func hasLocalWork(onItem identifier: String, in db: Database) throws -> Bool {
        if try UnsentEditRecord.exists(db, key: identifier) || PendingDecisionRecord.fetchOne(db, key: identifier) != nil { return true }
        if try !OpenFailureRecord.filter(OpenFailureRecord.Columns.itemIdentifier == identifier).isEmpty(db) { return true }
        if try !VersionQuestionRecord.filter(VersionQuestionRecord.Columns.itemIdentifier == identifier).isEmpty(db) { return true }
        guard let row = try rows.itemMetadata(ocId: identifier, in: db) else { return false }
        return !row.deleted && row.requiresSourceVerificationForMutation
    }

    private func discardOldestFinishedCreations(in db: Database) throws {
        try db.execute(
            sql: """
            DELETE FROM pendingCreateUpload WHERE rowid IN (
                SELECT rowid FROM pendingCreateUpload WHERE account = ? AND attemptIdentifier GLOB ? ORDER BY startedAt DESC LIMIT -1 OFFSET ?
            )
            """,
            arguments: [account.ncKitAccount, PendingCreateUploadRecord.finishedPrefix + "*", Self.keptFinishedCreations]
        )
    }
}
