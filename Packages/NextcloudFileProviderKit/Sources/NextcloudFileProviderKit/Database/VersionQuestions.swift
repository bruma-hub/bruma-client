//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

// MARK: - Rules

extension VersionQuestionRecord {
    enum Reaction: Equatable {
        /// Nothing is left to do.
        case end
        case askAgain
        /// The server must still have every version the choice is about.
        case confirm
        /// Too late, because the user's version is already being kept.
        case ignore
    }

    /// Nil if the question does not have this choice.
    func reaction(to choice: QuestionChoice) -> Reaction? {
        let isAsked = progress == QuestionProgress.asked.rawValue
        return switch (QuestionSituation(rawValue: situation), choice) {
            case (.changedOnBothSides, .keepBoth), (.foundDifferent, .keepBoth), (.deletedHereChangedThere, .keep), (.deletedHereKeptBack, .keep), (.folderHoldsUnsentChanges, .keep): .end
            case (.changedOnBothSides, .askAgain), (.foundDifferent, .askAgain): progress == QuestionProgress.replacing.rawValue ? .askAgain : .ignore
            case (.changedOnBothSides, .keepMine), (.changedOnBothSides, .keepServers), (.foundDifferent, .keepMine), (.foundDifferent, .keepServers): isAsked ? .confirm : .ignore
            case (.deletedHereChangedThere, .deleteAnyway), (.deletedHereKeptBack, .deleteAnyway), (.folderHoldsUnsentChanges, .deleteAnyway): .confirm
            default: nil
        }
    }

    /// What the server has of one item now.
    struct ServerVersion: Equatable {
        let etag: String
        let digest: String?
    }

    enum Confirmation: Equatable {
        case unchanged
        case changed
        /// One of the versions is gone, or the server has the user's version in the item.
        case settled
    }

    /// - Parameters:
    ///   - item: Nil if the server does not have it anymore.
    ///   - copy: The same. Not used without a copy.
    func confirmation(item: ServerVersion?, copy: ServerVersion?) -> Confirmation {
        guard let item, copyIdentifier.isEmpty || copy != nil else { return .settled }
        let isSameCopy = copyIdentifier.isEmpty || copy?.etag == copyVersion
        if isSameCopy, item.etag == version {
            return .unchanged
        }
        return isSameCopy && !copyDigest.isEmpty && item.digest == copyDigest ? .settled : .changed
    }

    /// The question after the user's version was uploaded over the server's, or another edit was.
    func afterUpload(ofDigest digest: String?, version: String) -> VersionQuestionRecord {
        guard digest != copyDigest else {
            var question = self
            question.version = version
            question.progress = QuestionProgress.replaced.rawValue
            return question
        }
        return asked(again: version)
    }

    /// The storage gives it a revision and a date.
    ///
    /// - Parameter copy: What the copy has now, nil if it did not change. An edit counts as kept because of these two, so they always belong together.
    func asked(again version: String, copy: (version: String, digest: String)? = nil) -> VersionQuestionRecord {
        var question = self
        question.version = version
        question.copyVersion = copy?.version ?? copyVersion
        question.copyDigest = copy?.digest ?? copyDigest
        question.replacedDigest = nil
        question.progress = QuestionProgress.asked.rawValue
        question.revision = Self.newRevision
        return question
    }

    static let newRevision = 0
}

// MARK: - Storage

extension FilesDatabaseManager {
    /// Ask which version of a file the user wants, once its edit is on the server as a copy.
    func askAboutConflict(of item: SendableItemMetadata, keptAs copy: SendableItemMetadata, digest: String, situation: QuestionSituation, in db: Database) throws {
        try ask(VersionQuestionRecord(
            itemIdentifier: item.ocId,
            copyIdentifier: copy.ocId,
            situation: situation.rawValue,
            name: item.fileName,
            path: account.filesRootRelativePath(for: item.remotePath()),
            version: item.etag,
            copyName: copy.fileName,
            copyPath: account.filesRootRelativePath(for: copy.remotePath()),
            copyVersion: copy.etag,
            copyDigest: digest,
            revision: VersionQuestionRecord.newRevision,
            date: 0
        ), in: db)
    }

    func askAboutConflict(of item: SendableItemMetadata, keptAs copy: SendableItemMetadata, digest: String, situation: QuestionSituation) throws {
        try database.write(durability: .full) { try askAboutConflict(of: item, keptAs: copy, digest: digest, situation: situation, in: $0) }
    }

