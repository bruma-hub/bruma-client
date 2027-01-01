//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import GRDB
import NextcloudFileProviderXPC

extension FilesDatabaseManager {
    func trashedItemMetadatas(account: Account) -> [SendableItemMetadata] {
        database.read("Could not fetch the trashed item metadata.", [.account: account.ncKitAccount]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.account == account.ncKitAccount
                        && ItemMetadataRecord.hasServerUrl(equalTo: account.trashUrl, includingDescendants: true)
                )
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        } ?? []
    }

    /// Add what the server lists in a folder of the Trash and no row stands for yet. No live row is changed.
    ///
    /// - Returns: The added items, or `nil` when the folder is no longer at `path`.
    func addUnknownItems(_ listed: [SendableItemMetadata], toTrashedFolder ocId: String, at path: String) throws -> [SendableItemMetadata]? {
        try database.write(durability: .full) { db -> [SendableItemMetadata]? in
            guard let folder = try rows.itemMetadata(ocId: ocId, in: db)?.metadata, !folder.deleted, folder.directory, folder.hasSameRemotePath(as: path) else { return nil }
            let stored = try ItemMetadataRecord
                .filter(ItemMetadataRecord.Columns.account == folder.account && ItemMetadataRecord.hasServerUrl(equalTo: path, includingDescendants: false))
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
                .filter { !$0.deleted }

            var added: [SendableItemMetadata] = []
            for item in listed {
                // A row with the name but without the identifier or file ID can only be the item as this Mac made it.
                let isHere = stored.contains {
                    $0.ocId == item.ocId || $0.isNamed(byFileId: item.fileId) || $0.fileName.precomposedStringWithCanonicalMapping == item.fileName.precomposedStringWithCanonicalMapping
                }
                // A live row in another folder is the item macOS already has.
                guard !isHere, try rows.itemMetadata(ocId: item.ocId, in: db)?.deleted != false else { continue }
                try rows.insertItemMetadata(item, in: db)
                added.append(item)
            }
            return added
        }
    }

    /// The edits refused in the Trash which wait, apart by whether the database still has their items there.
    func editsRefusedInTrash() -> (inTrash: [OpenFailureRecord], takenOut: [OpenFailureRecord]) {
        database.read("Could not read which edits were made in the Trash.") { db in
            let edits = try OpenFailureRecord
                .filter(OpenFailureRecord.Columns.kind == SyncFailureKind.inTrash.rawValue && OpenFailureRecord.Columns.operation == SyncOperationKind.modify.rawValue)
                .fetchAll(db)
            let inTrash = try edits.filter { try rows.itemMetadata(ocId: $0.itemIdentifier, in: db)?.isTrashed == true }
            return (inTrash, edits.filter { !inTrash.contains($0) })
        } ?? ([], [])
    }

    /// The items whose upload failed, while macOS was told that nothing is left to do.
    func uploadsWithoutFailure() -> [String] {
        let failed = OpenFailureRecord
            .filter([SyncOperationKind.modify, .create].map(\.rawValue).contains(OpenFailureRecord.Columns.operation))
            .select(OpenFailureRecord.Columns.itemIdentifier)
        return database.read("Could not read which uploads failed.") { db in
            try ItemMetadataRecord
                .filter(ItemMetadataRecord.Columns.account == account.ncKitAccount && ItemMetadataRecord.hasPendingUpload)
                .filter([Status.uploadError.rawValue, Status.uploadAwaitingReconciliation.rawValue].contains(ItemMetadataRecord.Columns.status))
                .filter(!failed.contains(ItemMetadataRecord.Columns.ocId) && !PendingDecisionRecord.identifiersOfCancelledUploads.contains(ItemMetadataRecord.Columns.ocId))
                .fetchRecords(db, logger: logger)
                .map(\.ocId)
        } ?? []
    }
}
