// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

extension FilesDatabaseManager {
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
                let removed = try PendingCreateUploadRecord
                    .filter(Column("attemptIdentifier") == attempt.attemptIdentifier)
                    .deleteAll(db)
                guard removed == 1 else { return false }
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
}