    /// Ask whether an item is deleted although the server has it as the user did not see it, or it is about to be lost with its replacement.
    func askAboutRefusedDeletion(of item: SendableItemMetadata, situation: QuestionSituation = .deletedHereChangedThere) throws {
        try database.write(durability: .full) { db in
            if item.directory {
                // It covers what is in the folder.
                try VersionQuestionRecord
                    .filter(VersionQuestionRecord.Columns.copyIdentifier == "")
                    .filter(Self.identifiers(below: item).contains(VersionQuestionRecord.Columns.itemIdentifier))
                    .deleteAll(db)
            }
            try ask(VersionQuestionRecord(
                itemIdentifier: item.ocId,
                copyIdentifier: "",
                situation: situation.rawValue,
                name: item.fileName,
                path: account.filesRootRelativePath(for: item.remotePath()),
                version: item.etag,
                revision: VersionQuestionRecord.newRevision,
                date: 0
            ), in: db)
        }
    }

    /// The same open question again keeps its revision.
    private func ask(_ question: VersionQuestionRecord, in db: Database) throws {
        // The account was removed, and the names of its files with it.
        guard !failureState.withLock({ $0.isErased }) else { throw ErrorPolicy.error(for: .database) }
        let earlier = try VersionQuestionRecord.fetchOne(db, key: question.key)
        if let earlier, earlier.version == question.version, earlier.copyVersion == question.copyVersion, earlier.copyDigest == question.copyDigest,
           earlier.progress == QuestionProgress.asked.rawValue
        {
            return
        }
        try dated(question, in: db).insert(db, onConflict: .replace)
    }

    /// An answer names only the item and the revision, so no other question of the item may have the same.
    private func dated(_ question: VersionQuestionRecord, at date: Date = Date(), in db: Database) throws -> VersionQuestionRecord {
        guard question.revision == VersionQuestionRecord.newRevision else { return question }
        let highest = try VersionQuestionRecord
            .filter(VersionQuestionRecord.Columns.itemIdentifier == question.itemIdentifier)
            .select(max(VersionQuestionRecord.Columns.revision), as: Int.self)
            .fetchOne(db)
        var dated = question
        dated.revision = PendingDecisionRecord.revision(after: highest, at: date)
        dated.date = date.timeIntervalSinceReferenceDate
        return dated
    }

    /// With the names and places the items have now.
    func pendingQuestion(_ question: VersionQuestionRecord, in db: Database) throws -> PendingQuestion {
        func current(_ identifier: String, _ name: String, _ path: String?) throws -> (name: String, path: String?) {
            guard let row = try rows.itemMetadata(ocId: identifier, in: db), !row.deleted else { return (name, path) }
            return (Item.filename(for: row), account.filesRootRelativePath(for: row.remotePath()))
        }
        let item = try current(question.itemIdentifier, question.name, question.path)
        var copy: KeptCopy?
        if !question.copyIdentifier.isEmpty {
            let place = try current(question.copyIdentifier, question.copyName, question.copyPath)
            let held = question.progress == QuestionProgress.replacing.rawValue ? try PendingDecisionRecord.fetchOne(db, key: question.itemIdentifier) : nil
            let isRefused = held?.contentsDigest == question.copyDigest
                && [QuestionSituation.notPermitted, .permanent].map(\.rawValue).contains(held?.situation)
            copy = KeptCopy(
                itemIdentifier: question.copyIdentifier, name: place.name, path: place.path, digest: question.copyDigest,
                replacedDigest: question.replacedDigest, progress: isRefused ? .refused : QuestionProgress(rawValue: question.progress) ?? .asked
            )
        }
        return PendingQuestion(
            itemIdentifier: question.itemIdentifier, situation: QuestionSituation(rawValue: question.situation) ?? .permanent, name: item.name, path: item.path,
            revision: question.revision, date: Date(timeIntervalSinceReferenceDate: question.date), heldDigest: nil, keptCopy: copy
        )
    }

    func versionQuestion(ofItem identifier: String, revision: Int) throws -> VersionQuestionRecord? {
        try database.reading { db in
            try VersionQuestionRecord
                .filter(VersionQuestionRecord.Columns.itemIdentifier == identifier && VersionQuestionRecord.Columns.revision == revision)
                .fetchOne(db)
        }
    }

