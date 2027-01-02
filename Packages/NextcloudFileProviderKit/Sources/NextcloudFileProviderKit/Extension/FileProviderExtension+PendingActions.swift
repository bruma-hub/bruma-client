//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudFileProviderXPC

extension FileProviderExtension {
    public func getPendingActions(completionHandler: (@Sendable (PendingActions?) -> Void)?) {
        do {
            guard let dbManager = usableDatabase else { throw NSError(.databaseUnavailable) }
            let queue = try dbManager.queueList(running: runningOperations.all, transferred: runningOperations.transferred)
            let window = questionWindow.withLock { $0 }
            let questions = try dbManager.questionList(window)
            // Unless the page was turned meanwhile.
            questionWindow.withLock { if $0.page == window.page { $0.page = questions.page } }
            try completionHandler?(PendingActions(
                operations: queue.operations, cancelledUploads: dbManager.cancelledUploads(), questions: questions.listed,
                waitingItemCount: queue.waitingCount, questionCount: questions.total
            ))
        } catch {
            logger.error("Cannot list the queue and the questions.", [.error: error])
            completionHandler?(nil)
        }
    }

    public func showNextQuestions(completionHandler: (@Sendable () -> Void)?) {
        questionWindow.withLock { $0.page += 1 }
        completionHandler?()
    }

    public func answerQuestion(
        withIdentifier itemIdentifier: String, revision: Int, choice: QuestionChoice, completionHandler: (@Sendable (QuestionAnswer, (any Error)?) -> Void)?
    ) {
        questionWindow.withLock { $0.follow(itemIdentifier) }
        Task {
            do {
                guard let dbManager = usableDatabase else { throw NSError(.databaseUnavailable) }
                let answer = if let question = try dbManager.versionQuestion(ofItem: itemIdentifier, revision: revision) {
                    try await self.answer(question, with: choice, in: dbManager)
                } else if choice == .uploadAgain {
                    try await allowUploadAgain(ofItem: itemIdentifier, revision: revision, in: dbManager)
                } else {
                    try dbManager.answerQuestion(ofItem: itemIdentifier, revision: revision, choice: choice)
                }
                completionHandler?(answer, nil)
            } catch {
                logger.error("Could not carry out the answer to a question.", [.item: itemIdentifier, .error: error])
                completionHandler?(.failed, error is CocoaError || error is NSFileProviderError ? error : NSError(.databaseUnavailable))
            }
        }
    }

    ///
    /// Decide whether the server is asked for a change macOS offers.
    ///
    /// - Returns: What to do with it, never ``PendingDecisionRecord/Reaction/hold``.
    /// - Throws: The answer to macOS, if the change waits for the user.
    ///
    func admit(_ change: OfferedChange, in dbManager: FilesDatabaseManager) async throws -> PendingDecisionRecord.Reaction {
        let answer: any Error
        do {
            try dbManager.noteUnsentEdit(of: change)
            // Before the marks are read: whoever stores one later finds this call and stops it.
            runningOperations.begin(change.operation, server: change.server, progress: change.progress)
            let identifier = change.operation.item.rawValue
            // Read first, because ending a cancellation forgets them.
            let chunks = dbManager.chunkUploadIdentifiers(ofItem: identifier)
            var (reaction, question) = try dbManager.react(to: change)
            if reaction == .carryOut, change.operation.putsInTrash, change.contents == nil, !dbManager.hasUnsentEdit(identifier), mayHaveBeenCancelled(change.operation.item, in: dbManager) {
                reaction = .giveBack
            }
            // After the marks are read, which can move what an earlier attempt left to this identifier.
            if try dbManager.mayHaveArrived(identifier) { change.server.noteEarlierAttempt() }
            // The process that canceled it ended before it could discard them.
            if !chunks.isEmpty, try dbManager.isCancelled(identifier), try !dbManager.mayStillArrive(identifier) {
                await discard(chunks, ofItem: identifier, in: dbManager)
            }
            if reaction == .look, try dbManager.wasSentElsewhere(change) {
                answer = try askWhatBecame(ofCancelled: change, in: dbManager)
            } else if let question {
                logger.info("Not asking the server again for a change that waits for the user.", [.item: change.operation.item])
                answer = question.cancellation == .cancelling ? Item.uploadVerificationRetryError(progress: change.progress) : question.error
            } else {
                if reaction == .look { change.server.close() }
                return reaction
            }
        } catch {
            logger.error("Could not find out whether a change waits for the user.", [.item: change.operation.item, .error: error])
            answer = Item.uploadVerificationRetryError(progress: change.progress)
        }
        if !ErrorPolicy.isCancelledUpload(answer) { failureLog.record(answer, of: change.operation) }
        runningOperations.end(change.operation)
        throw answer
    }

