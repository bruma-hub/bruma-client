//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB

/// Gives a folder and everything below it another path, in the caller's transaction.
struct FolderPlacement: Sendable {
    let rows: ItemRows
    let logger: FileProviderLogger

    /// The character between a parked directory's name and its identifier in its holding name, doubled when the directory was already deleted.
    static let holdingNameSeparator = "\u{1}"

    private static let moveSQL = """
    UPDATE \(ItemMetadataRecord.databaseTableName)
    SET serverUrl = ?, normalizedServerUrl = ?, normalizedFileName = ?, syncTime = MAX(syncTime, ?)
    WHERE ocId = ?
    """

    ///
    /// Put `incoming`, a directory about to be written, at its location without mixing up the contents of folders.
    ///
    /// Descendants are found by their path, so a location holds at most one directory row. Any other directory stored at the
    /// location, live or deleted, is parked first, and a stored row of `incoming` at another location then moves there with
    /// its own descendants. A deleted stored row leaves its deleted descendants, and everything below them, behind, so each is
    /// written again where the server lists it; a row parked while live counts as live. A deleted stored row that shares its
    /// location with a live directory moves alone, because its descendants cannot be told apart from that directory's, so its
    /// own live descendants, such as pending uploads and local lock files, stay with that directory.
    ///
    /// - Returns: The descendants of `incoming` that moved with it.
    ///
    func placeDirectory(_ incoming: any ItemMetadata, in db: Database) throws -> [SendableItemMetadata] {
        guard incoming.directory, incoming.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue else {
            return []
        }

        try parkDirectories(at: incoming.serverUrl, fileName: incoming.fileName, otherThan: incoming.ocId, in: db)

        guard let stored = try rows.directoryMetadata(ocId: incoming.ocId, in: db), !stored.hasSameLocation(as: incoming) else {
            return []
        }

        let parkedWhileLive = stored.fileName.hasSuffix(Self.holdingNameSeparator + stored.ocId) && !stored.fileName.hasSuffix(Self.holdingNameSeparator + Self.holdingNameSeparator + stored.ocId)
        let countsAsLive = !stored.deleted || parkedWhileLive

        let movesAlone = try !countsAsLive && ItemMetadataRecord
            .filter(
                ItemMetadataRecord.hasLocation(serverUrl: stored.serverUrl, fileName: stored.fileName)
                    && ItemMetadataRecord.Columns.directory == true
                    && ItemMetadataRecord.Columns.deleted == false
                    && ItemMetadataRecord.Columns.ocId != stored.ocId
            )
            .fetchCount(db) > 0

        guard !movesAlone else {
            try rows.renameItemMetadata(ocId: incoming.ocId, newServerUrl: incoming.serverUrl, newFileName: incoming.fileName, in: db)
            try ReportedMark.setUnseen(incoming.ocId, in: db)
            return []
        }

        try ReportedMark.setUnseen(incoming.ocId, in: db)
        return try renameDirectoryAndPropagateToChildren(ocId: incoming.ocId, newServerUrl: incoming.serverUrl, newFileName: incoming.fileName, includingDeleted: countsAsLive, in: db) ?? []
    }

    ///
    /// Move every other directory stored at a location, with its descendants, to a name of its own and mark it deleted.
    ///
    /// The parked row keeps its descendants together, so if the server lists that folder again somewhere else, it moves there
    /// with only its own contents. Nothing is parked when the directory `ocId` is already stored at the location, because
    /// the descendants of the two directories cannot then be told apart.
    ///
    func parkDirectories(at serverUrl: String, fileName: String, otherThan ocId: String, in db: Database) throws {
        guard try ItemMetadataRecord.filter(key: ocId).filter(ItemMetadataRecord.hasLocation(serverUrl: serverUrl, fileName: fileName)).fetchCount(db) == 0 else {
            return
        }

        let occupants = try ItemMetadataRecord
            .filter(
                ItemMetadataRecord.hasLocation(serverUrl: serverUrl, fileName: fileName)
                    && ItemMetadataRecord.Columns.directory == true
                    && ItemMetadataRecord.Columns.ocId != ocId
            )
            .fetchRecords(db, logger: logger)

        for occupant in occupants {
            // A folder is parked before its successor is written, so what was chosen for the name is marked to pass to it here.
            if !occupant.deleted {
                try db.execute(sql: "UPDATE itemMetadata SET keepChoice = -keepChoice WHERE ocId = ? AND keepChoice > 0", arguments: [occupant.ocId])
            }
            let separator = occupant.deleted ? Self.holdingNameSeparator + Self.holdingNameSeparator : Self.holdingNameSeparator
            _ = try renameDirectoryAndPropagateToChildren(ocId: occupant.ocId, newServerUrl: occupant.serverUrl, newFileName: occupant.fileName + separator + occupant.ocId, in: db)

            try ItemMetadataRecord
                .filter(key: occupant.ocId)
                .updateAll(db, ItemMetadataRecord.Columns.deleted.set(to: true), ItemMetadataRecord.Columns.syncTime.set(to: Date().timeIntervalSinceReferenceDate))

            logger.info("Parked a directory whose location another directory takes.", [.item: occupant.ocId, .name: occupant.fileName, .url: occupant.serverUrl])
        }
    }

