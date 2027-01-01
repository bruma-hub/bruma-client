//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudFileProviderXPC

/// Items that wait for the user because somebody deleted them, or their folder, on the server.
extension FilesDatabaseManager {
    /// A folder that was created again has another identifier, so macOS has to learn where the items in it are now.
    ///
    /// - Returns: `false` if neither the folder nor that could be recorded.
    ///
    func recordFolderCreatedAgain(_ folder: SendableItemMetadata) -> Bool {
        database.write("Could not record a folder that was created again.", [.item: folder.ocId], durability: .full) { db in
            try rows.insertItemMetadata(folder, in: db)
            let items = ItemMetadataRecord
                .filter(ItemMetadataRecord.Columns.account == account.ncKitAccount && ItemMetadataRecord.Columns.deleted == false)
                .filter(ItemMetadataRecord.hasServerUrl(equalTo: folder.remotePath(), includingDescendants: false))
                .select(ItemMetadataRecord.Columns.ocId, as: String.self)
            for ocId in try items.fetchAll(db) {
                try db.cachedStatement(sql: Self.markUnreportedSQL).execute(arguments: [ItemMetadataRecord.otherStateReportedRevision, Date().timeIntervalSinceReferenceDate, ocId])
            }
            return true
        } ?? false
    }

    /// macOS offers an edited file under its identifier as a new one after the server deleted it, and as a change once the server has it again. It repeats only the last offer.
    func forgetFailureOfOtherOffer(than change: OfferedChange) throws {
        let other: SyncOperationKind
        switch change.operation.kind {
            case .create: other = .modify
            case .modify where change.contents != nil: other = .create
            default: return
        }
        guard openFailures(of: other).contains(where: { $0.itemIdentifier == change.operation.item.rawValue }) else { return }
        _ = try removeFailure(of: .init(kind: other, item: change.operation.item))
    }

    /// The failures of what exists only on this Mac: of a new item, or of an edit. A deletion on the server says nothing about it. Once macOS no longer has the item, ``openFailuresOfItemsDeletedWithoutNotice()`` ends the failure.
    static var concernsUnsentContents: SQLExpression {
        OpenFailureRecord.Columns.operation == SyncOperationKind.create.rawValue
            || (OpenFailureRecord.Columns.operation == SyncOperationKind.modify.rawValue && UnsentEditRecord.identifiers.contains(OpenFailureRecord.Columns.itemIdentifier))
    }

    /// The questions the server's state can answer, each with the row of the edited file. Without one, macOS offered the item as a new one.
    func questionsAboutDeletions() -> [(question: PendingDecisionRecord, row: SendableItemMetadata?)] {
        database.read("Could not read the questions about deletions.") { db in
            try PendingDecisionRecord.aboutDeletions.fetchAll(db).map { question in
                let isEdit = question.operation == SyncOperationKind.modify.rawValue
                let row = isEdit ? try rows.itemMetadata(ocId: question.itemIdentifier, in: db)?.metadata : nil
                return (question, row?.deleted == false ? row : nil)
            }
        } ?? []
    }

    /// Record a folder as if it was in the server's trash.
    func recordTrashedOnThisMac(_ ocId: String, named name: String, from originalLocation: String) -> SendableItemMetadata? {
        database.write("Could not record a folder as trashed on this Mac.", [.item: ocId], durability: .full) { db -> SendableItemMetadata? in
            let now = Date()
            // Like a name in the server's trash, which no other item has.
            let nameInTrash = "\(name).d\(Int(now.timeIntervalSince1970))"
            guard try placement.renameDirectoryAndPropagateToChildren(ocId: ocId, newServerUrl: account.trashUrl, newFileName: nameInTrash, in: db) != nil,
                  var folder = try rows.itemMetadata(ocId: ocId, in: db)
            else { return nil }
            try folder.updateChanges(db) {
                $0.trashbinFileName = name
                $0.trashbinOriginalLocation = originalLocation
                $0.trashbinDeletionTime = now
            }
            return folder.metadata
        } ?? nil
    }

    /// End a question the server settled, unless the user answered it or it is about another change meanwhile.
    func endQuestion(_ question: PendingDecisionRecord) throws {
        try database.write(durability: .full) { db in
            guard let current = try PendingDecisionRecord.fetchOne(db, key: question.itemIdentifier),
                  current.revision == question.revision, !current.allowsUploadAgain
            else { return }
            try current.delete(db)
        }
    }

    /// Whether the item has an edit that was held because the server no longer has the file, with or without its question.
    func waitsAfterDeletion(_ identifier: String) -> Bool {
        database.read("Could not read whether an edit waits for the user.", [.item: identifier]) { db in
            try !OpenFailureRecord
                .filter(OpenFailureRecord.Columns.itemIdentifier == identifier && OpenFailureRecord.Columns.kind == SyncFailureKind.deletedOnServer.rawValue)
                .isEmpty(db)
        } ?? false
    }

    /// The changes whose question the server settled, and that macOS still holds.
    func settledDeletions() -> [OpenFailureRecord] {
        database.read("Could not read the changes the server settled.") { db in
            let asked = try PendingDecisionRecord.select(Column("itemIdentifier"), as: String.self).fetchSet(db)
            return try OpenFailureRecord
                .filter(OpenFailureRecord.Columns.kind == SyncFailureKind.deletedOnServer.rawValue)
                .fetchAll(db)
                .filter { !asked.contains($0.itemIdentifier) }
        } ?? []
    }
}

extension PendingDecisionRecord {
    static var aboutDeletions: QueryInterfaceRequest<PendingDecisionRecord> {
        filter(isAboutDeletion)
    }

    static var isAboutDeletion: SQLExpression { [QuestionSituation.fileDeletedThere, .folderDeletedThere].map(\.rawValue).contains(Column("situation")) }

    /// Whether the server's state settled the question about an edit. A listing that has the file again changes its row, and the restore of a folder in the Trash asks for the edit by itself.
    static func isSettled(_ row: SendableItemMetadata) -> Bool {
        row.isTrashed || (row.status != Status.uploadAwaitingReconciliation.rawValue && !row.isPendingConflictCopy)
    }
}

extension ItemRows {
    /// An edit went into another item, which macOS gets in place of this one. The row says so until macOS got it, and what the user allowed is done.
    func retireItem(_ ocId: String, uploadedAs uploaded: SendableItemMetadata, digest: String, in db: Database) throws {
        guard ocId != uploaded.ocId, var item = try itemMetadata(ocId: ocId, in: db) else { return }
        try item.updateChanges(db) {
            $0.retirePendingUpload(at: Date())
            $0.session = CompletedUpload(ocId: uploaded.ocId, digest: digest, etag: uploaded.etag).session
        }
        try PendingDecisionRecord.deleteOne(db, key: ocId)
    }

    /// The paths of new items that wait for the user, and of canceled uploads. No row keeps their folders.
    func pathsOfHeldNewItems(in db: Database) throws -> [String] {
        try PendingDecisionRecord
            .filter(PendingDecisionRecord.isAboutDeletion || PendingDecisionRecord.isCancelledUpload)
            .select(Column("path"), as: String?.self)
            .fetchAll(db)
            .compactMap { path in path.map { account.davFilesUrl + "/" + $0 } }
    }
}
