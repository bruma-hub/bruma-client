//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudFileProviderXPC

/// Uploads the user canceled. The mark is a row of ``PendingDecisionRecord`` and belongs to the edit, see "Canceled uploads" in <doc:MetadataDatabase>.
enum CancelledUploadRules {
    enum State {
        /// Nothing is sent anymore, but something that was sent before may have arrived.
        case cancelling
        /// The server does not have the contents.
        case cancelled
        /// The user wants the upload after all, and macOS did not offer the item yet.
        case released
    }

    struct Offer {
        var hasContents: Bool
        /// Whether macOS puts the item directly in the Trash, or has it there.
        var isInTrash: Bool
        /// Whether macOS offers it as a new item.
        var isNew: Bool
        var isTrashedThere: Bool
        /// Whether an earlier attempt sent all of the contents, and no answer tells what became of them.
        var mayHaveArrived: Bool
    }

    enum Reaction {
        case hold
        /// Carry it out without sending anything: it succeeds if the server has the contents.
        case look
        case upload
        /// The file goes to the server's trash, and the edit stays on this Mac.
        case leaveEditBehind
        /// The server never had it, or no longer has it. It is excluded, as any other in the Trash.
        case discard
    }

    /// An assumption about the server: it works on a write no longer than its own file locks last.
    static let longestServerWrite: TimeInterval = 3600

    /// - Parameter date: Of the mark or failure, which is never earlier than the request.
    static func mayStillArrive(sentBefore date: TimeInterval, at now: Date = Date()) -> Bool {
        now.timeIntervalSinceReferenceDate - date < longestServerWrite
    }

    static func reaction(in state: State, to offer: Offer) -> Reaction {
        // It is the same edit, which macOS sends again later.
        guard offer.hasContents else { return .hold }
        guard state != .released else { return .upload }
        if offer.isInTrash, offer.isNew { return .discard }
        if state == .cancelling, offer.mayHaveArrived { return .look }
        return offer.isInTrash && !offer.isTrashedThere ? .leaveEditBehind : .hold
    }

    enum End {
        case cancelled
        /// The next offer looks.
        case undecided
        /// The user is asked, see `QuestionSituation.unconfirmedUpload`.
        case unknown
    }

    /// How an offer without a success ends whose upload was canceled.
    static func end(of answer: ErrorPolicy.Answer, isDeletedThere: Bool, evidence: ServerAccess.Evidence, mayHaveArrived: Bool, mayStillArrive: Bool) -> End {
        guard !evidence.hasUnansweredWrite else { return .undecided }
        guard mayHaveArrived, !evidence.foundEarlierContents else { return .cancelled }
        // Then the only attempt is this one, which did not send everything.
        guard !evidence.stoppedSending || evidence.hasEarlierAttempt else { return .cancelled }
        // Also a server that has nothing, or something else, there.
        let notThere: End = mayStillArrive ? .undecided : .cancelled
        guard !evidence.stoppedSending, !isDeletedThere else { return notThere }
        return switch answer {
            case .failed(.nameTaken), .failed(.storageFull): notThere
            case .failed(.temporary), .failed(.diskFull): evidence.hasUnansweredRead ? .unknown : .undecided
            case .failed: .unknown
            case .settled, .itemGone, .undecided: .undecided
        }
    }
}

extension PendingDecisionRecord {
    /// Nil for everything but a canceled upload.
    var cancellation: CancelledUploadRules.State? {
        switch state {
            case .cancelling, .cancellingSent, .cancellingBeforeImport: .cancelling
            case .cancelled, .cancelledBeforeImport: .cancelled
            case .released: .released
            case .asked, .answered, .deletionCancelled: nil
        }
    }

    private static func isIn(_ states: [State]) -> SQLExpression { states.map(\.rawValue).contains(Columns.state) }
    static var isQuestion: SQLExpression { isIn([.asked, .answered]) }
    static var isBeingCancelled: SQLExpression { isIn([.cancelling, .cancellingSent, .cancellingBeforeImport]) }
    static var isBeforeImport: SQLExpression { isIn([.cancelledBeforeImport, .cancellingBeforeImport]) }
    static var isCancelledUpload: SQLExpression { isIn([.cancelling, .cancellingSent, .cancelled, .released, .cancelledBeforeImport, .cancellingBeforeImport]) }
    static var identifiersOfCancelledUploads: QueryInterfaceRequest<String> { filter(isCancelledUpload).select(Columns.itemIdentifier, as: String.self) }

