//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC

/// Canceling what is in the queue.
extension FileProviderExtension {
    public func cancelOperation(
        withIdentifier itemIdentifier: String, operation: SyncOperationKind, completionHandler: (@Sendable (OperationCancellation, (any Error)?) -> Void)?
    ) {
        Task {
            do {
                guard let dbManager = usableDatabase else { throw NSError(.databaseUnavailable) }
                let result = switch operation {
                    case .fetch: try dbManager.removeFailure(of: .init(kind: operation, item: .init(itemIdentifier))) ? OperationCancellation.cancelled : .alreadyFinished
                    case .create, .modify, .delete: try await cancelChange(ofItem: itemIdentifier, operation, in: dbManager)
                    // A part of the search for changes.
                    default: throw CocoaError(.featureUnsupported)
                }
                completionHandler?(result, nil)
            } catch {
                logger.error("Could not cancel an operation.", [.item: itemIdentifier, .error: error])
                completionHandler?(.failed, error is CocoaError || error is NSFileProviderError ? error : NSError(.databaseUnavailable))
            }
        }
    }

    private func cancelChange(ofItem identifier: String, _ operation: SyncOperationKind, in dbManager: FilesDatabaseManager) async throws -> OperationCancellation {
        if let deletion = try dbManager.waitingDeletion(ofItem: identifier, operation) {
            return try await cancel(deletion, in: dbManager)
        }
        guard operation != .delete else { return .alreadyFinished }
        // A question can come of it, which is the newest and so on the last page.
        questionWindow.withLock { $0.follow(identifier) }
        switch try dbManager.beginCancellation(ofItem: identifier) {
            case .begun: return try await finishCancelling(identifier, in: dbManager)
            case .alreadyCancelled: return .cancelled
            // It is not in the queue.
            case .heldForQuestion: throw CocoaError(.featureUnsupported)
            case .nothingToCancel:
                // A new folder, another name or another folder.
                guard try !dbManager.hasFailure(operation, ofItem: identifier) else { throw CocoaError(.featureUnsupported) }
                return .alreadyFinished
        }
    }

    private func finishCancelling(_ identifier: String, in dbManager: FilesDatabaseManager) async throws -> OperationCancellation {
        runningOperations.closeUploads(of: identifier)
        // A call that sent something ends with the server's answer, which can take minutes.
        _ = await waited(cancelPatience) { await self.runningOperations.waitForUploads(of: identifier) }
        let running = runningOperations.upload(of: identifier)
        let chunks = dbManager.chunkUploadIdentifiers(ofItem: identifier)
        let result = try dbManager.settleCancellation(ofItem: identifier, running: running)
        // A call that still runs discards its own when it ends.
        if result == .cancelled, running == nil, try !dbManager.mayStillArrive(identifier) {
            _ = await waited(cancelPatience) { await self.discard(chunks, ofItem: identifier, in: dbManager) }
        }
        logger.info("Cancelled an upload: \(result.rawValue).", [.item: identifier])
        return result
    }

    /// The next upload begins from the start.
    func discard(_ chunkUploads: Set<String>, ofItem identifier: String, in dbManager: FilesDatabaseManager) async {
        discardChunkUploads(forItemIdentifiers: [identifier], usingRemoteInterface: remote, dbManager: dbManager, logger: logger)
        await remote.discardUploads(chunkUploads, of: dbManager.account)
    }

    ///
    /// The answer to an offer whose upload was canceled and did not succeed.
    ///
    /// - Returns: Nil if it ends like any other: it is not canceled anymore, or macOS excludes the item.
    ///
    func conclude(cancelled change: OfferedChange, with error: any Error, in dbManager: FilesDatabaseManager) async throws -> (any Error)? {
        let identifier = change.operation.item.rawValue
        guard change.server.isClosed, (error as? NSFileProviderError)?.code != .excludedFromSync, try dbManager.isBeingCancelled(identifier) else { return nil }
        let answer = ErrorPolicy.answer(with: error, to: change.operation)
        let repeated: any Error = answer == .undecided ? error : CocoaError(.fileWriteUnknown)
        guard try !dbManager.isOutdated(change) else { return repeated }

        let mayStillArrive = try dbManager.mayStillArrive(identifier)
        let end = try CancelledUploadRules.end(
            of: answer, isDeletedThere: ErrorPolicy.deletion(in: error) != nil, evidence: change.server.evidence, mayHaveArrived: dbManager.mayHaveArrived(identifier),
            mayStillArrive: mayStillArrive
        )
        switch end {
            case .cancelled:
                var chunks = dbManager.chunkUploadIdentifiers(ofItem: identifier)
                // A new file has no row, and an earlier attempt that sent every chunk left no other record of its folder.
                if change.server.evidence.hasEarlierAttempt, !change.server.evidence.foundEarlierContents { chunks.formUnion(change.server.chunkFolders) }
                // Nothing sent before is still on its way, or it has arrived. Deleted first: once listed with Upload, it could be offered again before macOS has this answer.
                if !chunks.isEmpty { await discard(chunks, ofItem: identifier, in: dbManager) }
                guard try dbManager.finishCancellation(of: change) else { return repeated }
                return ErrorPolicy.cancelledUpload
            case .undecided:
                failureLog.record(repeated, of: change.operation)
                return repeated
            case .unknown:
                let question = try askWhatBecame(ofCancelled: change, in: dbManager)
                failureLog.record(question, of: change.operation)
                return question
        }
    }

