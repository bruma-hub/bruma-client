//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

// MARK: - Rules

extension QuestionSituation {
    /// Nil if nobody has to decide: macOS repeats the operation, or the item only has to leave the Trash or was never on this Mac.
    init?(_ answer: ErrorPolicy.Answer) {
        switch answer {
            case .failed(.notPermitted): self = .notPermitted
            case .failed(.unconfirmedUpload): self = .unconfirmedUpload
            case .failed(.permanent): self = .permanent
            case .failed(.deletedOnServer): self = .fileDeletedThere
            default: return nil
        }
    }

    var failure: SyncFailureKind {
        switch self {
            case .notPermitted: .notPermitted
            case .unconfirmedUpload: .unconfirmedUpload
            case .fileDeletedThere, .folderDeletedThere: .deletedOnServer
            default: .permanent
        }
    }

    var isAboutDeletion: Bool { failure == .deletedOnServer }

    func accepts(_ choice: QuestionChoice) -> Bool {
        isAboutDeletion ? [.uploadAgain, .discard].contains(choice) : choice == .tryAgain || (choice == .cancel && self == .unconfirmedUpload)
    }
}

extension PendingDecisionRecord {
    /// What macOS offers, as far as a question about it is concerned.
    struct Offer: Equatable {
        let operation: SyncOperationKind
        let name: String
        /// Nil if the folder is not known.
        let path: String?
        let baseVersion: Data?
        let contentsDigest: String?
    }

    enum Reaction: Equatable {
        /// Ask the server. The question is over.
        case carryOut
        /// Look whether the server has it, and send it only if that is certain.
        case findEarlierUpload
        /// Create it on the server if it is still gone there. The permission counts until it is known what became of that.
        case uploadAgain
        /// Answer without asking the server.
        case hold
        /// The upload was canceled: see whether the server has it, and send nothing.
        case look
        /// The upload was canceled, and the item goes to the Trash without the edit.
        case leaveEditBehind
        /// The deletion was canceled, and macOS gets the item back.
        case giveBack
    }

    func isAbout(_ offer: Offer) -> Bool {
        path != nil && offer == Offer(operation: SyncOperationKind(rawValue: operation)!, name: name, path: path, baseVersion: baseVersion, contentsDigest: contentsDigest)
    }

    func isAboutEdit(missingIn change: OfferedChange) -> Bool {
        contentsDigest != nil && change.contents == nil && change.operation.kind == .modify
    }

    func reaction(to offer: Offer) -> Reaction {
        guard isAbout(offer) else { return .carryOut }
        guard state == .answered else { return .hold }
        guard !allowsUploadAgain else { return .uploadAgain }
        return situation == QuestionSituation.unconfirmedUpload.rawValue ? .findEarlierUpload : .carryOut
    }

    var allowsUploadAgain: Bool { state == .answered && choice == QuestionChoice.uploadAgain.rawValue }

    /// Never one of an earlier question about the item, also when that one was deleted.
    static func revision(after earlier: Int?, at date: Date) -> Int {
        max((earlier ?? 0) + 1, Int(date.timeIntervalSinceReferenceDate * 1000))
    }
}

/// Which part of a long list of questions the app gets.
struct QuestionWindow: Sendable {
    var page = 0
    /// The items answered or canceled lately, the last one at the end. The app looks their questions up to finish what it began.
    private(set) var followed: [String] = []

    mutating func follow(_ item: String) {
        followed.removeAll { $0 == item }
        followed.append(item)
        followed = Array(followed.suffix(50))
    }
}

// MARK: - Storage

extension FilesDatabaseManager {
    ///
    /// Decide what becomes of a change macOS offers. The question ends when the change is another one, or the user allowed one attempt, which this uses up. Looking for an earlier upload uses up nothing, because it sends nothing.
    ///
    /// - Returns: The question if the change is held.
    ///
    func react(to change: OfferedChange) throws -> (reaction: PendingDecisionRecord.Reaction, question: PendingDecisionRecord?) {
        let identifier = change.operation.item.rawValue
        // Nearly no item has a question, and reading a file takes time.
        guard try change.isImported || database.reading({ try PendingDecisionRecord.exists($0, key: identifier) }) else { return (.carryOut, nil) }
        if let answer = try reactToCancellation(by: change) { return answer }
        let digest = try change.digest()
        return try database.write(durability: .full) { db in
            guard let question = try PendingDecisionRecord.fetchOne(db, key: identifier) else {
                guard let adopted = try adoptQuestion(for: change, digest: digest, in: db) else { return (.carryOut, nil) }
                if adopted.state == .asked { return (.hold, adopted) }
                // The user's answer was to send it.
                try adopted.delete(db)
                return (.carryOut, nil)
            }
            // macOS still has the edit and sends it again later. Only putting the item in the Trash is a decision about it.
            if question.isAboutEdit(missingIn: change) { return change.operation.parent == .trashContainer ? (.carryOut, nil) : (.hold, question) }
            var reaction = try question.reaction(to: offer(of: change, digest: digest, in: db))
            // The process ended before macOS heard that the upload succeeded, so nothing is left to ask.
            if reaction == .hold, let upload = try CompletedUpload(session: rows.itemMetadata(ocId: identifier, in: db)?.session), upload.digest == digest,
               try rows.itemMetadata(ocId: upload.ocId, in: db)?.deleted == false
            {
                reaction = .findEarlierUpload
            }
            if reaction == .carryOut {
                try question.delete(db)
                try forgetUnsentNewFile(of: question, in: db)
            }
            return (reaction, reaction == .hold ? question : nil)
        }
    }