    /// A mark of the item stays.
    static func deleteQuestion(about identifier: String, in db: Database) throws {
        try filter(key: identifier).filter(isQuestion).deleteAll(db)
    }
}

// MARK: - Canceling

extension FilesDatabaseManager {
    enum CancellationBegin { case begun, alreadyCancelled, nothingToCancel, heldForQuestion }

    /// Store the mark before anything is stopped. From then on no offer of the item sends anything.
    func beginCancellation(ofItem identifier: String) throws -> CancellationBegin {
        try database.write(durability: .full) { db in
            guard try UnsentEditRecord.exists(db, key: identifier) else { return .nothingToCancel }
            let earlier = try PendingDecisionRecord.fetchOne(db, key: identifier)
            switch earlier?.state {
                case .asked, .answered: return .heldForQuestion
                case .cancelled, .cancelledBeforeImport: return .alreadyCancelled
                case .cancelling, .cancellingSent, .cancellingBeforeImport: return .begun
                case .released, .deletionCancelled, nil: break
            }
            guard !failureState.withLock({ $0.isErased }) else { throw ErrorPolicy.error(for: .database) }
            let failure = try OpenFailureRecord
                .filter(OpenFailureRecord.Columns.itemIdentifier == identifier && OpenFailureRecord.isAboutContents)
                .order(OpenFailureRecord.Columns.date.desc)
                .fetchOne(db)
            let row = try rows.itemMetadata(ocId: identifier, in: db)?.metadata
            let date = Date()
            try PendingDecisionRecord(
                itemIdentifier: identifier,
                situation: PendingDecisionRecord.noSituation,
                operation: failure?.operation ?? SyncOperationKind.modify.rawValue,
                name: failure?.name ?? earlier?.name ?? row.map { Item.filename(for: $0) } ?? "",
                path: failure?.path ?? earlier?.path ?? row.flatMap { account.filesRootRelativePath(for: $0.remotePath()) },
                baseVersion: nil,
                contentsDigest: nil,
                reason: nil,
                state: .cancelling,
                revision: PendingDecisionRecord.revision(after: earlier?.revision, at: date),
                date: date.timeIntervalSinceReferenceDate
            ).insert(db, onConflict: .replace)
            return .begun
        }
    }

    /// What became of the item, once nothing more can be sent for it.
    ///
    /// - Parameter running: The call of the upload, if it has not ended.
    func settleCancellation(ofItem identifier: String, running: SyncOperation? = nil) throws -> OperationCancellation {
        try database.write(durability: .full) { db in
            guard var mark = try PendingDecisionRecord.fetchOne(db, key: identifier) else { return .alreadyFinished }
            switch mark.state {
                case .asked, .answered, .cancellingBeforeImport: return .unconfirmed
                case .cancelled, .released, .cancelledBeforeImport, .deletionCancelled: return .cancelled
                case .cancelling, .cancellingSent: break
            }
            // No failure tells the name of a new file while its first call runs.
            if mark.name.isEmpty, let running {
                (mark.name, mark.path) = try nameAndPath(of: running, in: db)
                mark.operation = running.kind.rawValue
            }
            guard try !mayHaveArrived(identifier, in: db) else {
                try rememberSent(&mark, in: db)
                return .unconfirmed
            }
            try finishCancellation(&mark, in: db)
            return .cancelled
        }
    }

    /// What a look finds can take the place of what told that an attempt was sent.
    private func rememberSent(_ mark: inout PendingDecisionRecord, in db: Database) throws {
        mark.state = .cancellingSent
        try mark.update(db)
    }

