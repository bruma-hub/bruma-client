//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudFileProviderXPC

extension FilesDatabaseManager {
    /// The search for changes found the item, but could not hand it over.
    static func handOver(of ocId: String) -> SyncOperation {
        SyncOperation(kind: .scan, item: .init(ocId))
    }

    ///
    /// Record items that were left out of what macOS got, because their folder is missing.
    ///
    /// Each is listed as a failure. It counts as not reported and changed now, so every later search for changes offers it again and asks for its folder.
    ///
    /// - Returns: `false` if that could not be written. Then the items must not be left out, because nobody would notice.
    ///
    func setAside(_ ocIds: [String], because reason: SyncFailureKind) -> Bool {
        database.write("Could not record items whose folder is missing.", [.name: "\(ocIds.count) item(s)"]) { db in
            let now = Date()
            for ocId in ocIds {
                try db.cachedStatement(sql: Self.markUnreportedSQL).execute(arguments: [ItemMetadataRecord.otherStateReportedRevision, now.timeIntervalSinceReferenceDate, ocId])
                // Removed meanwhile.
                guard db.changesCount > 0 else { continue }
                try insertFailureIfNew(reason, of: Self.handOver(of: ocId), at: now, in: db)
            }
            return true
        } ?? false
    }

    /// macOS gets these items now, so none of them is set aside any longer.
    func forgetSetAside(_ ocIds: [String]) {
        let known = Set(openFailures(of: .scan).map(\.itemIdentifier))
        for ocId in known.intersection(ocIds) {
            do {
                try record(.settled, to: Self.handOver(of: ocId), at: Date())
            } catch {
                logger.error("Could not remove the failure of an item that is handed over.", [.item: ocId, .error: error])
            }
        }
    }

    ///
    /// Items whose folder the database no longer has, with an unfinished upload or a failure. What was set aside counts only when the server cannot have the folder: any other item can be new to macOS.
    ///
    /// One is left when a folder is deleted while something in it is uploaded: the deletion spares the upload, and macOS does not tell what became of the edit.
    ///
    func itemsWithoutFolder() -> [String] {
        let setAside = openFailures(of: .scan).filter { [SyncFailureKind.folderMissing, .permanent].map(\.rawValue).contains($0.kind) }
        let failed = (setAside + openFailures(of: .modify)).map(\.itemIdentifier)
        return database.read("Could not look for items whose folder is missing.") { db in
            let unfinished = try ItemMetadataRecord.filter(ItemMetadataRecord.retainsLocalUpload).select(ItemMetadataRecord.Columns.ocId, as: String.self).fetchAll(db)
            return try Set(failed + unfinished).filter { try isWithoutFolder($0, in: db) }
        } ?? []
    }

    ///
    /// Forget an item without a folder which macOS no longer has, with its failures.
    ///
    /// Its row is removed instead of marked as deleted, so macOS is never told of a deletion. Should it send an edit after all, the item is looked up on the server like any unknown one.
    ///
    /// - Parameter edit: The edit of the item when macOS was asked about it.
    /// - Returns: Whether it was forgotten. An upload that still runs, other contents offered since, a folder that is back, or items that are awaited, keep it.
    ///
    func forgetItemWithoutFolder(_ ocId: String, edit: UnsentEditRecord?) -> Bool {
        guard !transfers.hasActiveItemModification(ocId: ocId) else { return false }
        return database.write("Could not forget an item whose folder is missing.", [.item: ocId]) { db in
            guard try !Self.isAwaitingImport(in: db), try isWithoutFolder(ocId, in: db), try UnsentEditRecord.fetchOne(db, key: ocId) == edit else { return false }
            try ItemMetadataRecord.deleteOne(db, key: ocId)
            try endEdit(ofItem: ocId, settlesRow: false, in: db)
            try removeFailures(ofItems: [ocId], in: db)
            return true
        } ?? false
    }

    ///
    /// Forget the files never downloaded which were to be taken out of the Trash into a folder the user deleted now, or into one below it.
    ///
    /// macOS sends nothing about such an item and shows it in the Trash again, so it is also told of its deletion. A file with an edit stays, and so does a folder, into which the user can have put something.
    ///
    /// - Returns: Whether there was one.
    ///
    func forgetNeverDownloaded(inDeletedFolder identifier: String) throws -> Bool {
        let isNeverDownloaded = OpenFailureRecord.Columns.operation == SyncOperationKind.modify.rawValue
            && OpenFailureRecord.Columns.kind == SyncFailureKind.neverDownloaded.rawValue
        guard try database.reading({ try !OpenFailureRecord.filter(isNeverDownloaded).isEmpty($0) }) else { return false }
        return try database.write(durability: .full) { db -> Bool in
            guard let folder = try rows.itemMetadata(ocId: identifier, in: db)?.metadata, folder.directory else { return false }
            // In the Trash, the folder keeps where it was, which the failures name.
            let place: String? = folder.isTrashed ? folder.trashbinOriginalLocation : account.filesRootRelativePath(for: folder.remotePath())
            guard let place, !place.isEmpty else { return false }
            var forgotten: [String] = []
            for failure in try OpenFailureRecord.filter(isNeverDownloaded).fetchAll(db) where failure.path?.hasPrefix(place + "/") == true {
                let ocId = failure.itemIdentifier
                guard !transfers.hasActiveItemModification(ocId: ocId),
                      try UnsentEditRecord.fetchOne(db, key: ocId) == nil,
                      let item = try rows.itemMetadata(ocId: ocId, in: db)?.metadata, item.isTrashed, !item.directory, !item.retainsLocalUpload
                else { continue }
                try ItemMetadataRecord.filter(key: ocId).updateAll(db, ItemMetadataRecord.Columns.deleted.set(to: true))
                try db.cachedStatement(sql: Self.markUnreportedSQL).execute(arguments: [ItemMetadataRecord.otherStateReportedRevision, Date().timeIntervalSinceReferenceDate, ocId])
                forgotten.append(ocId)
            }
            try removeFailures(ofItems: forgotten, in: db)
            return !forgotten.isEmpty
        }
    }

    func isWithoutFolder(_ ocId: String, in db: Database) throws -> Bool {
        guard let row = try rows.itemMetadata(ocId: ocId, in: db) else { return true }
        // A deletion and a folder that waits to be placed again are decided by the search for changes.
        guard !row.deleted, !row.isAtHoldingPath, row.serverUrl != account.trashUrl, !account.davResponseForms(of: account.davFilesUrl).contains(row.serverUrl) else { return false }
        return try rows.parentDirectoryMetadataForItem(row, in: db)?.deleted != false
    }
}
