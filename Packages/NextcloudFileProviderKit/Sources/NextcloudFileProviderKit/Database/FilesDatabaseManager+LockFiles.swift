//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudKit

///
/// What a lock file of this Mac has done with its document. Its row uses columns the server never fills for a lock file:
/// `fileId` is the document, `lockToken` and `lockTime` are the lock the server gave for it, and `sessionError` says that the lock file is gone and the unlock is not confirmed yet.
///
extension ItemMetadata {
    /// The document this lock file locked. A row which names the lock file itself names no document.
    var lockedDocumentIdentifier: String? {
        isLockFileOfLocalOrigin && !fileId.isEmpty && fileId != ocId ? fileId : nil
    }

    /// Whether a program here has the document open under a lock the server accepted. The row of a LOCK that failed can be left over.
    var keepsDocumentLocked: Bool {
        lockToken != nil && !awaitsUnlock
    }

    var awaitsUnlock: Bool {
        sessionError?.isEmpty == false
    }
}

extension FilesDatabaseManager {
    enum UnlockAttempt {
        /// Another lock file still needs the lock, and this one is removed.
        case notNeeded
        case first
        case repeated
    }

    /// Decide in one transaction whether the deletion of a lock file unlocks its document, because macOS can delete several lock files of a document at once.
    ///
    /// - Parameter keepsRow: Mark a lock file whose lock is still needed as released, not as deleted, for a change macOS can repeat.
    func beginUnlock(lockFile ocId: String, keepsRow: Bool = false) throws -> UnlockAttempt {
        try database.write(durability: .full) { db in
            guard var lockFile = try rows.itemMetadata(ocId: ocId, in: db), !lockFile.deleted else {
                return .notNeeded
            }

            guard try !isDocumentKeptLocked(besides: lockFile, in: db) else {
                lockFile.deleted = !keepsRow
                if keepsRow {
                    lockFile.sessionError = Self.awaitedUnlock
                }
                try lockFile.upsertRow(db)
                return .notNeeded
            }

            guard !lockFile.awaitsUnlock else { return .repeated }
            lockFile.sessionError = Self.awaitedUnlock
            try lockFile.upsertRow(db)
            return .first
        }
    }

    private static let awaitedUnlock = "The document is not unlocked yet."

    private func isDocumentKeptLocked(besides lockFile: ItemMetadataRecord, in db: Database) throws -> Bool {
        let others = ItemMetadataRecord.filter(
            ItemMetadataRecord.Columns.ocId != lockFile.ocId
                && ItemMetadataRecord.Columns.deleted == false
                && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == true
        )

        if let document = lockFile.lockedDocumentIdentifier {
            return try others.filter(ItemMetadataRecord.Columns.fileId == document).fetchRecords(db, logger: logger).contains(where: \.keepsDocumentLocked)
        }

        // A row can name no document. (Newer versions of) AutoCAD creates .dwl and .dwl2 as a pair.
        return try autoCADSiblingLockFileNames(of: lockFile.fileName).contains {
            try !others.filter(ItemMetadataRecord.hasLocation(serverUrl: lockFile.serverUrl, fileName: $0)).isEmpty(db)
        }
    }

    /// Whether a lock file here got the person's lock which is on the document, as happens on a server without lock types.
    func lockFileHoldsPersonsLock(ofDocument ocId: String, takenAt time: Date?) -> Bool {
        database.read("Could not read the lock files of a document.") { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.fileId == ocId
                        && ItemMetadataRecord.Columns.deleted == false
                        && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == true
                )
                .fetchRecords(db, logger: logger)
                .contains { $0.keepsDocumentLocked && $0.lockOwnerType == NKLockType.user.rawValue && $0.lockTime == time }
        } ?? false
    }

    /// Take over the lock state the server lists for a document whose lock of this Mac is gone.
    func replaceLock(of ocId: String, with listed: SendableItemMetadata) throws {
        try database.write(durability: .full) { db in
            guard var document = try rows.itemMetadata(ocId: ocId, in: db) else { return }

            ownLocks.forget(ocId)
            document.lock = listed.lock
            document.lockOwner = listed.lockOwner
            document.lockOwnerDisplayName = listed.lockOwnerDisplayName
            document.lockOwnerEditor = listed.lockOwnerEditor
            document.lockOwnerType = listed.lockOwnerType
            document.lockTime = listed.lockTime
            document.lockTimeOut = listed.lockTimeOut
            document.lockToken = nil
            document.syncTime = Date()
            try document.upsertRow(db)
        }
    }
}
