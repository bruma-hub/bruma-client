//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudKit

/// Reads and writes item rows in the caller's transaction.
struct ItemRows: Sendable {
    let account: Account
    let logger: FileProviderLogger

    // MARK: - Lookups

    func itemMetadata(ocId: String, in db: Database) throws -> ItemMetadataRecord? {
        try ItemMetadataRecord.filter(key: ocId).fetchRecord(db, logger: logger)
    }

    func itemMetadatas(ocIds: [String], in db: Database) throws -> [String: ItemMetadataRecord] {
        var recordsByOcId: [String: ItemMetadataRecord] = [:]

        for chunk in ocIds.chunked(into: MetadataDatabase.inClauseChunkSize) {
            for record in try ItemMetadataRecord.filter(chunk.contains(ItemMetadataRecord.Columns.ocId)).fetchRecords(db, logger: logger) {
                recordsByOcId[record.ocId] = record
            }
        }

        return recordsByOcId
    }

    /// The row at a logical address derived from a full remote URL. A live row wins over a deleted one at the same address.
    func itemMetadata(account: String, locatedAtRemoteUrl rawRemoteURL: String, in db: Database) throws -> ItemMetadataRecord? {
        guard var urlComponents = URLComponents(string: rawRemoteURL) else {
            logger.error("Failed to create URL components from raw remote URL.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        // Clear everything which is not part of the path to be able to derive a prefix which is then removed from the original raw remote URL.
        urlComponents.fragment = nil
        urlComponents.query = nil
        urlComponents.path = ""

        guard let baseURL = urlComponents.url else {
            logger.error("Failed to derive base URL from components.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        guard let basePrefix = baseURL.absoluteString.removingPercentEncoding else {
            logger.error("Failed to derive absolute string from base URL.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        let index = rawRemoteURL.index(rawRemoteURL.startIndex, offsetBy: basePrefix.count)
        let rawRemotePath = rawRemoteURL.suffix(from: index)
        let pathComponents = rawRemotePath.split(separator: "/")

        // Get the file name but also take the possible fragment into consideration which is not part of a URL path but a file name.
        // Hence a .lastPathComponent does not work and the path must be split by its slashes.
        guard let fileNameSubstring = pathComponents.last else {
            return nil
        }

        let fileName = String(fileNameSubstring)

        // Derive the parent address by removing the last path component and discarding the fragment which may actually be part of the file name and not a URL fragment.
        let parentPathComponents = pathComponents.dropLast()
        let parentPath = "/\(parentPathComponents.joined(separator: "/"))"
        let rawParentURL = baseURL.absoluteString + parentPath

        return try ItemMetadataRecord
            .filter(ItemMetadataRecord.hasLocation(serverUrl: rawParentURL, fileName: fileName))
            .order(ItemMetadataRecord.Columns.deleted, ItemMetadataRecord.Columns.ocId)
            .fetchRecord(db, logger: logger)
    }

    func parentDirectoryMetadataForItem(_ itemMetadata: any ItemMetadata, in db: Database) throws -> ItemMetadataRecord? {
        try self.itemMetadata(account: itemMetadata.account, locatedAtRemoteUrl: itemMetadata.serverUrl, in: db)
    }

    func directoryMetadata(ocId: String, in db: Database) throws -> ItemMetadataRecord? {
        try ItemMetadataRecord
            .filter(key: ocId)
            .filter(ItemMetadataRecord.Columns.directory == true)
            .fetchRecord(db, logger: logger)
    }

    func inheritedKeepDownloaded(for metadata: SendableItemMetadata, in db: Database) throws -> Bool {
        if let parent = try parentDirectoryMetadataForItem(metadata, in: db) {
            return parent.keepDownloaded
        }

        if let root = try itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, in: db) {
            return root.keepDownloaded
        }

        return false
    }

    /// Whether a live directory other than the deleted directory took its location, so what is below that location belongs to that directory. A file cannot hold anything, so one at the location leaves what is below to the deleted directory.
    func isRecreated(_ deletedDirectory: any ItemMetadata, in db: Database) throws -> Bool {
        try liveItemOccupies(serverUrl: deletedDirectory.serverUrl, fileName: deletedDirectory.fileName, otherThan: deletedDirectory.ocId, directoriesOnly: true, in: db)
    }

    /// Whether a live item with another identifier occupies the logical address, only a directory counting when `directoriesOnly`.
    func liveItemOccupies(serverUrl: String, fileName: String, otherThan ocId: String, directoriesOnly: Bool, in db: Database) throws -> Bool {
        var occupants = ItemMetadataRecord.filter(
            ItemMetadataRecord.hasLocation(serverUrl: serverUrl, fileName: fileName)
                && ItemMetadataRecord.Columns.deleted == false
                && ItemMetadataRecord.Columns.ocId != ocId
        )

        if directoriesOnly {
            occupants = occupants.filter(ItemMetadataRecord.Columns.directory == true)
        }

        return try occupants.limit(1).fetchCount(db) > 0
    }

    /// Validate the directory identity before saving a listing or continuing a page.
    ///
    /// The account root is synthetic. For every other directory, the stored row must still match
    /// the account and path. A read that verified the directory on the server can supply its start
    /// time to accept a tombstone from before that read.
    ///
    /// - Parameter readStartedAt: Pass the start time only if the server confirmed the directory in this read. `nil` requires a live row.
    func checkLiveListingDirectory(
        ocId: String,
        path: String,
        allowingTombstoneAtReadStart readStartedAt: Date? = nil,
        in db: Database
    ) throws {
        guard ocId != NSFileProviderItemIdentifier.rootContainer.rawValue else { return }
        guard let directory = try directoryMetadata(ocId: ocId, in: db),
              !directory.deleted || readStartedAt.map({ directory.syncTime <= $0 }) == true,
              directory.account == account.ncKitAccount,
              directory.hasSameRemotePath(as: path)
        else { throw NKError.staleRemoteRead }
    }

    /// `metadatas` with the pins their rows have. Triggers pin and release what is moved or stored, so what was built before the write is not what macOS is to be told.
    func withStoredPins(_ metadatas: [SendableItemMetadata], in db: Database) throws -> [SendableItemMetadata] {
        var pinned = Set<String>()
        for chunk in metadatas.filter({ !$0.keepDownloaded }).map(\.ocId).chunked(into: MetadataDatabase.inClauseChunkSize) {
            // The plus keeps SQLite on the primary key instead of the index of all kept rows.
            let request = ItemMetadataRecord.filter(chunk.contains(ItemMetadataRecord.Columns.ocId)).filter(sql: "+keepDownloaded")
            try pinned.formUnion(request.select(ItemMetadataRecord.Columns.ocId, as: String.self).fetchAll(db))
        }
        var leftOut = Set<String>()
        for chunk in metadatas.map(\.ocId).chunked(into: MetadataDatabase.inClauseChunkSize) {
            let request = ItemMetadataRecord.filter(chunk.contains(ItemMetadataRecord.Columns.ocId)).filter(sql: "+keepChoice IN (1, 2)")
            try leftOut.formUnion(request.select(ItemMetadataRecord.Columns.ocId, as: String.self).fetchAll(db))
        }
        guard !pinned.isEmpty || !leftOut.isEmpty else { return metadatas }
        return metadatas.map { metadata in
            var metadata = metadata
            metadata.keepDownloaded = !leftOut.contains(metadata.ocId) && (metadata.keepDownloaded || pinned.contains(metadata.ocId))
            return metadata
        }
    }

    // MARK: - Rows with a transfer

    /// A different server item cannot take a name still held by a pending local upload.
    ///
    /// - Parameter includeDownloads: Also check for downloads and failed downloads when applying a partial listing.
    func localTransferOccupyingLocation(
        of metadata: SendableItemMetadata,
        includeDownloads: Bool = false,
        in db: Database
    ) throws -> ItemMetadataRecord? {
        let columns = ItemMetadataRecord.Columns.self
        let downloadStatuses = [Status.inDownload, .downloading, .downloadError].map(\.rawValue)
        let download = columns.deleted == false
            && columns.isLockFileOfLocalOrigin == false
            && downloadStatuses.contains(columns.status)
        let upload = ItemMetadataRecord.retainsLocalUpload
        let occupiesLocation = includeDownloads ? upload || download : upload
        return try ItemMetadataRecord
            .filter(
                ItemMetadataRecord.hasLocation(serverUrl: metadata.serverUrl, fileName: metadata.fileName)
                    && columns.account == metadata.account
                    && columns.ocId != metadata.ocId
                    && occupiesLocation
            )
            .fetchRecord(db, logger: logger)
    }

    func containsPendingUpload(below path: String, account: String, in db: Database) throws -> Bool {
        let hasRow = try !ItemMetadataRecord
            .filter(
                ItemMetadataRecord.Columns.account == account
                    && ItemMetadataRecord.hasServerUrl(equalTo: path, includingDescendants: true)
                    && ItemMetadataRecord.retainsLocalUpload
            )
            .isEmpty(db)
        return try hasRow || pathsOfHeldNewItems(in: db).contains { $0.hasPrefix(path + "/") }
    }

    func claimedConflictCopyOcIds(account: String, in db: Database) throws -> Set<String> {
        let candidates = try conflictCopyReceiptCandidates(account: account, in: db)
        return Set(candidates.compactMap { $0.uploadRecovery?.conflictCopyReceipt?.ocId })
    }

    /// Whether this is what the server made of a new file that macOS has no answer about, see "A new file whose answer was lost" in <doc:ModifyingAnItem>.
    func isCopyOfUnansweredCreation(_ file: SendableItemMetadata, in db: Database) throws -> Bool {
        guard !file.directory, let path = account.filesRootRelativePath(for: file.remotePath())?.precomposedStringWithCanonicalMapping else { return false }
        let attempts = try PendingCreateUploadRecord
            .filter(Column("account") == account.ncKitAccount && UnsentEditRecord.identifiers.contains(Column("itemIdentifier")))
            .fetchAll(db)
        return try attempts.contains { attempt in
            guard account.filesRootRelativePath(for: attempt.remotePath)?.precomposedStringWithCanonicalMapping == path else { return false }
            // The version that attempt was to replace, or the contents it sent.
            let isReplaced = attempt.baseOcId == file.ocId && attempt.baseEtag == file.etag
            let listed = CreateUploadChecksum.listed(metadata: file, responseBody: nil)?.checksums ?? []
            guard isReplaced || listed.contains(attempt.checksum.lowercased()) else { return false }
            // Canceled, the server's copy is all there is to see of it.
            return try itemMetadata(ocId: attempt.itemIdentifier, in: db)?.deleted != false
                && PendingDecisionRecord.fetchOne(db, key: attempt.itemIdentifier)?.cancellation != .cancelled
        }
    }

    private func conflictCopyReceiptCandidates(account: String, in db: Database) throws -> [ItemMetadataRecord] {
        let columns = ItemMetadataRecord.Columns.self
        return try ItemMetadataRecord
            .filter(
                columns.account == account
                    && columns.status == Status.uploadConflictCopy.rawValue
                    && columns.deleted == false
                    && columns.session != nil
            )
            .fetchRecords(db, logger: logger)
    }

    /// Find local copies whose upload receipts identify the listed server files. Skip IDs claimed by more than one copy.
    func pendingConflictCopiesByServerId(account: String, for serverIdsWithoutLiveRecords: Set<String>, in db: Database) throws -> [String: ItemMetadataRecord] {
        guard !serverIdsWithoutLiveRecords.isEmpty else { return [:] }
        let copies = try conflictCopyReceiptCandidates(account: account, in: db)
        let receiptMatches = copies.compactMap { copy -> (acceptedOcId: String, copy: ItemMetadataRecord)? in
            guard let acceptedOcId = copy.uploadRecovery?.conflictCopyReceipt?.ocId, serverIdsWithoutLiveRecords.contains(acceptedOcId) else { return nil }
            return (acceptedOcId, copy)
        }
        return Dictionary(grouping: receiptMatches, by: \.acceptedOcId).compactMapValues { $0.count == 1 ? $0.first?.copy : nil }
    }

    // MARK: - Writing

    /// Persist `metadata`, evicting any other live row at its logical address first.
    func insertItemMetadata(_ metadata: SendableItemMetadata, in db: Database) throws {
        guard !metadata.ocId.isEmpty else {
            logger.error("Refusing to persist item metadata with empty ocId.", [.name: metadata.fileName, .url: metadata.serverUrl])
            return
        }
        try evictLogicalDuplicates(of: metadata, in: db)
        try ItemMetadataRecord(metadata).upsertRow(db)
        logger.debug("Added item metadata.", [.item: metadata.ocId, .name: metadata.fileName, .url: metadata.serverUrl])
    }

    func renameItemMetadata(ocId: String, newServerUrl: String, newFileName: String, in db: Database) throws {
        guard var itemMetadata = try itemMetadata(ocId: ocId, in: db) else {
            logger.error("Could not find an item with ocID \(ocId) to rename to \(newFileName)")
            return
        }

        let oldFileName = itemMetadata.fileName
        let oldServerUrl = itemMetadata.serverUrl

        itemMetadata.updateLocation(serverUrl: newServerUrl, fileName: newFileName)
        itemMetadata.fileNameView = newFileName
        itemMetadata.lockToken = nil
        // Stamped, so a listing of the new parent started before the move does not take the row for one it never returned.
        itemMetadata.syncTime = Date()

        try itemMetadata.upsertRow(db)

        logger.debug("Renamed item \(oldFileName) to \(newFileName), moved from serverUrl: \(oldServerUrl) to serverUrl: \(newServerUrl)")
    }
}