    /// The questions about edits of an item that were kept as copies, the latest first.
    func versionQuestions(aboutCopiesOf identifier: String) throws -> [VersionQuestionRecord] {
        try database.reading { db in
            try VersionQuestionRecord
                .filter(VersionQuestionRecord.Columns.itemIdentifier == identifier && VersionQuestionRecord.Columns.copyIdentifier != "")
                .order(VersionQuestionRecord.Columns.date.desc)
                .fetchAll(db)
        }
    }

    /// The questions about copies that can have the edit of a waiting item, which a listing gave a name of its own.
    func versionQuestions(aboutCopiesLike waiting: SendableItemMetadata) throws -> [VersionQuestionRecord] {
        try database.reading { db in
            try VersionQuestionRecord.filter(VersionQuestionRecord.Columns.copyIdentifier != "").order(VersionQuestionRecord.Columns.date.desc).fetchAll(db)
        }.filter { question in
            question.path.map { account.davFilesUrl + "/" + $0 } == waiting.serverUrl + "/" + question.name
                && ConflictCopyName.isName(waiting.fileName, ofCopyOf: question.name)
        }
    }

    /// - Parameter next: Nil ends the question.
    /// - Returns: `false` if it was another one or gone meanwhile. Then nothing changes.
    func replace(_ question: VersionQuestionRecord, with next: VersionQuestionRecord?, at date: Date = Date()) throws -> Bool {
        try database.write(durability: .full) { db in
            guard try VersionQuestionRecord.fetchOne(db, key: question.key) == question else { return false }
            if let next {
                try dated(next, at: date, in: db).update(db)
            } else {
                try question.delete(db)
            }
            return true
        }
    }

    /// Record that the server has these contents in an item, for the questions whose item is being replaced. Until then they stay as they are.
    func recordUpload(into identifier: String, digest: () throws -> String?) throws {
        let isReplaced = VersionQuestionRecord.Columns.itemIdentifier == identifier && VersionQuestionRecord.Columns.progress == QuestionProgress.replacing.rawValue
        // Reading a file takes time.
        guard try database.reading({ try !VersionQuestionRecord.filter(isReplaced).isEmpty($0) }) else { return }
        let digest = try digest()
        try database.write(durability: .full) { db in
            guard let row = try rows.itemMetadata(ocId: identifier, in: db) else { return }
            for question in try VersionQuestionRecord.filter(isReplaced).fetchAll(db) {
                try dated(question.afterUpload(ofDigest: digest, version: row.etag), in: db).update(db)
            }
        }
    }

    // MARK: - Ends from outside

    /// One of the versions is deleted or in the Trash, so nothing is left to decide.
    func endVersionQuestions(ofItems identifiers: some Collection<String>, in db: Database) throws {
        for chunk in Array(identifiers).chunked(into: MetadataDatabase.inClauseChunkSize / 2) {
            _ = try VersionQuestionRecord
                .filter(chunk.contains(VersionQuestionRecord.Columns.itemIdentifier) || chunk.contains(VersionQuestionRecord.Columns.copyIdentifier))
                .deleteAll(db)
        }
    }

    /// The same after macOS deleted an item or put it in the Trash, with everything in it.
    func endVersionQuestions(after answer: ErrorPolicy.Answer, to operation: SyncOperation) throws {
        guard answer == .itemGone || (answer == .settled && operation.kind == .modify), !operation.concernsSystemContainer,
              try database.reading({ try !VersionQuestionRecord.all().isEmpty($0) })
        else { return }
        try database.write(durability: .full) { db in
            let row = try rows.itemMetadata(ocId: operation.item.rawValue, in: db)
            // The server can have refused to put it there.
            guard answer == .itemGone || row?.metadata.isTrashed == true else { return }
            try endVersionQuestions(ofItems: [operation.item.rawValue], in: db)
            guard let row, row.directory else { return }
            let isGone = answer == .itemGone ? ItemMetadataRecord.Columns.deleted == true : true.sqlExpression
            try endVersionQuestions(ofItems: Self.identifiers(below: row.metadata).filter(isGone).fetchAll(db), in: db)
        }
    }

    static func identifiers(below folder: SendableItemMetadata) -> QueryInterfaceRequest<String> {
        ItemMetadataRecord
            .filter(ItemMetadataRecord.Columns.account == folder.account)
            .filter(ItemMetadataRecord.hasServerUrl(equalTo: folder.remotePath(), includingDescendants: true))
            .select(ItemMetadataRecord.Columns.ocId, as: String.self)
    }
}
