//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudFileProviderXPC

/// That an item has contents which no current file of the server is known to have. It lasts longer than any failure or question about them, and the item can have no row of its own.
struct UnsentEditRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "unsentEdit"

    enum Columns {
        static let itemIdentifier = Column("itemIdentifier")
        static let offer = Column("offer")
    }

    let itemIdentifier: String
    /// The last offer of the contents. How an earlier one ended says nothing about these. Empty if an earlier store did not know it.
    let offer: String

    static var identifiers: QueryInterfaceRequest<String> { select(Columns.itemIdentifier, as: String.self) }
}

extension FilesDatabaseManager {
    // MARK: - Reading

    /// If that cannot be read, an edit nobody offered, which nothing ends.
    func unsentEdit(of identifier: String) -> UnsentEditRecord? {
        database.read("Could not find out whether an item has an edit that was not uploaded.", [.item: identifier]) { try UnsentEditRecord.fetchOne($0, key: identifier) }
            ?? UnsentEditRecord(itemIdentifier: identifier, offer: "unreadable")
    }

    func hasUnsentEdit(_ identifier: String) -> Bool { unsentEdit(of: identifier) != nil }

    /// Whether the item has an edit which this change does not bring. Whatever becomes of the change, the edit stays listed.
    func holdsEdit(missingIn change: OfferedChange) throws -> Bool {
        guard change.contents == nil, change.operation.kind == .modify else { return false }
        return try database.reading { try UnsentEditRecord.exists($0, key: change.operation.item.rawValue) }
    }

    /// Whether macOS offered other contents of the item since. How this change ended says nothing about those.
    func isOutdated(_ change: OfferedChange) throws -> Bool {
        guard change.contents != nil else { return false }
        return try database.reading { try UnsentEditRecord.fetchOne($0, key: change.operation.item.rawValue).map { $0.offer != change.id } ?? false }
    }

    /// The edits that are neither listed as a failure nor held for a question: they are being uploaded, or macOS interrupted that.
    func unsentEditsWithoutFailure() -> [UnsentEditRecord] {
        database.read("Could not read the edits without a failure.") { db in
            let listed = OpenFailureRecord.filter(OpenFailureRecord.isAboutContents).select(OpenFailureRecord.Columns.itemIdentifier, as: String.self)
            return try UnsentEditRecord.filter(!listed.contains(UnsentEditRecord.Columns.itemIdentifier)).fetchAll(db)
        } ?? []
    }

    /// An earlier store did not say whether these items have an edit.
    func assumedEdits() -> [UnsentEditRecord] {
        database.read("Could not read which edits an earlier store can have.") { try UnsentEditRecord.filter(UnsentEditRecord.isAssumed && !PendingDecisionRecord.identifiersOfCancelledUploads.contains(UnsentEditRecord.Columns.itemIdentifier)).fetchAll($0) } ?? []
    }

    /// The edits of the items that were below a folder when their rows were written. macOS can have them in another folder.
    func unsentEdits(recordedBelow folder: String) -> [UnsentEditRecord] {
        database.read("Could not read the edits below a folder.", [.item: folder]) { db in
            guard let row = try rows.itemMetadata(ocId: folder, in: db), row.directory else { return [] }
            return try UnsentEditRecord.filter(Self.identifiers(below: row.metadata).contains(UnsentEditRecord.Columns.itemIdentifier)).fetchAll(db)
        } ?? []
    }

    // MARK: - Begin

    /// Before anything is asked or sent for the change, so that every answer to a later one knows of it.
    func noteUnsentEdit(of change: OfferedChange) throws {
        guard change.contents != nil else { return }
        // What this Mac has now is not what it shared with the server.
        try forgetSyncedContents(ofItem: change.operation.item.rawValue)
        let edit = UnsentEditRecord(itemIdentifier: change.operation.item.rawValue, offer: change.id)
        // Written to the disk with the failure at the latest, before macOS gets an answer it does not repeat.
        try database.write(durability: .relaxed) { try edit.insert($0, onConflict: .replace) }
    }

    /// The same for an offer that was answered before it was looked at. Its failure can be stored late, after another offer.
    func noteUnsentEdit(ofFailed operation: SyncOperation, in db: Database) throws {
        guard operation.bringsContents, try UnsentEditRecord.fetchOne(db, key: operation.item.rawValue).map({ $0.offer < operation.offer }) ?? true else { return }
        try UnsentEditRecord(itemIdentifier: operation.item.rawValue, offer: operation.offer).insert(db, onConflict: .replace)
    }

