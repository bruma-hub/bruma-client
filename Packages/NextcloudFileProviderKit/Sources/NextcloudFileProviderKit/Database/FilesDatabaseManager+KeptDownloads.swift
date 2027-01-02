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

/// What the user chose for an item apart from what its folder says, stored in `itemMetadata.keepChoice`.
enum KeepChoice: Int {
    case asTheFolder = 0
    /// Left out of a kept folder.
    case leftOut = 1
    /// Left out because it was kept and was moved into a left out folder. A move into a kept folder ends this.
    case leftOutByMove = 2
    /// Kept by choice inside a left out folder.
    case keptWithin = 3
}

/// The pin and the choice of a row.
struct KeepState: Sendable {
    var isKept = false
    var choice = KeepChoice.asTheFolder.rawValue
}

/// An "Always Keep Downloaded" which runs and can still be canceled.
struct RunningKeep: Sendable {
    let id = UUID()
    let item: String
    /// What was kept and left out at and below the item when it was chosen.
    var before: [String: KeepState]
    /// The items chosen or released since, which canceling this leaves as they are.
    var later = Set<String>()
}

extension FilesDatabaseManager {
    static let unlistedKeptFolderTable = "unlistedKeptFolder"
    private static let isLeftOutSQL = "keepChoice != 0 AND keepChoice IN (1, 2)"
    private static var choice: Column { Column("keepChoice") }

    private func itemsAtAndBelow(_ record: ItemMetadataRecord) -> QueryInterfaceRequest<ItemMetadataRecord> {
        let below = ItemMetadataRecord.hasServerUrl(equalTo: fullServerPathUrl(for: record.metadata), includingDescendants: true)
        return ItemMetadataRecord.filter(record.directory ? ItemMetadataRecord.Columns.ocId == record.ocId || below : ItemMetadataRecord.Columns.ocId == record.ocId)
    }

