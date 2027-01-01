//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudKit

/// The uploads of edits and conflict copies which are recorded in the rows of their items, from the start of an attempt to its end.
struct PendingUploads: Sendable {
    let account: Account
    let database: MetadataDatabase
    let rows: ItemRows
    let transfers: TransferOwnership
    let logger: FileProviderLogger

    /// Save the upload session before sending content. A conflict-copy retry must verify a possible prior write before trying to create the copy again.
    ///
    /// - Parameters:
    ///   - ocId: The item ID in the local database.
    ///   - destinationURL: The upload destination to check against the item's current path.
    ///   - baseVersion: The content version File Provider based the edit on.
    ///   - allowsFirstSyncUpload: Allow File Provider's before-first-sync version for an item outside upload recovery.
    ///   - replacingVerificationSession: The current verification session when sending another edit to an already accepted conflict copy.
    ///   - conflictCopyAttempt: The verified remote digest and the digest of the newer local content. The verified digest must match one in the saved receipt.
    /// - Returns: The metadata for the saved attempt or the existing verification session. Returns `nil` if the item is gone or the session cannot be replaced.
    /// - Throws: An upload reconciliation error when the destination or base version is stale, or a database error.
    func beginContentUpload(
        ocId: String,
        destinationURL: String,
        baseVersion: Data,
        allowsFirstSyncUpload: Bool = false,
        replacingVerificationSession: String? = nil,
        conflictCopyAttempt: (verifiedDigest: String, localDigest: String)? = nil
    ) throws -> SendableItemMetadata? {
        try database.write(durability: .full) { db in
            guard var item = try rows.itemMetadata(ocId: ocId, in: db), !item.deleted else { return nil }
            try item.validateContentUpload(
                at: destinationURL,
                of: account,
                baseVersion: baseVersion,
                allowsFirstSyncUpload: allowsFirstSyncUpload
            )

            let session: String
            switch item.contentUploadStart(replacingVerificationSession: replacingVerificationSession, conflictCopyAttempt: conflictCopyAttempt) {
                case .refused:
                    return nil
                case .verifiesEarlierAttempt:
                    return item.metadata
                case let .attempt(newSession):
                    session = newSession
            }

            try item.updateChanges(db) {
                if !$0.isPendingConflictCopy {
                    $0.status = Status.uploading.rawValue
                }
                $0.uploaded = false
                $0.session = session
            }
            return item.metadata
        }
    }

    /// Save the edit receipt or clear the conflict copy's staging marker before the destination write.
    /// A newer edit to an existing copy already has a verification session.
    func markUploadDestinationStarted(
        _ attempted: SendableItemMetadata,
        at destinationURL: String,
        editReceipt: UploadRecovery? = nil
    ) throws -> String {
        if attempted.isPendingConflictCopy, attempted.uploadRecovery?.conflictCopyReceipt != nil, let session = attempted.session {
            return session
        }
        return try database.write(durability: .full) { db in
            guard var item = try currentUpload(attempted, in: db),
                  item.matchesUploadPath(destinationURL, of: account)
            else { throw NKError.metadataDatabaseWriteFailed }

            if item.isPendingConflictCopy {
                guard editReceipt == nil, item.uploadRecovery?.isConflictCopyStaging == true else { throw NKError.metadataDatabaseWriteFailed }
            } else if editReceipt == nil {
                throw NKError.metadataDatabaseWriteFailed
            }
            let session = editReceipt?.makeSessionIdentifier() ?? UUID().uuidString
            try item.updateChanges(db) {
                $0.session = session
                if editReceipt != nil {
                    $0.status = Status.uploading.rawValue
                    $0.syncTime = Date()
                }
            }
            return session
        }
    }

    /// Commit the accepted content version and transfer state for the attempt that sent the edit.
    ///
    /// - Parameters:
    ///   - verifiedRemotePath: If supplied, the current row must still match the path verified on the server.
    ///   - checksum: The checksum of the accepted contents, as the server lists it.
    ///   - digest: The SHA-256 digest of the edit, by which a repeated conflict copy is recognized.
    func recordSuccessfulUpload(
        _ attempted: SendableItemMetadata,
        remotePath: String? = nil,
        uploadedOcId: String?,
        verifiedRemotePath: String? = nil,
        etag: String,
        modificationDate: Date,
        size: Int64,
        checksum: String? = nil,
        digest: String? = nil
    ) -> SendableItemMetadata? {
        database.write(
            "Could not store accepted upload metadata.",
            [.item: attempted.ocId],
            { db in
                guard var current = try currentUpload(attempted, in: db) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
                try current.validateAcceptedUpload(uploadedOcId: uploadedOcId, verifiedRemotePath: verifiedRemotePath, destination: remotePath ?? attempted.remotePath(), of: account)

                if current.isPendingConflictCopy, let uploadedOcId {
                    if let existing = try rows.itemMetadata(ocId: uploadedOcId, in: db), !existing.deleted {
                        guard existing.hasSameLocation(as: current),
                              !existing.hasPendingUpload,
                              !transfers.hasActiveItemModification(ocId: uploadedOcId)
                        else { throw CocoaError(.fileWriteUnknown) }
                    }
                    var recovered = current
                    recovered.ocId = uploadedOcId
                    recovered.fileId = ""
                    recovered.chunkUploadId = nil
                    recovered.acceptUpload(etag: etag, modificationDate: modificationDate, size: size, checksum: checksum)
                    try current.updateChanges(db) {
                        $0.retirePendingUpload(at: recovered.syncTime)
                        $0.session = digest.map { CompletedUpload(ocId: uploadedOcId, digest: $0, etag: etag).session }
                    }
                    // What the user allowed is done. Left behind, it would allow the upload once more after somebody deleted the file.
                    try PendingDecisionRecord.deleteOne(db, key: current.ocId)
                    try rows.insertItemMetadata(recovered.metadata, in: db)
                    return recovered.metadata
                }
                try current.updateChanges(db) { $0.acceptUpload(etag: etag, modificationDate: modificationDate, size: size, checksum: checksum) }
                return current.metadata
            }
        )
    }