    /// Whether a request that was sent before can still put the contents of a canceled upload on the server.
    func mayStillArrive(_ identifier: String) throws -> Bool {
        try database.reading { db in
            guard let mark = try PendingDecisionRecord.fetchOne(db, key: identifier), try mayHaveArrived(identifier, in: db) else { return false }
            // The server answered that attempt.
            guard try earlierCreation(of: identifier, in: db)?.isFinished != true else { return false }
            return CancelledUploadRules.mayStillArrive(sentBefore: mark.date)
        }
    }

    /// The server is known not to have the contents.
    ///
    /// - Returns: `false` if the upload is not being canceled, or the user wants it after all.
    func finishCancellation(of change: OfferedChange) throws -> Bool {
        try database.write(durability: .full) { db in
            guard var mark = try PendingDecisionRecord.fetchOne(db, key: change.operation.item.rawValue), mark.cancellation != nil else { return false }
            try note(change, in: &mark, db)
            // Without its record of what arrived, Upload would take that for somebody else's version.
            try finishCancellation(&mark, settlesRow: !change.server.evidence.foundEarlierContents, in: db)
            // Upload was pressed while the call still ran.
            return mark.state != .released
        }
    }

    private func finishCancellation(_ mark: inout PendingDecisionRecord, settlesRow: Bool = true, in db: Database) throws {
        let failures = OpenFailureRecord.filter(OpenFailureRecord.Columns.itemIdentifier == mark.itemIdentifier && OpenFailureRecord.isAboutContents)
        // Nothing knew the name of a new file while its first attempt ran.
        if mark.name.isEmpty, let failure = try failures.order(OpenFailureRecord.Columns.date.desc).fetchOne(db) {
            (mark.name, mark.path) = (failure.name, failure.path)
        }
        if mark.state != .released { mark.state = .cancelled }
        try mark.update(db)
        try failures.deleteAll(db)
        // The row is the server's version again. An edit that needs a new file, or whose file is gone, keeps its place.
        if settlesRow, var row = try rows.itemMetadata(ocId: mark.itemIdentifier, in: db), !row.deleted, !row.isPendingConflictCopy, !row.requiresUploadListing, row.requiresSourceVerificationForMutation {
            try row.updateChanges(db) { $0.settleUpload() }
        }
    }

    func isBeingCancelled(_ identifier: String) throws -> Bool {
        try database.reading { try PendingDecisionRecord.fetchOne($0, key: identifier)?.cancellation != nil }
    }

    /// The upload is canceled for good: nothing has to be looked for anymore.
    func isCancelled(_ identifier: String) throws -> Bool {
        try database.reading { try PendingDecisionRecord.fetchOne($0, key: identifier)?.cancellation == .cancelled }
    }

    /// Whether an attempt may have put the contents on the server without an answer that says so. Every attempt leaves something before it sends them.
    func mayHaveArrived(_ identifier: String) throws -> Bool { try database.reading { try mayHaveArrived(identifier, in: $0) } }

    private func mayHaveArrived(_ identifier: String, in db: Database) throws -> Bool {
        if try PendingDecisionRecord.fetchOne(db, key: identifier)?.state == .cancellingSent { return true }
        if try earlierCreation(of: identifier, in: db) != nil { return true }
        if let row = try rows.itemMetadata(ocId: identifier, in: db) {
            let recovery = row.uploadRecovery
            if CompletedUpload(session: row.session) != nil || recovery?.editReceipt != nil || recovery?.conflictCopyReceipt != nil || (!row.deleted && row.mayHaveCreatedConflictCopy) { return true }
        }
        return try !VersionQuestionRecord.filter(VersionQuestionRecord.Columns.itemIdentifier == identifier && VersionQuestionRecord.Columns.copyIdentifier != "").isEmpty(db)
    }

    private func earlierCreation(of identifier: String, in db: Database) throws -> PendingCreateUploadRecord? {
        try PendingCreateUploadRecord.filter(Column("account") == account.ncKitAccount && Column("itemIdentifier") == identifier).fetchOne(db)
    }