    func renameDirectoryAndPropagateToChildren(
        ocId: String, newServerUrl: String, newFileName: String, includingDeleted: Bool = true, in db: Database
    ) throws -> [SendableItemMetadata]? {
        guard let directoryMetadata = try rows.directoryMetadata(ocId: ocId, in: db) else {
            logger.error("Could not find a directory with ocID \(ocId), cannot proceed with recursive renaming.", [.item: ocId])
            return nil
        }

        let oldItemServerUrl = directoryMetadata.serverUrl
        let oldItemFilename = directoryMetadata.fileName
        let oldDirectoryServerUrl = oldItemServerUrl + "/" + oldItemFilename
        let newDirectoryServerUrl = newServerUrl + "/" + newFileName
        let descendants = try ItemMetadataRecord
            .filter(
                ItemMetadataRecord.Columns.account == directoryMetadata.account
                    && ItemMetadataRecord.hasServerUrl(equalTo: oldDirectoryServerUrl, includingDescendants: true)
            )
            .fetchRecords(db, logger: logger)

        // A deleted folder that stays behind keeps everything below it, so every moved row still has its parent.
        let pathsLeftBehind = includingDeleted ? [] : descendants.filter { $0.deleted && $0.directory }.map { $0.serverUrl + "/" + $0.fileName }
        let childItemResults = includingDeleted ? descendants : descendants.filter { child in
            !child.deleted && !pathsLeftBehind.contains { child.serverUrl == $0 || child.serverUrl.hasPrefix($0 + "/") }
        }

        try rows.renameItemMetadata(ocId: ocId, newServerUrl: newServerUrl, newFileName: newFileName, in: db)
        logger.debug("Renamed root renaming directory from \"\(oldDirectoryServerUrl)\" to \"\(newDirectoryServerUrl)\".", [.item: ocId])

        var movedChildren: [SendableItemMetadata] = []
        movedChildren.reserveCapacity(childItemResults.count)

        // Only the location is written: writing a whole row costs several times as much, and a large folder holds up every other write.
        let move = try db.cachedStatement(sql: Self.moveSQL)

        // Parents first: a trigger pins a row moved below a pinned folder, which its parent has to be by then.
        for var childItem in childItemResults.sorted(by: { $0.serverUrl.utf8.count < $1.serverUrl.utf8.count }) {
            let movedServerUrl = childItem.serverUrl.replacingOccurrences(
                of: oldDirectoryServerUrl, with: newDirectoryServerUrl
            )
            // The row keeps its parent, its name and its lock token, which the server keeps by file ID, so the system sees no change.
            let unchangedSince = try ReportedMark.revision(ocId: childItem.ocId, in: db)
            childItem.updateLocation(serverUrl: movedServerUrl, fileName: childItem.fileName)
            childItem.syncTime = Date()
            try move.execute(arguments: [movedServerUrl, childItem.normalizedServerUrl, childItem.normalizedFileName, childItem.syncTime.timeIntervalSinceReferenceDate, childItem.ocId])
            if let unchangedSince {
                try ReportedMark.carry(ocId: childItem.ocId, unchangedSince: unchangedSince, in: db)
            }
            movedChildren.append(childItem.metadata)
        }

        logger.debug("Moved \(movedChildren.count) items below the renamed directory.", [.item: ocId])

        return movedChildren
    }
}