    /// Nothing tells whether the server has the contents.
    func askWhatBecame(ofCancelled change: OfferedChange, in dbManager: FilesDatabaseManager) throws -> any Error {
        let error = Item.unconfirmedConflictCopyUploadError
        try dbManager.ask(.unconfirmedUpload, reason: nil, about: change, replacingMark: true)
        return error
    }

    typealias Answered = (item: Item?, pending: NSFileProviderItemFields, error: (any Error)?)

    /// - Returns: Nil if the change is carried out like any other.
    func answerToCancelled(
        _ reaction: PendingDecisionRecord.Reaction, _ target: NSFileProviderItem, _ change: OfferedChange, baseVersion: NSFileProviderItemVersion, fields: NSFileProviderItemFields,
        ignoredFiles: IgnoredFilesMatcher, in dbManager: FilesDatabaseManager
    ) async -> Answered? {
        switch reaction {
            case .leaveEditBehind:
                return await leaveEditBehind(target, change, baseVersion: baseVersion, fields: fields, ignoredFiles: ignoredFiles, in: dbManager)
            case .giveBack:
                let item: Item
                do {
                    guard let known = try await itemOfCancelledDeletion(target.itemIdentifier, server: change.server, progress: change.progress, in: dbManager) else { return nil }
                    item = known
                } catch {
                    logger.error("Could not give back an item whose move to the Trash the user cancelled.", [.item: target.itemIdentifier, .error: error])
                    return await (nil, [], conclude(change, with: ErrorPolicy.errorForExistingItem(error), in: dbManager))
                }
                logger.info("Giving back an item whose move to the Trash the user cancelled.", [.item: target.itemIdentifier])
                config.noteGivenBack(target.itemIdentifier.rawValue)
                failureLog.record(nil, of: change.operation)
                runningOperations.end(change.operation)
                return (item, [], nil)
            default:
                return nil
        }
    }

    ///
    /// Put the file of a canceled edit in the server's trash without the edit.
    ///
    /// macOS keeps the edit in the Trash of this Mac if it is told that the contents still wait (measured). If the server has another version than the one the edit was made in, nothing happens there: macOS would take that version over the edit.
    ///
    private func leaveEditBehind(
        _ target: NSFileProviderItem, _ change: OfferedChange, baseVersion: NSFileProviderItemVersion, fields: NSFileProviderItemFields, ignoredFiles: IgnoredFilesMatcher, in dbManager: FilesDatabaseManager
    ) async -> Answered {
        defer { runningOperations.end(change.operation) }
        let identifier = target.itemIdentifier
        let context = ModificationContext(
            ignoredFiles: ignoredFiles, domain: domain, forcedChunkSize: nil, progress: change.progress, dbManager: dbManager, appProxy: app,
            locateItem: locateItem, requestContents: nil, requestItem: nil, exclusionMarkerWriter: nil
        )
        do {
            let source = try await Item.resolveItemToModify(
                target, baseVersion: baseVersion.contentVersion, changesContents: true, account: dbManager.account, remoteInterface: change.server, dbManager: dbManager,
                progress: change.progress, log: log
            )
            guard case let .stored(stored) = source else {
                // The server does not have the file, so nothing but the edit goes to the Trash.
                return await (nil, [], conclude(change, with: NSFileProviderError(.excludedFromSync), in: dbManager))
            }
            if let (item, error) = await stored.answerDiscardedEdit(of: target, contents: change.contents, in: context) {
                return await (item, [], conclude(change, with: error, in: dbManager))
            }
            let (item, error) = await stored.modify(
                itemTarget: target, baseVersion: baseVersion, changedFields: fields.intersection([.parentItemIdentifier, .filename]), contents: nil,
                ignoredFiles: ignoredFiles, domain: domain, progress: change.progress, dbManager: dbManager, appProxy: app, locateItem: locateItem
            )
            if let error { throw error }
            try dbManager.forgetFailures(ofCancelled: identifier.rawValue)
            guard let item, item.metadata.isTrashed else {
                let database = dbManager.database
                try await database.writer.writeWithoutTransaction { db in
                    try database.writeTransaction(in: db, durability: .full) { try dbManager.endVersionQuestions(ofItems: [identifier.rawValue], in: $0) }
                }
                return (nil, [], ErrorPolicy.cancelledUpload)
            }
            logger.info("Left the edit of a cancelled upload in the Trash of this Mac.", [.item: identifier])
            return (item, .contents, nil)
        } catch {
            logger.error("Could not put the file of a cancelled upload in the trash.", [.item: identifier, .error: error])
            // The edit is only here, so macOS must never hear that the item is missing.
            let answer = ErrorPolicy.errorForExistingItem(error) ?? error
            var operation = change.operation
            operation.mayBeDone = change.server.evidence.hasUnansweredWrite
            failureLog.record(answer, of: operation)
            return (nil, [], answer)
        }
    }