    /// Whether an earlier attempt sent a new file to another path than this one. Nobody would look there. The copy of an edit is looked for beside its item.
    func wasSentElsewhere(_ change: OfferedChange) throws -> Bool {
        try database.reading { db in
            let identifier = change.operation.item.rawValue
            guard let earlier = try earlierCreation(of: identifier, in: db) else { return false }
            guard try change.operation.kind == .create || rows.itemMetadata(ocId: identifier, in: db)?.deleted != false else { return false }
            let path = try nameAndPath(of: change.operation, in: db).path
            return account.filesRootRelativePath(for: earlier.remotePath) != path
        }
    }

    // MARK: - Offers

    /// - Returns: Nil if the user canceled nothing about the item.
    func reactToCancellation(by change: OfferedChange) throws -> (reaction: PendingDecisionRecord.Reaction, question: PendingDecisionRecord?)? {
        let isConcerned = PendingDecisionRecord.Columns.itemIdentifier == change.operation.item.rawValue || change.isImported
        guard try database.reading({ try !PendingDecisionRecord.filter(!PendingDecisionRecord.isQuestion && isConcerned).isEmpty($0) }) else { return nil }
        // Not in the transaction, because it reads the file.
        let mayHaveArrived = try change.isImported && database.reading { try !PendingDecisionRecord.filter(PendingDecisionRecord.isBeingCancelled && PendingDecisionRecord.isBeforeImport).isEmpty($0) }
        let digest = try mayHaveArrived ? change.digest() : nil
        return try database.write(durability: .full) { db in
            try adoptCancelledUpload(for: change, digest: digest, in: db)
            guard let mark = try PendingDecisionRecord.fetchOne(db, key: change.operation.item.rawValue) else { return nil }
            if mark.state == .deletionCancelled {
                guard change.contents != nil || !change.operation.putsInTrash else { return (.giveBack, nil) }
                // The user changes the item, so macOS has it again.
                try mark.delete(db)
                try OpenFailureRecord
                    .filter(OpenFailureRecord.Columns.itemIdentifier == mark.itemIdentifier && OpenFailureRecord.Columns.operation == SyncOperationKind.delete.rawValue)
                    .deleteAll(db)
                return nil
            }
            guard mark.cancellation != nil else { return nil }
            return try react(to: change, with: mark, in: db)
        }
    }

    /// See ``CancelledUploadRules/reaction(in:to:)``.
    private func react(to change: OfferedChange, with mark: PendingDecisionRecord, in db: Database) throws -> (reaction: PendingDecisionRecord.Reaction, question: PendingDecisionRecord?) {
        guard let state = mark.cancellation else { return (.carryOut, nil) }
        var mark = mark
        let mayHaveArrived = try mayHaveArrived(mark.itemIdentifier, in: db)
        if state == .cancelling, mayHaveArrived { try rememberSent(&mark, in: db) }
        let reaction = try CancelledUploadRules.reaction(in: state, to: .init(
            hasContents: change.contents != nil,
            isInTrash: change.operation.parent == .trashContainer,
            isNew: change.operation.kind == .create,
            isTrashedThere: rows.itemMetadata(ocId: mark.itemIdentifier, in: db)?.metadata.isTrashed == true,
            mayHaveArrived: mayHaveArrived
        ))
        switch reaction {
            case .upload:
                try mark.delete(db)
                return (.carryOut, nil)
            case .discard: return (.carryOut, nil)
            case .look: return (.look, nil)
            case .hold, .leaveEditBehind:
                try note(change, in: &mark, db)
                if state == .cancelled || (state == .cancelling && !mayHaveArrived) {
                    // Canceled before, the row was settled or kept then.
                    try finishCancellation(&mark, settlesRow: state != .cancelled, in: db)
                } else {
                    try mark.update(db)
                }
                return reaction == .hold ? (.hold, mark) : (.leaveEditBehind, nil)
        }
    }

    /// The list shows where the item is now.
    private func note(_ change: OfferedChange, in mark: inout PendingDecisionRecord, _ db: Database) throws {
        guard !failureState.withLock({ $0.isErased }) else { return }
        (mark.name, mark.path) = try nameAndPath(of: change.operation, in: db)
        mark.operation = change.operation.kind.rawValue
        mark.baseVersion = change.baseVersion
    }