    /// Whether the nearest folder above which says anything keeps what it holds.
    private func isHeldFromAbove(_ record: ItemMetadataRecord, in db: Database) throws -> Bool {
        guard record.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue else { return false }
        var cursor = record.metadata
        while let parent = try rows.parentDirectoryMetadataForItem(cursor, in: db) {
            if parent.keepDownloaded { return true }
            if try isLeftOut(parent.ocId, in: db) { return false }
            cursor = parent.metadata
        }
        return try rows.itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue, in: db)?.keepDownloaded == true
    }

    private func isBelowLeftOut(_ record: ItemMetadataRecord, in db: Database) throws -> Bool {
        var cursor = record.metadata
        while let parent = try rows.parentDirectoryMetadataForItem(cursor, in: db) {
            if parent.keepDownloaded { return false }
            if try isLeftOut(parent.ocId, in: db) { return true }
            cursor = parent.metadata
        }
        return false
    }

    private func isLeftOut(_ ocId: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM itemMetadata WHERE ocId = ? AND keepChoice IN (1, 2)", arguments: [ocId]) == true
    }

    /// Whether the user left this item out of a kept folder. macOS is then told not to follow the folder.
    func isLeftOut(_ ocId: String) -> Bool {
        database.read("Could not look up whether an item is left out.", [.item: ocId]) { db in
            try isLeftOut(ocId, in: db)
        } ?? false
    }

    // MARK: - Choosing, and taking a choice back

    /// Note what canceling has to put back. The caller ends this with ``endKeep(_:)`` or ``cancelKeep(_:)``.
    func beginKeep(of item: SendableItemMetadata) throws -> UUID {
        let running = runningKeeps.withLock { $0 }
        let before = try database.reading { db in
            guard let record = try rows.itemMetadata(ocId: item.ocId, in: db) else { throw ErrorPolicy.error(for: .database) }
            let marked = itemsAtAndBelow(record)
                .filter(ItemMetadataRecord.Columns.keepDownloaded == true || Self.choice != 0)
                .select(ItemMetadataRecord.Columns.ocId, ItemMetadataRecord.Columns.keepDownloaded, Self.choice)
            var states = try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, marked).map { row -> (String, KeepState) in
                (row["ocId"], KeepState(isKept: row["keepDownloaded"], choice: row["keepChoice"]))
            })
            // What another running keep pinned so far is no state to go back to, unless it was chosen since. The oldest knows best, so it comes last.
            let atAndBelow = try identifiers(atAndBelow: item.ocId, in: db)
            for other in running.reversed() {
                var chosenSince = Set<String>()
                for ocId in other.later {
                    try chosenSince.formUnion(identifiers(atAndBelow: ocId, in: db))
                }
                for ocId in try identifiers(atAndBelow: other.item, in: db).intersection(atAndBelow).subtracting(chosenSince) {
                    states[ocId] = other.before[ocId]
                }
            }
            return states
        }
        let keep = RunningKeep(item: item.ocId, before: before)
        runningKeeps.withLock { $0.append(keep) }
        return keep.id
    }

    /// The keep finished. Those which began before it and still run leave its item as it is. Nothing happens if it was canceled.
    func endKeep(_ id: UUID) {
        runningKeeps.withLock { running in
            guard let index = running.firstIndex(where: { $0.id == id }) else { return }
            let item = running.remove(at: index).item
            for earlier in running.indices.prefix(index) {
                running[earlier].later.insert(item)
            }
        }
    }

    /// Put back what was kept and left out before, without undoing what was chosen since or what another running keep chose. What a kept folder above holds stays kept.
    func cancelKeep(_ id: UUID) throws {
        let (canceled, others) = runningKeeps.withLock { running -> (RunningKeep?, [RunningKeep]) in
            guard let index = running.firstIndex(where: { $0.id == id }) else { return (nil, []) }
            let canceled = running.remove(at: index)
            // As if it had never been chosen.
            for earlier in running.indices.prefix(index) {
                running[earlier].later.remove(canceled.item)
            }
            return (canceled, running)
        }
        guard let canceled else { return }
        try database.write(durability: .full) { db in
            guard let record = try rows.itemMetadata(ocId: canceled.item, in: db) else { return }
            // A later choice for this item or a folder above it decides.
            var cursor = record.metadata
            var atAndAbove = [record.ocId, NSFileProviderItemIdentifier.rootContainer.rawValue]
            while let parent = try rows.parentDirectoryMetadataForItem(cursor, in: db) {
                atAndAbove.append(parent.ocId)
                cursor = parent.metadata
            }
            guard canceled.later.isDisjoint(with: atAndAbove) else { return }

            let all = try identifiers(atAndBelow: canceled.item, in: db)
            var untouched = Set<String>()
            for ocId in canceled.later.union(others.map(\.item)) where all.contains(ocId) {
                try untouched.formUnion(identifiers(atAndBelow: ocId, in: db))
            }
            for ocId in all.subtracting(untouched) {
                let state = canceled.before[ocId] ?? KeepState()
                try ItemMetadataRecord.filter(key: ocId).updateAll(db, Self.choice.set(to: state.choice))
                try ItemMetadataRecord.filter(key: ocId).updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: state.isKept))
                if !state.isKept {
                    try endListing(of: ocId, in: db)
                }
            }

            if try !isLeftOut(record.ocId, in: db), try isHeldFromAbove(record, in: db) {
                try ItemMetadataRecord.filter(key: record.ocId).updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: true))
            }
            try completeKeptSubtrees(atAndBelow: record.ocId, in: db)
        }
    }

    /// What arrived in a kept folder while it was chosen is kept as well, and the folder is listed again so that it is downloaded.
    private func completeKeptSubtrees(atAndBelow ocId: String, in db: Database) throws {
        guard let record = try rows.itemMetadata(ocId: ocId, in: db) else { return }
        let folders = try itemsAtAndBelow(record)
            .filter(ItemMetadataRecord.Columns.directory == true && ItemMetadataRecord.Columns.keepDownloaded == true && ItemMetadataRecord.Columns.deleted == false)
            .fetchRecords(db, logger: logger)
            .sorted { $0.normalizedServerUrl.utf8.count < $1.normalizedServerUrl.utf8.count }
        var completed = Set<String>()
        for folder in folders {
            // A folder directly in one which is done is done, unless a left out folder above separates them.
            let path = folder.normalizedServerUrl + "/" + folder.normalizedFileName
            if completed.contains(folder.normalizedServerUrl) {
                completed.insert(path)
                continue
            }
            completed.insert(path)
            _ = try keepWhatIsNotLeftOut(below: folder.metadata, in: db)
            try db.execute(sql: "INSERT INTO \(Self.unlistedKeptFolderTable) (ocId) SELECT ?1 WHERE NOT EXISTS (SELECT 1 FROM \(Self.unlistedKeptFolderTable) WHERE ocId = ?1)", arguments: [folder.ocId])
        }
    }

    private func identifiers(atAndBelow ocId: String, in db: Database) throws -> Set<String> {
        guard let record = try rows.itemMetadata(ocId: ocId, in: db) else { return [] }
        return try itemsAtAndBelow(record).select(ItemMetadataRecord.Columns.ocId, as: String.self).fetchSet(db)
    }

    /// With `isKeep`, the keep of this item itself is what is noted, which its own cancellation still takes back.
    private func noteChoice(for ocId: String, isKeep: Bool) {
        runningKeeps.withLock { running in
            for index in running.indices where !isKeep || running[index].item != ocId {
                running[index].later.insert(ocId)
            }
        }
    }

    /// The user chooses to keep an item: what was left out at or below it is not any more. For a folder, ``beginKeeping(_:)`` does this and records it to be listed.
    func chooseToKeep(_ item: SendableItemMetadata) throws {
        try database.write(durability: .full) { try chooseToKeep(item, in: $0) }
        noteChoice(for: item.ocId, isKeep: true)
    }

    private func chooseToKeep(_ item: SendableItemMetadata, keepingChoices: Bool = false, in db: Database) throws {
        guard let record = try rows.itemMetadata(ocId: item.ocId, in: db) else { throw ErrorPolicy.error(for: .database) }
        if !keepingChoices {
            try itemsAtAndBelow(record).filter(Self.choice != 0).updateAll(db, Self.choice.set(to: KeepChoice.asTheFolder.rawValue))
        }
        if try isBelowLeftOut(record, in: db) {
            try ItemMetadataRecord.filter(key: record.ocId).updateAll(db, Self.choice.set(to: KeepChoice.keptWithin.rawValue))
        }
        try ItemMetadataRecord.filter(key: record.ocId).updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: true))
    }

    /// Pin everything below a folder which is not left out and not in a left out folder.
    ///
    /// - Returns: The items which are kept now.
    private func keepWhatIsNotLeftOut(below folder: SendableItemMetadata, in db: Database) throws -> [SendableItemMetadata] {
        let path = fullServerPathUrl(for: folder)
        let below = ItemMetadataRecord.filter(ItemMetadataRecord.hasServerUrl(equalTo: path, includingDescendants: true))
        let leftOut = try below.filter(sql: Self.isLeftOutSQL).fetchRecords(db, logger: logger)
        let leftOutIdentifiers = Set(leftOut.map(\.ocId))
        let leftOutFolders = Set(leftOut.filter(\.directory).map { $0.normalizedServerUrl + "/" + $0.normalizedFileName })
        func isInLeftOutFolder(_ record: ItemMetadataRecord) -> Bool {
            guard !leftOutFolders.isEmpty else { return false }
            var url = record.normalizedServerUrl[...]
            while url.count > path.count {
                if leftOutFolders.contains(String(url)) { return true }
                guard let slash = url.lastIndex(of: "/") else { break }
                url = url[..<slash]
            }
            return false
        }
        let kept = try below.fetchRecords(db, logger: logger).filter { !leftOutIdentifiers.contains($0.ocId) && !isInLeftOutFolder($0) }
        for chunk in kept.filter({ !$0.keepDownloaded }).map(\.ocId).chunked(into: MetadataDatabase.inClauseChunkSize) {
            try ItemMetadataRecord.filter(chunk.contains(ItemMetadataRecord.Columns.ocId))
                .updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: true))
        }
        return kept.map { record in
            var metadata = record.metadata
            metadata.keepDownloaded = true
            return metadata
        }
    }

    /// For an item which is made again with another identifier.
    func carryKeepChoice(from oldIdentifier: String, to newIdentifier: String) throws {
        try database.write(durability: .full) { db in
            try db.execute(
                sql: "UPDATE itemMetadata SET keepChoice = (SELECT ABS(keepChoice) FROM itemMetadata WHERE ocId = ?1) WHERE ocId = ?2 AND EXISTS (SELECT 1 FROM itemMetadata WHERE ocId = ?1)",
                arguments: [oldIdentifier, newIdentifier]
            )
        }
    }

    /// Record that a folder is kept downloaded and not listed yet, in one transaction.
    ///
    /// - Parameter keepingChoices: What was left out below the folder stays left out.
    func beginKeeping(_ folder: SendableItemMetadata, keepingChoices: Bool = false) throws {
        try database.write(durability: .full) { db in
            try chooseToKeep(folder, keepingChoices: keepingChoices, in: db)
            // A new pin starts over, without what an earlier one reported.
            try endListing(of: folder.ocId, in: db)
            try db.execute(sql: "INSERT INTO \(Self.unlistedKeptFolderTable) (ocId) VALUES (?)", arguments: [folder.ocId])
        }
        noteChoice(for: folder.ocId, isKeep: true)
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
            // The user can have left something out while it was listed.
            return try keepWhatIsNotLeftOut(below: folder, in: db)
        }
    }

    /// Unpin an item with all below it, in one transaction, so that no listing runs between the parts. In a kept folder the item is then left out.
    func stopKeeping(_ item: SendableItemMetadata) throws {
        try database.write(durability: .full) { db in
            guard let record = try rows.itemMetadata(ocId: item.ocId, in: db) else { throw ErrorPolicy.error(for: .database) }
            let released = try itemsAtAndBelow(record).select(ItemMetadataRecord.Columns.ocId, as: String.self).fetchAll(db)
            let wereKept = try itemsAtAndBelow(record).filter(ItemMetadataRecord.Columns.keepDownloaded == true && ItemMetadataRecord.Columns.ocId != record.ocId)
                .select(ItemMetadataRecord.Columns.ocId, as: String.self).fetchAll(db)
            for ocId in released {
                try ItemMetadataRecord.filter(key: ocId).filter(ItemMetadataRecord.Columns.keepDownloaded == true)
                    .updateAll(db, ItemMetadataRecord.Columns.keepDownloaded.set(to: false))
                try ItemMetadataRecord.filter(key: ocId).filter(Self.choice != 0).updateAll(db, Self.choice.set(to: KeepChoice.asTheFolder.rawValue))
                try endListing(of: ocId, in: db)
            }
            if try isHeldFromAbove(record, in: db) {
                try ItemMetadataRecord.filter(key: record.ocId).updateAll(db, Self.choice.set(to: KeepChoice.leftOut.rawValue))
                // A writer which read one of these as kept must not keep it again. Like what is left out by a move, it is kept again by a move into a kept folder.
                for ocId in wereKept {
                    try ItemMetadataRecord.filter(key: ocId).updateAll(db, Self.choice.set(to: KeepChoice.leftOutByMove.rawValue))
                }
            }
        }
        noteChoice(for: item.ocId, isKeep: false)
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
            // A child which is left out stays unpinned, and is not listed for the pin.
            let subfolders = try children.filter(ItemMetadataRecord.Columns.directory == true && ItemMetadataRecord.Columns.e2eEncrypted == false && ItemMetadataRecord.Columns.keepDownloaded == true)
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
                WHERE child.directory AND NOT child.keepDownloaded AND child.keepChoice NOT IN (1, 2) AND NOT child.deleted AND NOT child.e2eEncrypted AND child.ocId != '\(NSFileProviderItemIdentifier.rootContainer.rawValue)'
            )
            SELECT item.ocId, item.serverUrl, item.fileName, item.directory FROM held CROSS JOIN \(items) AS item ON item.normalizedServerUrl = held.path
            WHERE NOT item.keepDownloaded AND item.keepChoice NOT IN (1, 2) AND \(isMissing)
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
