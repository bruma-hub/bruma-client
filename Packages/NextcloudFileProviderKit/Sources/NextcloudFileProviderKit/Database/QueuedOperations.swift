//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

extension FilesDatabaseManager {
    ///
    /// What the engine was asked to do and has not done: the calls that run, then the changes that wait, the latest first.
    ///
    /// - Parameter running: The calls of this process without an answer.
    ///
    func queue(running: [SyncOperation]) throws -> [QueuedOperation] { try queueList(running: running).operations }

    /// - Parameter transferred: The bytes of running calls, by ``SyncOperation/offer``.
    ///
    /// Of a long queue only the first that wait are listed. Every item which waits is counted, also one which waits to be downloaded.
    func queueList(running: [SyncOperation], transferred: [String: (completed: Int64, total: Int64)] = [:]) throws -> (operations: [QueuedOperation], waitingCount: Int) {
        try database.reading { db in
            var listed: Set<String> = []
            var queue: [QueuedOperation] = []
            let marks = try Dictionary(uniqueKeysWithValues: PendingDecisionRecord.fetchAll(db).map { ($0.itemIdentifier, $0) })
            for operation in running where [.fetch, .delete].contains(operation.kind) || operation.bringsContents {
                // Canceled, and its call has not ended yet.
                if operation.bringsContents, marks[operation.item.rawValue]?.cancellation == .cancelled { continue }
                guard listed.insert(operation.item.rawValue).inserted else { continue }
                let (name, path) = try nameAndPath(of: operation, in: db)
                let purpose: QueuedOperationPurpose = operation.kind == .fetch ? .download : operation.kind == .delete ? .deletion : .upload
                let bytes = transferred[operation.offer]
                queue.append(QueuedOperation(
                    itemIdentifier: operation.item.rawValue, operation: operation.kind, purpose: purpose, name: name, path: path, waitingSince: nil, canBeCancelled: purpose != .deletion,
                    completedBytes: bytes?.completed ?? 0, totalBytes: bytes?.total ?? 0
                ))
            }

            let edits = try UnsentEditRecord.identifiers.fetchSet(db)
            let running = Array(listed)
            let notRunning = "itemIdentifier NOT IN (\(databaseQuestionMarks(count: running.count)))"
            // What only a question or the canceled uploads list is left out, apart from its deletion.
            let listedElsewhere = Self.values([.asked, .answered, .cancelled, .released])
            let changes = """
            operation IN (\(SyncOperationKind.create.rawValue),\(SyncOperationKind.modify.rawValue),\(SyncOperationKind.delete.rawValue))
            AND (putsInTrash OR operation = \(SyncOperationKind.delete.rawValue)
                OR NOT EXISTS (SELECT 1 FROM pendingDecision WHERE pendingDecision.itemIdentifier = openFailure.itemIdentifier AND pendingDecision.state IN (\(listedElsewhere))))
            """
            // An item has at most one failure of each of these operations, so these rows hold enough items.
            let failures = try OpenFailureRecord.fetchAll(
                db, sql: "SELECT * FROM openFailure WHERE \(changes) AND \(notRunning) ORDER BY date DESC LIMIT \(3 * Self.longestFailureList)",
                arguments: StatementArguments(running)
            )
            var waiting = 0
            for failure in failures where waiting < Self.longestFailureList {
                guard listed.insert(failure.itemIdentifier).inserted else { continue }
                waiting += 1
                let mark = marks[failure.itemIdentifier]
                let hasEdit = edits.contains(failure.itemIdentifier)
                let purpose: QueuedOperationPurpose = failure.isDeletion ? .deletion : hasEdit ? .upload : .change
                let canBeCancelled = switch purpose {
                    case .upload: true
                    case .deletion: mark?.state != .deletionCancelled && (failure.operation == SyncOperationKind.delete.rawValue || !hasEdit)
                    default: false
                }
                queue.append(QueuedOperation(
                    itemIdentifier: failure.itemIdentifier, operation: SyncOperationKind(rawValue: failure.operation)!, purpose: purpose, name: failure.name, path: failure.path,
                    waitingSince: Date(timeIntervalSinceReferenceDate: failure.date), canBeCancelled: canBeCancelled
                ))
            }
            // The process ended before anything else could list it.
            for mark in marks.values where mark.cancellation == .cancelling && listed.insert(mark.itemIdentifier).inserted {
                queue.append(QueuedOperation(
                    itemIdentifier: mark.itemIdentifier, operation: SyncOperationKind(rawValue: mark.operation)!, purpose: .upload, name: mark.name, path: mark.path,
                    waitingSince: Date(timeIntervalSinceReferenceDate: mark.date), canBeCancelled: true
                ))
            }
            return try (queue, waitingItemCount(changes: changes, besides: running, in: db))
        }
    }

    private static func values(_ states: [PendingDecisionRecord.State]) -> String { states.map { "\($0.rawValue)" }.joined(separator: ",") }

    /// The items which wait in the queue or to be downloaded, each once.
    ///
    /// - Parameter changes: Which failures the queue lists.
    private func waitingItemCount(changes: String, besides running: [String], in db: Database) throws -> Int {
        let waits = "((\(changes)) OR (\(Self.isWaitingDownload)))"
        let notRunning = "itemIdentifier NOT IN (\(databaseQuestionMarks(count: running.count)))"
        func count(_ sql: String) throws -> Int { try Int.fetchOne(db, sql: sql, arguments: StatementArguments(running)) ?? 0 }
        let failed = try count("SELECT COUNT(DISTINCT itemIdentifier) FROM openFailure WHERE \(waits) AND \(notRunning)")
        let onlyCanceling = try count("""
        SELECT COUNT(*) FROM pendingDecision WHERE state IN (\(Self.values([.cancelling, .cancellingSent, .cancellingBeforeImport]))) AND \(notRunning)
        AND NOT EXISTS (SELECT 1 FROM openFailure WHERE openFailure.itemIdentifier = pendingDecision.itemIdentifier AND \(waits))
        """)
        return failed + onlyCanceling
    }
}