    /// After an import macOS offers a held item under another identifier. Only its place is left of what was asked about.
    private func adoptQuestion(for change: OfferedChange, digest: String?, in db: Database) throws -> PendingDecisionRecord? {
        guard change.isImported, change.contents != nil else { return nil }
        let offer = try offer(of: change, digest: digest, in: db)
        guard let path = offer.path, let earlier = try PendingDecisionRecord.filter(PendingDecisionRecord.isQuestion && Column("path") == path).fetchOne(db),
              let situation = QuestionSituation(rawValue: earlier.situation)
        else {
            return nil
        }
        try OpenFailureRecord.filter(OpenFailureRecord.Columns.itemIdentifier == earlier.itemIdentifier && OpenFailureRecord.Columns.operation == earlier.operation).deleteAll(db)
        try earlier.delete(db)
        let adopted = PendingDecisionRecord(
            itemIdentifier: change.operation.item.rawValue, situation: earlier.situation, operation: offer.operation.rawValue, name: offer.name, path: path,
            baseVersion: offer.baseVersion, contentsDigest: offer.contentsDigest, reason: earlier.reason, state: earlier.state, choice: earlier.choice,
            revision: earlier.revision, date: earlier.date
        )
        try adopted.insert(db, onConflict: .replace)
        try insertFailureIfNew(situation.failure, of: change.operation, at: Date(), in: db)
        return adopted
    }

    /// Store why a change is held. The same question again keeps its revision.
    ///
    /// - Parameter replacesMark: Otherwise nothing is asked about a canceled upload.
    func ask(_ situation: QuestionSituation, reason: String?, about change: OfferedChange, replacingMark replacesMark: Bool = false) throws {
        let digest = try change.digest()
        let date = Date()
        try database.write(durability: .full) { db in
            // The account was removed, and the names of its files with it.
            guard !failureState.withLock({ $0.isErased }) else { throw ErrorPolicy.error(for: .database) }
            // The app counts the failure, so there is no question without one.
            try insertFailureIfNew(situation.failure, of: change.operation, at: date, in: db)
            let offer = try offer(of: change, digest: digest, in: db)
            let earlier = try PendingDecisionRecord.fetchOne(db, key: change.operation.item.rawValue)
            guard replacesMark || earlier?.cancellation == nil else { return }
            let isSame = earlier.map { $0.situation == situation.rawValue && $0.isAbout(offer) } ?? false
            try PendingDecisionRecord(
                itemIdentifier: change.operation.item.rawValue,
                situation: situation.rawValue,
                operation: offer.operation.rawValue,
                name: offer.name,
                path: offer.path,
                baseVersion: offer.baseVersion,
                contentsDigest: offer.contentsDigest,
                reason: reason,
                revision: isSame ? earlier!.revision : PendingDecisionRecord.revision(after: earlier?.revision, at: date),
                date: date.timeIntervalSinceReferenceDate
            ).insert(db, onConflict: .replace)
        }
    }

    private func offer(of change: OfferedChange, digest: String?, in db: Database) throws -> PendingDecisionRecord.Offer {
        let (name, path) = try nameAndPath(of: change.operation, in: db)
        return .init(operation: change.operation.kind, name: name, path: path, baseVersion: change.baseVersion, contentsDigest: digest)
    }

    /// The latest first.
    func questions() throws -> [PendingQuestion] { try questionList().listed }

    /// A cut list is a page of the unanswered questions, the oldest first, and after them the answered ones. One asked again is the newest.
    ///
    /// - Parameters:
    ///   - window: The page, and the items the app is busy with. Their questions are listed besides the page, as are versions being replaced.
    /// - Returns: Also which page it is, which the window keeps, so that it does not jump when there are more or fewer pages.
    func questionList(_ window: QuestionWindow = .init()) throws -> (listed: [PendingQuestion], total: Int, page: Int) {
        try database.reading { db in
            typealias Candidate = (item: String, isAnswered: Bool, isBeingReplaced: Bool, date: TimeInterval, question: () throws -> PendingQuestion)
            let held = try PendingDecisionRecord.filter(PendingDecisionRecord.isQuestion).fetchAll(db).filter { try !isBeingUploadedAgain($0, in: db) }
            let versions = try VersionQuestionRecord.fetchAll(db)
            var all: [Candidate] = held.map { record -> Candidate in
                (record.itemIdentifier, record.state == .answered, false, record.date, { PendingQuestion(record) })
            }
            all += versions.map { record -> Candidate in
                let isBegun = record.progress != QuestionProgress.asked.rawValue
                return (record.itemIdentifier, isBegun, isBegun, record.date, { try self.pendingQuestion(record, in: db) })
            }
            all.sort { $0.isAnswered == $1.isAnswered ? $0.date < $1.date : !$0.isAnswered }
            let size = Self.longestFailureList
            let pages = max(1, (all.count + size - 1) / size)
            let number = window.page % pages
            let start = number * size
            let page = start ..< min(start + size, all.count)
            let others = all.indices.filter { !page.contains($0) }.map { all[$0] }
            let followed = others.filter { window.followed.contains($0.item) }
            let replaced = others.filter { $0.isBeingReplaced && !window.followed.contains($0.item) }.prefix(size)
            let kept = (all[page] + followed + replaced).sorted { $0.date > $1.date }
            return try (kept.map { try $0.question() }, all.count, number)
        }
    }

