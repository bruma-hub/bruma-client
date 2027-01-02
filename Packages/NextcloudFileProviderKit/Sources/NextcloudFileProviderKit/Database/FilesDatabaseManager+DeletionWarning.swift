//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB

///
/// What the rules of the system's deletion alert read from folder items.
///
/// The rules are declared in the `Info.plist` of the extension under `NSFileProviderUserInteractions`, and the system evaluates them before a deletion. Every folder item carries the limit and the number of files known below it.
///
extension FilesDatabaseManager {
    /// The number of files known below a folder, counted no further than `maximum`.
    func knownFileCount(below folder: SendableItemMetadata, atMost maximum: Int) -> Int {
        let url = fullServerPathUrl(for: folder)
        return database.read("Could not count the files below a directory.", [.url: url]) { db in
            var count = 0
            for location in [ItemMetadataRecord.hasServerUrl(equalTo: url, includingDescendants: false), ItemMetadataRecord.hasServerUrl(below: url)] where count < maximum {
                count += try ItemMetadataRecord.filter(Self.isCountedFile && location).limit(maximum - count).fetchCount(db)
            }
            return count
        } ?? 0
    }

    private static var isCountedFile: SQLExpression {
        ItemMetadataRecord.Columns.directory == false && ItemMetadataRecord.Columns.deleted == false
            && ItemMetadataRecord.Columns.isLockFileOfLocalOrigin == false
    }

    /// - Returns: Whether folders have to be handed to the system again.
    func setDeletionWarningLimit(_ limit: Int) -> Bool {
        domainDefaults.deletionWarningLimit = limit
        return reportFoldersForNewDeletionWarningLimit()
    }

    /// Have every folder handed over again, if the limit the folders were handed over with is another one.
    @discardableResult
    func reportFoldersForNewDeletionWarningLimit() -> Bool {
        let limit = domainDefaults.deletionWarningLimit
        guard domainDefaults.reportedDeletionWarningLimit != limit else { return false }
        let stamped = database.write("Could not report the folders with the new limit of the deletion alert.") { db in
            let folders = ItemMetadataRecord.filter(ItemMetadataRecord.Columns.directory == true && ItemMetadataRecord.Columns.deleted == false)
            return try Self.stampForAnotherReport(folders, in: db)
        }
        guard let stamped else { return false }
        domainDefaults.reportedDeletionWarningLimit = limit
        return stamped > 0
    }

    /// Have the rows handed to the system again, because what it reads from them changed without them.
    static func stampForAnotherReport(_ items: QueryInterfaceRequest<ItemMetadataRecord>, in db: Database) throws -> Int {
        // A row which a batch of changes delivered has no mark, and only a marked row is reported wherever it is.
        // The two marks keep what the check for unseen changes makes of a row without one.
        let unmarked = items.filter(ItemMetadataRecord.reportedRevisionColumn == nil)
        try unmarked.filter(ReportedMark.hasVersionOfOwnUpload)
            .updateAll(db, ItemMetadataRecord.reportedRevisionColumn.set(to: ItemMetadataRecord.otherStateReportedRevision))
        try unmarked.updateAll(db, ItemMetadataRecord.reportedRevisionColumn.set(to: ReportedMark.unseen))
        return try items.updateAll(db, ItemMetadataRecord.Columns.syncTime.set(to: Date().timeIntervalSinceReferenceDate))
    }

    /// Have `handler` told of files which change what the folders above them count.
    func whenFolderCountsChange(_ handler: @escaping @Sendable (Set<String>) -> Void) {
        folderCountHandler.withLock { $0 = handler }
    }

    func folderCountsChanged(byFiles identifiers: Set<String>) {
        guard !identifiers.isEmpty else { return }
        folderCountHandler.withLock { $0 }?(identifiers)
    }

    /// A batch of changes marks nothing, so the folders above a file without a mark may not count it yet.
    func folderCountsChanged(byUnmarkedFilesIn items: [SendableItemMetadata]) {
        let files = items.filter { !$0.directory }.map(\.ocId)
        guard !files.isEmpty else { return }
        let unmarked = database.read("Could not look for files which were never marked.") { db in
            try files.chunked(into: MetadataDatabase.inClauseChunkSize).flatMap { chunk in
                try ItemMetadataRecord
                    .filter(chunk.contains(ItemMetadataRecord.Columns.ocId) && ItemMetadataRecord.reportedRevisionColumn == nil)
                    .select(ItemMetadataRecord.Columns.ocId, as: String.self)
                    .fetchAll(db)
            }
        } ?? []
        folderCountsChanged(byFiles: Set(unmarked))
    }

    /// A move changes the counts above the new location. For a folder, one file below it leads there.
    func folderCountsChanged(byMoving item: SendableItemMetadata) {
        guard item.directory else { return folderCountsChanged(byFiles: [item.ocId]) }
        let url = fullServerPathUrl(for: item)
        let file = database.read("Could not find a file below a directory.", [.url: url]) { db in
            try ItemMetadataRecord
                .filter(Self.isCountedFile && ItemMetadataRecord.hasServerUrl(equalTo: url, includingDescendants: true))
                .select(ItemMetadataRecord.Columns.ocId, as: String.self)
                .fetchOne(db)
        } ?? nil
        folderCountsChanged(byFiles: file.map { [$0] } ?? [])
    }
}