    /// The edit stayed on this Mac when its file went to the server's trash.
    func forgetFailures(ofCancelled identifier: String) throws {
        _ = try database.write(durability: .full) {
            try OpenFailureRecord.filter(OpenFailureRecord.Columns.itemIdentifier == identifier && OpenFailureRecord.isAboutContents).deleteAll($0)
        }
    }

    // MARK: - Lists

    /// The latest first, never cut: the app counts them and looks items up in them.
    func cancelledUploads() throws -> [CancelledUpload] {
        try database.reading { db in
            try PendingDecisionRecord
                .filter(PendingDecisionRecord.isCancelledUpload && !PendingDecisionRecord.isBeingCancelled)
                .order(PendingDecisionRecord.Columns.date.desc)
                .fetchAll(db)
                .map { CancelledUpload(itemIdentifier: $0.itemIdentifier, name: $0.name, path: $0.path, revision: $0.revision, date: Date(timeIntervalSinceReferenceDate: $0.date)) }
        }
    }

    /// The user wants a canceled upload after all. It stays listed until macOS offered the item.
    func release(_ identifier: String, revision: Int) throws -> QuestionAnswer {
        try database.write(durability: .full) { db in
            guard var mark = try PendingDecisionRecord.fetchOne(db, key: identifier), mark.revision == revision, [.cancelled, .released, .cancelledBeforeImport].contains(mark.state) else { return .changed }
            // Under whatever identifier macOS offers it next, nothing is to hold it.
            guard mark.state != .cancelledBeforeImport else {
                try mark.delete(db)
                return .accepted
            }
            mark.state = .released
            try mark.update(db)
            return .accepted
        }
    }

    // MARK: - Starting over

    /// macOS offers every item again, under other identifiers. A canceled deletion stays, because macOS may as well carry on with the one it had.
    static func keepCancellationsForImport(in db: Database) throws {
        typealias State = PendingDecisionRecord.State
        let state = PendingDecisionRecord.Columns.state
        try PendingDecisionRecord.filter(state == State.released.rawValue).deleteAll(db)
        try PendingDecisionRecord.filter([State.cancelling, .cancellingSent].map(\.rawValue).contains(state)).updateAll(db, state.set(to: State.cancellingBeforeImport.rawValue))
        try PendingDecisionRecord.filter(state == State.cancelled.rawValue).updateAll(db, state.set(to: State.cancelledBeforeImport.rawValue))
        // Without a deletion to repeat, macOS only gets the item back if it is reported again.
        let deletions = PendingDecisionRecord.filter(state == State.deletionCancelled.rawValue).select(PendingDecisionRecord.Columns.itemIdentifier, as: String.self)
        for identifier in try deletions.fetchAll(db) {
            try db.cachedStatement(sql: markUnreportedSQL).execute(arguments: [ItemMetadataRecord.otherStateReportedRevision, Date().timeIntervalSinceReferenceDate, identifier])
        }
    }

    func cancelledUploadsBeforeImport() throws -> [String] {
        try database.reading { try PendingDecisionRecord.filter(PendingDecisionRecord.isBeforeImport).select(PendingDecisionRecord.Columns.itemIdentifier, as: String.self).fetchAll($0) }
    }

    /// macOS has the item under the identifier it had, so no import replaces it.
    func keepCancelledUpload(_ identifier: String) throws {
        typealias State = PendingDecisionRecord.State
        try database.write(durability: .full) { db in
            for (before, after) in [(State.cancelledBeforeImport, State.cancelled), (.cancellingBeforeImport, .cancelling)] {
                _ = try PendingDecisionRecord.filter(key: identifier).filter(PendingDecisionRecord.Columns.state == before.rawValue)
                    .updateAll(db, PendingDecisionRecord.Columns.state.set(to: after.rawValue))
            }
        }
    }