    /// The user answered, and the upload failed for another reason, which macOS repeats. Only that one is listed.
    private func isBeingUploadedAgain(_ question: PendingDecisionRecord, in db: Database) throws -> Bool {
        guard question.allowsUploadAgain else { return false }
        return try OpenFailureRecord
            .filter(OpenFailureRecord.Columns.itemIdentifier == question.itemIdentifier && OpenFailureRecord.Columns.operation == question.operation)
            .filter(OpenFailureRecord.Columns.kind == SyncFailureKind.deletedOnServer.rawValue)
            .isEmpty(db)
    }

    func answerQuestion(ofItem identifier: String, revision: Int, choice: QuestionChoice) throws -> QuestionAnswer {
        guard choice != .upload else { return try release(identifier, revision: revision) }
        return try database.write(durability: .full) { db in
            guard var question = try PendingDecisionRecord.fetchOne(db, key: identifier), question.revision == revision, [.asked, .answered].contains(question.state) else { return .changed }
            guard QuestionSituation(rawValue: question.situation)?.accepts(choice) == true else { throw CocoaError(.featureUnsupported) }
            if choice == .cancel {
                // Its failure stays, because the item still is only on this Mac.
                try question.delete(db)
            } else if choice != .discard {
                // A discarded item stays listed until macOS has it in the Trash.
                question.state = .answered
                question.choice = choice.rawValue
                try question.update(db)
            }
            return .accepted
        }
    }

    /// The user allowed one attempt, and it begins. The question stays until it is known how that ended, so that after a crash the change is held again.
    func usePermission(ofItem identifier: String) throws {
        try database.write(durability: .full) { db in
            guard var question = try PendingDecisionRecord.fetchOne(db, key: identifier), question.state == .answered else { return }
            question.state = .asked
            question.choice = nil
            try question.update(db)
        }
    }

    /// The change can succeed without the user now. The permission to upload it again counts until it is known what became of it.
    func endQuestion(ofItem identifier: String) throws {
        guard try database.reading({ try PendingDecisionRecord.fetchOne($0, key: identifier)?.allowsUploadAgain == false }) else { return }
        try endPermission(ofItem: identifier)
    }

    func endPermission(ofItem identifier: String) throws {
        try database.write(durability: .full) { try PendingDecisionRecord.deleteQuestion(about: identifier, in: $0) }
    }

    /// Whether the user allowed to create the item on the server again. The question is about what macOS offers now, see ``react(to:)``.
    func mayUploadAgain(_ identifier: String) throws -> Bool {
        try database.reading { try PendingDecisionRecord.fetchOne($0, key: identifier)?.allowsUploadAgain == true }
    }

    /// The process ended before the upload the user allowed began, and other contents need a new answer.
    private func forgetUnsentNewFile(of question: PendingDecisionRecord, in db: Database) throws {
        guard question.allowsUploadAgain, var row = try rows.itemMetadata(ocId: question.itemIdentifier, in: db),
              !row.isNeverUploaded, row.isPendingConflictCopy, !row.mayHaveCreatedConflictCopy
        else { return }
        try row.updateChanges(db) { $0.waitForListing() }
    }

    /// A question ends with the failure it is about. A canceled upload or deletion is no failure.
    static func endQuestionsWithoutFailure(in db: Database) throws {
        try db.execute(sql: """
        DELETE FROM pendingDecision WHERE state <= \(PendingDecisionRecord.State.answered.rawValue) AND NOT EXISTS (
            SELECT 1 FROM openFailure WHERE openFailure.itemIdentifier = pendingDecision.itemIdentifier AND openFailure.operation = pendingDecision.operation
        )
        """)
    }

    static func eraseQuestions(in db: Database) throws {
        // A file no extension opened since the last update has no such table.
        guard try db.tableExists(PendingDecisionRecord.databaseTableName) else { return }
        // macOS still holds a canceled upload, and would send it if the folder cannot be removed after all.
        try PendingDecisionRecord.filter(!PendingDecisionRecord.isCancelledUpload).deleteAll(db)
        try PendingDecisionRecord.updateAll(db, Column("name").set(to: ""), Column("path").set(to: nil))
        guard try db.tableExists(VersionQuestionRecord.databaseTableName) else { return }
        try VersionQuestionRecord.deleteAll(db)
    }
}