    /// Keep a verification session when the server accepted the edit and its version is still unknown.
    ///
    /// - Parameters:
    ///   - verifiedRemotePath: When supplied, record the failure only if the row still identifies the verified path.
    ///   - awaitingReconciliation: Require a fresh listing before retrying an ordinary upload whose identity or version is uncertain.
    ///   - recovery: The information needed to retry or verify the upload. `nil` clears the session.
    /// - Returns: The updated metadata, or `nil` if the attempt no longer applies or the write fails.
    @discardableResult
    func recordUploadFailure(
        _ attempted: SendableItemMetadata,
        errorDescription: String,
        staleLockToken: String?,
        serverVersionConflict: Bool = false,
        verifiedRemotePath: String? = nil,
        awaitingReconciliation: Bool = false,
        recovery: UploadRecovery? = nil
    ) -> SendableItemMetadata? {
        database.write("Could not record upload failure.", [.item: attempted.ocId]) { db -> SendableItemMetadata? in
            guard var record = try currentUpload(attempted, in: db) else { return nil }
            if let verifiedRemotePath, !record.matchesUploadPath(verifiedRemotePath, of: account) {
                return nil
            }

            try record.updateChanges(db) {
                $0.failUpload(errorDescription: errorDescription, staleLockToken: staleLockToken, serverVersionConflict: serverVersionConflict, awaitingReconciliation: awaitingReconciliation, recovery: recovery)
            }
            return record.metadata
        } ?? nil
    }

    /// Check the edit's base version before moving or renaming its server file so a rejected upload leaves the source in place.
    ///
    /// - Parameter allowsFirstSyncUpload: Allow File Provider's before-first-sync version for an item outside upload recovery.
    func checkMoveBeforeContentUpload(
        _ metadata: SendableItemMetadata,
        baseVersion: Data,
        allowsFirstSyncUpload: Bool
    ) throws {
        try database.reading { db in
            guard let item = try rows.itemMetadata(ocId: metadata.ocId, in: db), !item.deleted else {
                throw ErrorPolicy.error(for: .changedMeanwhile)
            }
            try item.validateContentUpload(
                at: metadata.remotePath(),
                of: account,
                baseVersion: baseVersion,
                allowsFirstSyncUpload: allowsFirstSyncUpload
            )
        }
    }

    /// Mark the pending upload as deleted while holding the item reservation. The row must still match `expected`.
    func discardPendingUploadWhileModifying(_ expected: SendableItemMetadata) throws {
        try database.write(durability: .full) { db in
            guard var item = try rows.itemMetadata(ocId: expected.ocId, in: db),
                  item.retainsLocalUpload,
                  item.metadata == expected
            else { throw ErrorPolicy.error(for: .changedMeanwhile) }
            try item.updateChanges(db) {
                $0.retirePendingUpload(at: Date())
            }
        }
    }

    /// Have the next upload of an edit create a new file. The item reservation and the matching row ensure that it is still the same edit.
    ///
    /// - Returns: The row, or nil if it is another one meanwhile.
    func becomeNewFileWhileModifying(_ expected: SendableItemMetadata, in folderPath: String, named name: String) -> SendableItemMetadata? {
        changeWhileModifying(expected) {
            $0.updateLocation(serverUrl: folderPath, fileName: name)
            $0.becomeConflictCopy(named: name, at: Date())
        }
    }

    /// Keep an edit whose file the server confirmed to be gone until the user decides or a listing has the file again. Its folder is kept too.
    func waitForListingWhileModifying(_ expected: SendableItemMetadata) -> Bool {
        changeWhileModifying(expected) { $0.waitForListing() } != nil
    }

    /// The server no longer has the file an earlier attempt created, so nothing is left to verify.
    func forgetConfirmedCopyWhileModifying(_ expected: SendableItemMetadata) -> Bool {
        changeWhileModifying(expected) {
            $0.session = nil
            $0.syncTime = Date()
        } != nil
    }

