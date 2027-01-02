//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudKit

///
/// Lock state of items addressed by the raw location an application's lock file names.
///
/// These lookups find candidates through the normalized location index and then compare the stored `serverUrl` and `fileName` columns as they are, without Unicode normalization and without excluding deleted items, because lock file handling matches the name an application wrote byte for byte.
///
extension FilesDatabaseManager {
    /// The names of the files directly in a directory, without the lock files of this Mac.
    func fileNames(inDirectory serverUrl: String) -> [String] {
        database.read("Could not read the names of the files in a directory.", [.url: serverUrl]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: false)
                        && ItemMetadataRecord.Columns.directory == false
                        && ItemMetadataRecord.Columns.deleted == false
                        && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == false
                )
                .select(ItemMetadataRecord.Columns.fileName, as: String.self)
                .fetchAll(db)
        } ?? []
    }

    /// The item stored at exactly this raw location, deleted or not. A live row wins over a deleted one.
    func itemMetadata(rawServerUrl: String, rawFileName: String) -> SendableItemMetadata? {
        database.read("Could not look up an item by its raw location.", [.url: rawServerUrl, .name: rawFileName]) { db in
            try rawLocationMatch(serverUrl: rawServerUrl, fileName: rawFileName, in: db)?.metadata
        } ?? nil
    }

    /// Store a lock acquired from the server on the item at the raw location.
    ///
    /// The ETag of a lock belongs to the version which was locked. It is stored only when that version has the contents of the row, because it would hide a newer one. Otherwise the next listing brings that version.
    ///
    /// - Parameter lockedItem: The item as the server lists it under the lock, when nobody else can write, or `nil` when it could not be read.
    /// - Returns: `false` when no item is stored there. Throws when the write fails.
    ///
    @discardableResult
    func applyLock(_ lock: NKLock, rawServerUrl: String, rawFileName: String, lockedItem: SendableItemMetadata?) throws -> Bool {
        try database.write(durability: .full) { db in
            guard var target = try rawLocationMatch(serverUrl: rawServerUrl, fileName: rawFileName, in: db) else {
                return false
            }

            target.lock = true
            target.lockOwner = lock.owner
            target.lockOwnerDisplayName = lock.ownerDisplayName
            target.lockOwnerEditor = lock.ownerEditor
            target.lockOwnerType = lock.ownerType.rawValue
            target.lockTime = lock.time
            // A timeout of 0 or less, which the reply parser adds to the time of the lock, means that it does not end.
            target.lockTimeOut = lock.timeOut.flatMap { end in lock.time.map { end > $0 } == false ? nil : end }

            if let lockedItem, target.etag.utf8.elementsEqual(lockedItem.etag.utf8) || target.hasSameContents(as: lockedItem, lockedVersion: ownLocks.lockedVersion(of: target.ocId)),
               case let etag = lock.etag ?? lockedItem.etag, !etag.utf8.elementsEqual(target.etag.utf8)
            {
                // LOCK changes server metadata, not file bytes. Keep the content version File Provider already knows while adopting the lock response's etag.
                if target.fileProviderContentVersion == nil {
                    target.fileProviderContentVersion = target.etag
                }

                target.etag = etag
            }

            target.lockToken = lock.token
            // Ensure token-dependent capabilities are published even if the etag is unchanged.
            target.syncTime = Date()

            try target.upsertRow(db)
            return true
        }
    }

    /// Remove every lock property from the item at the raw location.
    ///
    /// Returns `false` when no item is stored there. Throws when the write fails.
    ///
    @discardableResult
    func clearLock(rawServerUrl: String, rawFileName: String) throws -> Bool {
        try database.write(durability: .full) { db in
            guard var target = try rawLocationMatch(serverUrl: rawServerUrl, fileName: rawFileName, in: db) else {
                return false
            }

            ownLocks.forget(target.ocId)
            target.removeLock()
            // The unlock reaches the system through the working-set derivation, which only reports state newer than what it handed over.
            target.syncTime = Date()

            try target.upsertRow(db)
            return true
        }
    }

    /// Remove the locks that ended by themselves, so the next working-set derivation reports their items. A program's lock taken by this Mac is left to the program that has the document open.
    ///
    /// - Returns: When the next lock ends, or `nil` when none has an end.
    ///
    func clearEndedLocks() -> Date? {
        let now = lockEndSignal.now()
        let ends = database.read("Could not read the locks of others.") { db in
            try Self.foreignLocksWithEnd.fetchRecords(db, logger: logger).compactMap(\.lockTimeOut)
        } ?? []

        if ends.contains(where: { $0 <= now }) {
            database.write("Could not remove the locks that ended.") { db in
                for var item in try Self.foreignLocksWithEnd.filter(ItemMetadataRecord.Columns.lockTimeOut <= now.timeIntervalSinceReferenceDate).fetchRecords(db, logger: logger) {
                    item.removeLock()
                    item.syncTime = now
                    try item.upsertRow(db)
                }
            }
        }

        return ends.filter { $0 > now }.min()
    }

    private static var foreignLocksWithEnd: QueryInterfaceRequest<ItemMetadataRecord> {
        ItemMetadataRecord.filter(
            ItemMetadataRecord.Columns.lock == true
                && ItemMetadataRecord.Columns.lockTimeOut != nil
                && (ItemMetadataRecord.Columns.lockToken == nil || ItemMetadataRecord.Columns.lockOwnerType == NKLockType.user.rawValue)
                && ItemMetadataRecord.Columns.deleted == false
        )
    }

    private func rawLocationMatch(serverUrl: String, fileName: String, in db: Database) throws -> ItemMetadataRecord? {
        try ItemMetadataRecord
            .filter(ItemMetadataRecord.hasLocation(serverUrl: serverUrl, fileName: fileName))
            .filter(ItemMetadataRecord.Columns.serverUrl == serverUrl && ItemMetadataRecord.Columns.fileName == fileName)
            .order(ItemMetadataRecord.Columns.deleted, ItemMetadataRecord.Columns.ocId)
            .fetchRecord(db, logger: logger)
    }
}

private extension ItemMetadataRecord {
    mutating func removeLock() {
        lock = false
        lockOwner = nil
        lockOwnerDisplayName = nil
        lockOwnerEditor = nil
        lockOwnerType = nil
        lockTime = nil
        lockTimeOut = nil
        lockToken = nil
    }
}