    /// Recognize a canceled upload under the identifier an import gave it. Only its place is left of what macOS knew about it.
    ///
    /// - Parameter digest: Of the offered contents, if an upload that may have arrived waits.
    private func adoptCancelledUpload(for change: OfferedChange, digest: String?, in db: Database) throws {
        guard change.isImported, change.contents != nil else { return }
        let waiting = try PendingDecisionRecord.filter(PendingDecisionRecord.isBeforeImport).fetchAll(db)
        guard !waiting.isEmpty, let path = try nameAndPath(of: change.operation, in: db).path, let mark = waiting.first(where: { $0.path == path }) else { return }
        let identifier = change.operation.item.rawValue
        try mark.delete(db)
        try mark.imported(as: identifier).insert(db, onConflict: .replace)
        guard mark.state == .cancellingBeforeImport, let checksum = digest.flatMap(CreateUploadChecksum.header(forBase64Digest:)) else { return }
        // What the earlier attempt left belongs to the other identifier, and without it nobody would look.
        let earlier = try earlierCreation(of: mark.itemIdentifier, in: db)
        try earlier?.delete(db)
        var moved = PendingCreateUploadRecord(
            account: account.ncKitAccount, itemIdentifier: identifier, remotePath: account.davFilesUrl + "/" + path,
            checksum: earlier?.checksum ?? checksum, baseOcId: earlier?.baseOcId, baseEtag: earlier?.baseEtag
        )
        if earlier?.isFinished == true {
            moved.attemptIdentifier = PendingCreateUploadRecord.finishedPrefix + moved.attemptIdentifier
        }
        try moved.insert(db, onConflict: .replace)
    }

    /// macOS offered everything it has.
    static func forgetCancelledUploadsNotImported(in db: Database) throws {
        try PendingDecisionRecord.filter(PendingDecisionRecord.isBeforeImport).deleteAll(db)
    }

    // MARK: - Deletions

    /// A deletion that waits, by itself or as a move to the Trash.
    func waitingDeletion(ofItem identifier: String, _ operation: SyncOperationKind) throws -> OpenFailureRecord? {
        try database.reading { db in
            // With an edit, macOS would take the server's version over it.
            guard try operation == .delete || !UnsentEditRecord.exists(db, key: identifier) else { return nil }
            return try OpenFailureRecord
                .filter(OpenFailureRecord.Columns.itemIdentifier == identifier && OpenFailureRecord.Columns.operation == operation.rawValue)
                .fetchOne(db)
                .flatMap { $0.isDeletion ? $0 : nil }
        }
    }

    /// - Returns: `false` if it does not wait like that anymore.
    func cancelDeletion(_ failure: OpenFailureRecord) throws -> Bool {
        try database.write(durability: .full) { db in
            guard try OpenFailureRecord.fetchOne(db, key: ["itemIdentifier": failure.itemIdentifier, "operation": failure.operation]) == failure else { return false }
            let date = Date()
            let earlier = try PendingDecisionRecord.fetchOne(db, key: failure.itemIdentifier)
            try PendingDecisionRecord(
                itemIdentifier: failure.itemIdentifier, situation: PendingDecisionRecord.noSituation, operation: failure.operation, name: failure.name, path: failure.path,
                baseVersion: nil, contentsDigest: nil, reason: nil, state: .deletionCancelled,
                revision: PendingDecisionRecord.revision(after: earlier?.revision, at: date), date: date.timeIntervalSinceReferenceDate
            ).insert(db, onConflict: .replace)
            return true
        }
    }

    func isDeletionCancelled(_ identifier: String) throws -> Bool {
        try database.reading { try PendingDecisionRecord.fetchOne($0, key: identifier)?.state == .deletionCancelled }
    }

    /// macOS has the item again.
    func endCancelledDeletion(ofItem identifier: String) throws {
        _ = try database.write(durability: .full) { db in
            try PendingDecisionRecord.filter(key: identifier).filter(PendingDecisionRecord.Columns.state == PendingDecisionRecord.State.deletionCancelled.rawValue).deleteAll(db)
        }
    }
}

private extension PendingDecisionRecord {
    func imported(as identifier: String) -> PendingDecisionRecord {
        PendingDecisionRecord(
            itemIdentifier: identifier, situation: situation, operation: SyncOperationKind.create.rawValue, name: name, path: path, baseVersion: nil, contentsDigest: nil, reason: nil,
            state: state == .cancellingBeforeImport ? .cancelling : .cancelled, revision: revision, date: date
        )
    }
}