    private func changeWhileModifying(_ expected: SendableItemMetadata, _ change: (inout ItemMetadataRecord) -> Void) -> SendableItemMetadata? {
        database.write("Could not record what becomes of an edit without a file.", [.item: expected.ocId], durability: .full) { db -> SendableItemMetadata? in
            guard var item = try rows.itemMetadata(ocId: expected.ocId, in: db), item.metadata == expected else { return nil }
            try item.updateChanges(db, modify: change)
            return item.metadata
        } ?? nil
    }

    /// The server has the edit in another item, which macOS gets in place of this one.
    ///
    /// - Returns: The row of that item.
    func retireWhileModifying(_ expected: SendableItemMetadata?, keptAs kept: SendableItemMetadata, digest: String) -> SendableItemMetadata? {
        database.write("Could not record where an edit is kept.", [.item: kept.ocId], durability: .full) { db -> SendableItemMetadata? in
            if let expected {
                guard try rows.itemMetadata(ocId: expected.ocId, in: db)?.metadata == expected else { return nil }
                try rows.retireItem(expected.ocId, uploadedAs: kept, digest: digest, in: db)
            }
            var stored = try rows.itemMetadata(ocId: kept.ocId, in: db)?.metadata ?? kept
            stored.deleted = false
            stored.downloaded = true
            try rows.insertItemMetadata(stored, in: db)
            return stored
        } ?? nil
    }

    /// The server no longer has what an earlier attempt uploaded. A permission for that attempt is used up, so that the user is asked again.
    func forgetUploadWhileModifying(_ expected: SendableItemMetadata) throws {
        try database.write(durability: .full) { db in
            guard var item = try rows.itemMetadata(ocId: expected.ocId, in: db), item.metadata == expected else { throw ErrorPolicy.error(for: .changedMeanwhile) }
            try item.updateChanges(db) { $0.session = nil }
            try PendingDecisionRecord.deleteQuestion(about: expected.ocId, in: db)
        }
    }

    /// The refused edit was kept elsewhere, so the item is the server's version again.
    func acceptServerVersionOfRefusedEdit(ocId: String, awaitsContents: Bool) -> SendableItemMetadata? {
        database.write("Could not record that a refused edit was kept.", [.item: ocId]) { db -> SendableItemMetadata? in
            guard var item = try rows.itemMetadata(ocId: ocId, in: db), item.holdsServerVersionOfRefusedEdit else { return nil }
            try item.updateChanges(db) {
                $0.settleUpload()
                $0.noteContents(areAwaited: awaitsContents)
            }
            return item.metadata
        } ?? nil
    }

    /// An earlier upload of the item has nothing left to send, because the server has the contents or macOS offers them again. While it is recorded, no listing replaces the version it was based on.
    ///
    /// - Returns: Whether no such upload is recorded anymore.
    func settleEarlierUpload(ocId: String) -> Bool {
        database.write("Could not record that an earlier upload is settled.", [.item: ocId]) { db in
            guard var item = try rows.itemMetadata(ocId: ocId, in: db), !item.isPendingConflictCopy, item.requiresSourceVerificationForMutation else { return true }
            try item.updateChanges(db) { $0.settleUpload() }
            return true
        } ?? false
    }

    // MARK: - Lookups

    /// Return pending uploads under the account's Files root so the working-set scan can revisit their parent directories.
    /// Return `nil` if the database read fails.
    func workingSetPendingUploads() -> [SendableItemMetadata]? {
        database.read("Could not read the pending working-set uploads.") { db in
            let columns = ItemMetadataRecord.Columns.self
            return try ItemMetadataRecord
                .filter(columns.account == account.ncKitAccount && ItemMetadataRecord.hasPendingUpload)
                .fetchRecords(db, logger: logger)
                .filter { $0.isWorkingSetUploadLocation(of: account) }
                .map(\.metadata)
        }
    }

    /// The paths of the items that are only on this Mac and wait for the user, below which nothing is taken for deleted.
    func workingSetHeldPaths() -> [String]? {
        database.read("Could not read the items that wait for the user.") { try rows.pathsOfHeldNewItems(in: $0) }
    }

    /// Check whether the database records the receipt's server file at another path so a retry won't recreate the copy at its old path.
    func conflictCopyWasPublishedAtAnotherPath(_ pending: SendableItemMetadata) -> Bool {
        guard pending.isPendingConflictCopy,
              let acceptedId = pending.uploadRecovery?.conflictCopyReceipt?.ocId,
              let existing = database.read("Could not look up item metadata.", [.item: acceptedId], { try rows.itemMetadata(ocId: acceptedId, in: $0)?.metadata }) ?? nil,
              !existing.deleted,
              existing.account == pending.account
        else { return false }
        return !existing.hasSameLocation(as: pending)
    }

    /// The row of an attempt, while its result may change it.
    private func currentUpload(_ attempted: SendableItemMetadata, in db: Database) throws -> ItemMetadataRecord? {
        guard let current = try rows.itemMetadata(ocId: attempted.ocId, in: db), current.isCurrentAttempt(attempted) else { return nil }
        return current
    }
}