    /// Record how a change ended, with a question if it fails for good.
    ///
    /// - Parameters:
    ///   - isInItem: Whether the server has the contents of a successful change in the item itself, and not in a new file.
    ///   - keepsPermission: Whether what the user allowed was not begun, so that it counts when macOS repeats the change.
    /// - Returns: The answer to macOS. It repeats a change whose question could not be stored.
    func conclude(_ change: OfferedChange, with error: (any Error)?, isInItem: Bool = false, keepsPermission: Bool = false, in dbManager: FilesDatabaseManager) async -> (any Error)? {
        // Whoever cancels it waits until the end is recorded.
        defer { runningOperations.end(change.operation) }
        var change = change
        change.operation.mayBeDone = change.server.evidence.hasUnansweredWrite
        do {
            if let error, let answer = try await conclude(cancelled: change, with: error, in: dbManager) { return answer }
        } catch {
            logger.error("Could not store that an upload was cancelled.", [.item: change.operation.item, .error: error])
            let answer = ErrorPolicy.error(for: .database)
            failureLog.record(answer, of: change.operation)
            return answer
        }
        // A pause stopped it, so it waits like what is refused while paused, and nothing is derived from how it ended.
        let isHeld = isHeld(error, by: change.server)
        // Not as it was when the change began: macOS can have offered an edit since.
        let lacksEdit = change.contents == nil && dbManager.hasUnsentEdit(change.operation.item.rawValue)
        var error = isHeld ? NSFileProviderError(.serverUnreachable) : error.map { ErrorPolicy.error($0, keepingItemOf: change, lacksEdit: lacksEdit) }
        // Until the edit comes with it, repeating the change would end the same way.
        if lacksEdit, (error as? CocoaError)?.code == .fileWriteUnknown, dbManager.waitsAfterDeletion(change.operation.item.rawValue) {
            error = ErrorPolicy.error(for: .deletedOnServer(.item))
        }
        let answer = ErrorPolicy.answer(with: error, to: change.operation)
        do {
            if error == nil, isInItem, change.contents != nil {
                try dbManager.recordUpload(into: change.operation.item.rawValue, digest: change.digest)
            }
            guard try !dbManager.isOutdated(change) else { return error }
            if try dbManager.holdsEdit(missingIn: change) {
                if change.putsInTrash, answer == .settled, try dbManager.endEdit(ofItem: change.operation.item.rawValue, offer: change.unsentEdit?.offer, settlesRow: false) {
                    failureLog.record(error, of: change.operation)
                    return error
                }
                if dbManager.unsentEditsWithoutFailure().contains(where: { $0.itemIdentifier == change.operation.item.rawValue }) {
                    failureLog.record(error, of: change.operation)
                }
                return error
            }
            let situation = error.flatMap { ErrorPolicy.deletion(in: $0)?.situation ?? QuestionSituation(answer) }
            // Before the failure, because one without its question counts as settled.
            if let situation {
                try dbManager.ask(situation, reason: (error as NSError?)?.userInfo[NSLocalizedDescriptionKey] as? String, about: change)
            }
            failureLog.record(error, of: change.operation)
            // An interrupted offer has no failure of its own, so the one of the other offer still lists the edit.
            if answer != .undecided { try dbManager.forgetFailureOfOtherOffer(than: change) }
            guard let error else {
                if change.contents != nil || change.operation.kind == .create {
                    try dbManager.settleUnsentEdit(of: change)
                }
                return nil
            }
            // What the user allowed counts when macOS repeats the change.
            if situation == nil, !keepsPermission, !isHeld {
                try dbManager.endQuestion(ofItem: change.operation.item.rawValue)
            }
            // Discarded, or never uploaded. macOS sends nothing about it anymore, until it offers it as another item.
            if (error as? NSFileProviderError)?.code == .excludedFromSync {
                _ = try dbManager.endEdit(ofItem: change.operation.item.rawValue, offer: change.contents == nil ? nil : change.id, settlesRow: change.operation.kind == .create)
            }
            return error
        } catch {
            logger.error("Could not store the question about a change.", [.item: change.operation.item, .error: error])
            let answer = ErrorPolicy.error(for: .database)
            failureLog.record(answer, of: change.operation)
            return answer
        }
    }

    /// Whether a call failed because a pause closed its access to the server.
    func isHeld(_ error: (any Error)?, by server: ServerAccess) -> Bool {
        guard let error, server.isHeld else { return false }
        // Both are decisions, made by reading only, which hold after the pause too.
        return ![.excludedFromSync, .deletionRejected].contains((error as? NSFileProviderError)?.code)
    }

    /// The user deleted the item with whatever was changed in it, also if the server refused that and macOS restores its version. What was in a folder can be in another one now, so macOS is asked about each edit, see ``forgetItemsDeletedHere()``.
    func concludeDeletion(_ operation: SyncOperation, with error: (any Error)?, in dbManager: FilesDatabaseManager) {
        failureLog.record(error, of: operation)
        let isBack = (error as? NSFileProviderError)?.code == .deletionRejected
        guard error == nil || isBack else { return }
        do {
            try dbManager.endEdit(ofDeletedItem: operation.item.rawValue)
        } catch {
            // It ends when macOS says that it does not have the item.
            logger.error("Could not end the edit of a deleted item.", [.item: operation.item, .error: error])
        }
        if error == nil {
            do {
                if try dbManager.forgetNeverDownloaded(inDeletedFolder: operation.item.rawValue) {
                    logger.info("Forgot items never downloaded with the deleted folder they were to be in.", [.item: operation.item])
                    signalWorkingSet()
                }
            } catch {
                logger.error("Could not forget items never downloaded of a deleted folder.", [.item: operation.item, .error: error])
            }
        }
        if isBack {
            // macOS restores the items without the edits, so it has them again.
            let edits = dbManager.unsentEdits(recordedBelow: operation.item.rawValue)
            editsToAskFor.withLock { $0 += edits }
        }
    }
}