    // MARK: - End

    /// The server has the contents of this change, or it is a new item without contents. Written to the disk, because nothing else ends the record of an item that macOS keeps.
    func settleUnsentEdit(of change: OfferedChange) throws {
        let isOver = change.contents == nil ? UnsentEditRecord.isAssumed : UnsentEditRecord.Columns.offer == change.id
        let ended = UnsentEditRecord.filter(key: change.operation.item.rawValue).filter(isOver)
        guard try database.reading({ try !ended.isEmpty($0) }) else { return }
        try database.write(durability: .full) { db in
            guard try ended.deleteAll(db) > 0 else { return }
            // The mark of a canceled upload belongs to the edit.
            try PendingDecisionRecord.filter(key: change.operation.item.rawValue).filter(PendingDecisionRecord.isCancelledUpload).deleteAll(db)
        }
    }

    ///
    /// End an edit with everything that waits for it. Only the user, macOS or the account can end it, see "Unsent edits" in <doc:MetadataDatabase>.
    ///
    /// - Parameter settlesRow: False if macOS asks for the deletion of the item now, which ends the row. After it said that it does not have the item, that can never come: the item can be back with its folder. A row that waits for a listing or as a new file, or without its folder, is always settled. A copy that may have arrived is listed as a file of its own.
    ///
    func endEdit(ofItem identifier: String, settlesRow: Bool, in db: Database) throws {
        try UnsentEditRecord.deleteOne(db, key: identifier)
        try OpenFailureRecord.filter(OpenFailureRecord.Columns.itemIdentifier == identifier && OpenFailureRecord.isAboutContents).deleteAll(db)
        try PendingDecisionRecord.deleteOne(db, key: identifier)
        guard var item = try rows.itemMetadata(ocId: identifier, in: db), !item.deleted, item.requiresSourceVerificationForMutation else { return }
        if try isWithoutFolder(identifier, in: db) {
            try ItemMetadataRecord.deleteOne(db, key: identifier)
        } else if item.isPendingConflictCopy || !item.isOnServer {
            try item.updateChanges(db) { $0.retirePendingUpload(at: Date()) }
        } else if settlesRow || item.requiresUploadListing {
            try item.updateChanges(db) { $0.settleUpload() }
        }
    }

    ///
    /// The same, unless macOS offered other contents since.
    ///
    /// - Parameter offer: The last one when the evidence was asked for. Nil if there was none.
    /// - Parameter asMacOSLacksIt: Whether the evidence is that macOS does not have the item or its contents, which does not count while items are awaited.
    /// - Returns: Whether the edit ended.
    ///
    func endEdit(ofItem identifier: String, offer: String?, settlesRow: Bool, asMacOSLacksIt: Bool = false) throws -> Bool {
        try database.write(durability: .full) { db in
            if asMacOSLacksIt, try Self.isAwaitingImport(in: db) { return false }
            guard try UnsentEditRecord.fetchOne(db, key: identifier)?.offer == offer else { return false }
            try endEdit(ofItem: identifier, settlesRow: settlesRow, in: db)
            return true
        }
    }

    /// The server has what macOS offered for the item.
    func endAdoptedEdit(ofItem identifier: String) throws {
        guard try database.reading({ try UnsentEditRecord.exists($0, key: identifier) }) else { return }
        _ = try database.write(durability: .full) { try UnsentEditRecord.deleteOne($0, key: identifier) }
    }

    /// The user deleted the item. Nothing is offered for it before macOS has the answer.
    func endEdit(ofDeletedItem identifier: String) throws {
        guard try database.reading({ try UnsentEditRecord.exists($0, key: identifier) }) else { return }
        try database.write(durability: .full) { try endEdit(ofItem: identifier, settlesRow: false, in: $0) }
    }
}

extension UnsentEditRecord {
    static var isAssumed: SQLExpression { Columns.offer == "" }
}

extension OpenFailureRecord {
    static var isAboutContents: SQLExpression { [SyncOperationKind.create, .modify].map(\.rawValue).contains(Columns.operation) }
}
