//  SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB

/// What is known about the items the user keeps downloaded.
struct KeptDownloadsStatus: Equatable, Sendable {
    var hasKeptItems: Bool
    /// True while a pinned folder, or a folder below one, was not listed to the end. Then the missing files are not all of them.
    var isListing: Bool
    /// True while a folder below a pin cannot be read. Its files are not among the missing ones.
    var hasUnreadableFolders: Bool
    /// The files, and packages, whose current contents are not on this Mac.
    var missingFiles: [String]
}

extension FilesDatabaseManager {
    static let unlistedKeptFolderTable = "unlistedKeptFolder"

    /// Record that a folder is kept downloaded and not listed yet, in one transaction.
    func beginKeeping(_ folder: SendableItemMetadata) throws {
        try database.write(durability: .full) { db in
            guard var record = try rows.itemMetadata(ocId: folder.ocId, in: db) else { throw ErrorPolicy.error(for: .database) }
            record.keepDownloaded = true
            try record.upsertRow(db)
            // A new pin starts over, without what an earlier one reported.
            try endListing(of: folder.ocId, in: db)
            try db.execute(sql: "INSERT INTO \(Self.unlistedKeptFolderTable) (ocId) VALUES (?)", arguments: [folder.ocId])
        }
    }

    /// Undo ``beginKeeping(_:)`` for a folder which could not be listed at all, unless the user unpinned it meanwhile.
    func abandonKeeping(_ folder: SendableItemMetadata, wasKept: Bool) throws {
        try database.write(durability: .full) { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM \(Self.unlistedKeptFolderTable) WHERE ocId = ?", arguments: [folder.ocId]) != nil else { return }
            if !wasKept {
                try ItemMetadataRecord.filter(key: folder.ocId).updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: false))
            }
            try endListing(of: folder.ocId, in: db)
        }
    }

    /// Mark what the database knows below a folder as kept, unless the user unpinned the folder meanwhile.
    ///
    /// - Returns: The items below it which are kept now.
    func keepKnownDescendants(of folder: SendableItemMetadata) throws -> [SendableItemMetadata] {
        try database.write(durability: .full) { db in
            guard try rows.itemMetadata(ocId: folder.ocId, in: db)?.keepDownloaded == true else { return [] }
            let below = ItemMetadataRecord.filter(ItemMetadataRecord.hasServerUrl(equalTo: fullServerPathUrl(for: folder), includingDescendants: true))
            try below.filter(ItemMetadataRecord.Columns.keepDownloaded == false)
                .updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: true))
            return try below.fetchRecords(db, logger: logger).map(\.metadata)
        }
    }

    /// Unpin an item with all below it, and cut the pins above it, in one transaction, so that no listing runs between the parts.
    func stopKeeping(_ item: SendableItemMetadata) throws -> Item.FragmentationOutcome {
        try database.write(durability: .full) { db in
            guard let record = try rows.itemMetadata(ocId: item.ocId, in: db) else { throw ErrorPolicy.error(for: .database) }
            var released = [record.ocId]
            if record.directory {
                let below = ItemMetadataRecord.filter(ItemMetadataRecord.hasServerUrl(equalTo: fullServerPathUrl(for: record.metadata), includingDescendants: true))
                released += try below.select(ItemMetadataRecord.Columns.ocId, as: String.self).fetchAll(db)
            }
            for ocId in released {
                try ItemMetadataRecord.filter(key: ocId).filter(ItemMetadataRecord.Columns.keepDownloaded == true)
                    .updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: false))
                try endListing(of: ocId, in: db)
            }
            return try fragmentPins(above: record.metadata, in: db)
        }
    }

    ///
    /// Walk the parent chain of an item, pinning every child beside the chain which is not pinned yet, then unpinning every pinned ancestor.
    ///
    func fragmentPins(above item: SendableItemMetadata, in db: Database) throws -> Item.FragmentationOutcome {
        var ancestors = [SendableItemMetadata]()
        var cousins = [SendableItemMetadata]()
        var cursor = item
        while let parent = try rows.parentDirectoryMetadataForItem(cursor, in: db)?.metadata, parent.keepDownloaded {
            let children = try ItemMetadataRecord
                .filter(ItemMetadataRecord.hasServerUrl(equalTo: fullServerPathUrl(for: parent), includingDescendants: false))
                .fetchRecords(db, logger: logger)
            cousins += children.map(\.metadata).filter { $0.ocId != cursor.ocId && !$0.keepDownloaded }
            ancestors.append(parent)
            cursor = parent
        }
        for (items, isKept) in [(cousins, true), (ancestors, false)] {
            for item in items {
                try ItemMetadataRecord.filter(key: item.ocId).updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: isKept))
            }
        }
        return Item.FragmentationOutcome(unpinnedAncestors: ancestors, newlyPinnedCousins: cousins)
    }

    /// End the record of a folder which is not to be listed. One in the Trash keeps it, to be listed after a restore.
    func discardListing(of ocId: String) throws {
        try database.write(durability: .full) { db in
            if let record = try rows.itemMetadata(ocId: ocId, in: db), record.keepDownloaded, !record.deleted, record.metadata.serverUrl.hasPrefix(account.trashUrl) {
                return
            }
            try endListing(of: ocId, in: db)
        }
    }

    private func endListing(of ocId: String, in db: Database) throws {
        let table = Self.unlistedKeptFolderTable
        if try Bool.fetchOne(db, sql: "SELECT isUnreadable FROM \(table) WHERE ocId = ?", arguments: [ocId]) == true {
            try removeReadingFailure(ofFolder: ocId, in: db)
        }
        try db.execute(sql: "DELETE FROM \(table) WHERE ocId = ?", arguments: [ocId])
    }

    /// A folder which is deleted or in the Trash is no problem any more, and is asked about without waiting until it is due.
    func endReportsOfGoneFolders() throws {
        let gone = try database.reading { db in
            try Row.fetchAll(db, sql: """
            SELECT folder.ocId, IFNULL(item.deleted, 1) AS isDeleted FROM \(Self.unlistedKeptFolderTable) AS folder LEFT JOIN \(ItemMetadataRecord.databaseTableName) AS item ON item.ocId = folder.ocId
            WHERE folder.isUnreadable AND (IFNULL(item.deleted, 1) OR instr(item.serverUrl, ?) = 1)
            """, arguments: [account.trashUrl])
        }
        guard !gone.isEmpty else { return }
        try database.write(durability: .full) { db in
            for row in gone {
                let ocId: String = row["ocId"]
                let isDeleted: Bool = row["isDeleted"]
                if isDeleted {
                    try endListing(of: ocId, in: db)
                } else {
                    // In the Trash it stays to be listed, after a restore.
                    try removeReadingFailure(ofFolder: ocId, in: db)
                    try db.execute(sql: "UPDATE \(Self.unlistedKeptFolderTable) SET attempts = 0, answers = 0, retryAfter = 0, isUnreadable = 0 WHERE ocId = ?", arguments: [ocId])
                }
            }
        }
    }

    /// Try the folder again later. A failure of the server's address says nothing about the folder, so it does not lengthen the wait.
    ///
    /// - Parameter isAnswer: Whether the server answered about this folder, which an outage or a maintenance does not.
    /// - Returns: Whether the folder counts as one which cannot be read: at once if the server refuses it, otherwise from the third answer.
    @discardableResult
    func postponeListing(of ocId: String, isFolderFailure: Bool, isAnswer: Bool, isRefused: Bool, at date: Date) throws -> Bool {
        try database.write(durability: .full) { db in
            let table = Self.unlistedKeptFolderTable
            guard let record = try Row.fetchOne(db, sql: "SELECT attempts, answers, isUnreadable FROM \(table) WHERE ocId = ?", arguments: [ocId]) else { return false }
            let attempts: Int = record["attempts"]
            let earlierAnswers: Int = record["answers"]
            let answers = earlierAnswers + (isAnswer ? 1 : 0)
            let wasUnreadable: Bool = record["isUnreadable"]
            let delay = isFolderFailure ? min(30 * pow(2, Double(min(attempts, 10))), 900) : 30
            let isUnreadable = wasUnreadable || (isAnswer && (isRefused || answers >= 3))
            try db.execute(
                sql: "UPDATE \(table) SET attempts = ?, answers = ?, retryAfter = ?, isUnreadable = ? WHERE ocId = ?",
                arguments: [attempts + (isFolderFailure ? 1 : 0), answers, date.addingTimeInterval(delay).timeIntervalSinceReferenceDate, isUnreadable, ocId]
            )
            return isUnreadable
        }
    }

    /// The folders to list now, those never tried first. It only reads, as it runs at every check.
    func keptFoldersDue(at date: Date) throws -> [String] {
        try database.reading { db in
            try String.fetchAll(db, sql: """
            SELECT folder.ocId FROM \(Self.unlistedKeptFolderTable) AS folder LEFT JOIN \(ItemMetadataRecord.databaseTableName) AS item ON item.ocId = folder.ocId
            WHERE folder.retryAfter <= ? AND (item.ocId IS NULL OR instr(item.serverUrl, ?) != 1)
            ORDER BY folder.retryAfter, folder.rowid
            """, arguments: [date.timeIntervalSinceReferenceDate, account.trashUrl])
        }
    }

    /// The folder, if it is still to be listed.
    func keptFolder(_ ocId: String) throws -> SendableItemMetadata? {
        try database.reading { db in
            guard let record = try rows.itemMetadata(ocId: ocId, in: db), record.keepDownloaded, record.directory, !record.deleted, !record.e2eEncrypted,
                  !record.metadata.serverUrl.hasPrefix(account.trashUrl)
            else { return nil }
            return record.metadata
        }
    }

    /// Whether no other run reads the folder now. Then the caller has to end its claim.
    func claimListing(of ocId: String) -> Bool {
        keptListingsUnderWay.withLock { $0.insert(ocId).inserted }
    }

    func endClaim(of ocId: String) {
        keptListingsUnderWay.withLock { _ = $0.remove(ocId) }
    }

    /// Mark what the folder holds as kept, record its subfolders as not listed, and close the folder.
    ///
    /// - Returns: The subfolders.
    func finishListing(of folder: SendableItemMetadata) throws -> [String] {
        try database.write(durability: .full) { db in
            // The user can have unpinned it while it was read.
            guard let record = try rows.itemMetadata(ocId: folder.ocId, in: db), record.keepDownloaded else {
                try endListing(of: folder.ocId, in: db)
                return []
            }
            let children = ItemMetadataRecord.filter(
                ItemMetadataRecord.hasServerUrl(equalTo: fullServerPathUrl(for: record.metadata), includingDescendants: false) && ItemMetadataRecord.Columns.deleted == false
            )
            try children.filter(ItemMetadataRecord.Columns.keepDownloaded == false)
                .updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: true))
            try ItemMetadataRecord.filter(key: folder.ocId).updateAll(db, ItemMetadataRecord.Columns.visitedDirectory.set(to: true))
            let subfolders = try children.filter(ItemMetadataRecord.Columns.directory == true && ItemMetadataRecord.Columns.e2eEncrypted == false)
                .select(ItemMetadataRecord.Columns.ocId, as: String.self)
                .fetchAll(db)
                .filter { $0 != folder.ocId }
            for ocId in subfolders {
                try db.execute(sql: "INSERT OR IGNORE INTO \(Self.unlistedKeptFolderTable) (ocId) VALUES (?)", arguments: [ocId])
            }
            try endListing(of: folder.ocId, in: db)
            return subfolders
        }
    }

    func keptDownloads() throws -> KeptDownloadsStatus {
        try database.reading { try keptDownloads(in: $0) }
    }

    /// Every query here grows with what is kept, never with its square.
    func keptDownloads(in db: Database) throws -> KeptDownloadsStatus {
        let items = ItemMetadataRecord.databaseTableName
        let isMissing = "(item.downloaded = 0 OR item.contentsOutdated) AND NOT item.deleted AND NOT item.isLockFileOfLocalOrigin AND NOT item.e2eEncrypted"
        var found = [String: Row]()
        for sql in [
            "SELECT item.ocId, item.serverUrl, item.fileName, item.directory FROM \(items) AS item WHERE item.keepDownloaded AND \(isMissing)",
            // What a kept folder holds is kept also before it is marked, and so is what an unmarked folder in it holds. CROSS JOIN has the folders, not all items, drive the query.
            """
            WITH RECURSIVE held(path) AS (
                SELECT CASE ocId WHEN '\(NSFileProviderItemIdentifier.rootContainer.rawValue)' THEN normalizedServerUrl ELSE normalizedServerUrl || '/' || normalizedFileName END
                FROM \(items) WHERE keepDownloaded AND directory AND NOT deleted
                UNION
                SELECT child.normalizedServerUrl || '/' || child.normalizedFileName FROM held CROSS JOIN \(items) AS child ON child.normalizedServerUrl = held.path
                WHERE child.directory AND NOT child.keepDownloaded AND NOT child.deleted AND NOT child.e2eEncrypted AND child.ocId != '\(NSFileProviderItemIdentifier.rootContainer.rawValue)'
            )
            SELECT item.ocId, item.serverUrl, item.fileName, item.directory FROM held CROSS JOIN \(items) AS item ON item.normalizedServerUrl = held.path
            WHERE NOT item.keepDownloaded AND \(isMissing)
            """
        ] {
            for row in try Row.fetchAll(db, sql: sql) {
                found[row["ocId"]] = row
            }
        }
        let missing = found.compactMap { ocId, row in isAwaited(row) ? ocId : nil }

        func isOpen(unreadable: Bool) throws -> Bool {
            try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM \(Self.unlistedKeptFolderTable) AS folder CROSS JOIN \(items) AS item ON item.ocId = folder.ocId
            WHERE folder.isUnreadable = ? AND item.keepDownloaded AND item.directory AND NOT item.deleted AND NOT item.e2eEncrypted AND instr(item.serverUrl, ?) != 1)
            """, arguments: [unreadable, account.trashUrl]) == true
        }

        let hasKeptItems = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM \(items) WHERE keepDownloaded AND NOT deleted AND instr(serverUrl, ?) != 1)", arguments: [account.trashUrl]
        ) == true
        return try KeptDownloadsStatus(
            hasKeptItems: hasKeptItems, isListing: isOpen(unreadable: false), hasUnreadableFolders: isOpen(unreadable: true), missingFiles: missing
        )
    }

    /// Whether macOS can download this row as one item.
    private func isAwaited(_ row: Row) -> Bool {
        let serverUrl: String = row["serverUrl"]
        let name: String = row["fileName"]
        let isDirectory: Bool = row["directory"]
        guard !serverUrl.hasPrefix(account.trashUrl), !isLockFileName(name) else { return false }
        let folders = serverUrl.dropFirst(account.davFilesUrl.count).split(separator: "/")
        guard !folders.contains(where: { SendableItemMetadata.isPackageName(String($0)) }) else { return false }
        return !isDirectory || SendableItemMetadata.isPackageName(name)
    }
}