    // MARK: - Deletions

    /// - Returns: Unconfirmed if an earlier request can still be carried out, or the server does not say what it did. Nothing more is sent then either.
    private func cancel(_ deletion: OpenFailureRecord, in dbManager: FilesDatabaseManager) async throws -> OperationCancellation {
        let identifier = deletion.itemIdentifier
        var isUnknown = false
        if deletion.mayBeDone {
            let lookup = await waited(cancelPatience) {
                let found = try await Item.lookUpOnServer(.init(identifier), account: dbManager.account, remoteInterface: self.remote, dbManager: dbManager, progress: Progress(), log: self.log)
                if case .found = found { return true }
                return false
            }
            switch lookup {
                case .success(true)?: break
                case .success(false)?: return .alreadyFinished
                case .failure?, nil: isUnknown = true
            }
        }
        guard !runningOperations.isRunning(identifier), try dbManager.cancelDeletion(deletion) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
        guard !runningOperations.isRunning(identifier) else {
            // macOS offered it right before the mark was stored.
            try dbManager.endCancelledDeletion(ofItem: identifier)
            throw ErrorPolicy.error(for: .changedMeanwhile)
        }
        return deletion.mayBeDone && (isUnknown || CancelledUploadRules.mayStillArrive(sentBefore: deletion.date)) ? .unconfirmed : .cancelled
    }

    /// Waits for work only so long. The work goes on after that.
    ///
    /// - Returns: Nil if it did not end in time.
    private func waited<Value: Sendable>(_ patience: Duration, for work: @escaping @Sendable () async throws -> Value) async -> Result<Value, any Error>? {
        let (results, continuation) = AsyncStream<Result<Value, any Error>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        Task {
            do {
                continuation.yield(.success(try await work()))
            } catch {
                continuation.yield(.failure(error))
            }
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: patience)
            continuation.finish()
        }
        defer { timer.cancel() }
        return await results.first { _ in true }
    }

    /// The item to give back if the user canceled its deletion. From then on `server` refuses to delete anything.
    ///
    /// - Returns: Nil if the user did not cancel it, or the server does not have the item either.
    /// - Throws: If the item is not known now. macOS then has to offer the deletion again.
    func itemOfCancelledDeletion(
        _ identifier: NSFileProviderItemIdentifier, server: ServerAccess, progress: Progress, in dbManager: FilesDatabaseManager
    ) async throws -> Item? {
        // Unknown is taken for canceled.
        guard (try? dbManager.isDeletionCancelled(identifier.rawValue)) != false || mayHaveBeenCancelled(identifier, in: dbManager) else { return nil }
        server.close()
        return try await Item.resolveItemToDelete(identifier, account: dbManager.account, remoteInterface: server, dbManager: dbManager, progress: progress, log: log)
    }

    /// A repair can have lost the mark of a deletion macOS still has. Until the import ended, the first deletion of each item gives it back.
    func mayHaveBeenCancelled(_ identifier: NSFileProviderItemIdentifier, in dbManager: FilesDatabaseManager) -> Bool {
        config.mayHaveLostCancelledDeletions && dbManager.isAwaitingImport && !config.wasGivenBack(identifier.rawValue)
    }

    /// Only after macOS got the answer: ended before it, a crash in between would have the next offer carried out.
    func endCancelledDeletion(ofItem identifier: NSFileProviderItemIdentifier, in dbManager: FilesDatabaseManager) {
        config.noteGivenBack(identifier.rawValue)
        do {
            try dbManager.endCancelledDeletion(ofItem: identifier.rawValue)
        } catch {
            logger.error("Could not end a cancelled deletion. The next one of this item is refused once.", [.item: identifier, .error: error])
        }
    }
}
