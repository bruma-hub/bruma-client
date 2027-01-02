//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudFileProviderXPC

/// What macOS asked for, as far as the list of failures needs it.
struct SyncOperation: Sendable {
    let kind: SyncOperationKind
    let item: NSFileProviderItemIdentifier
    var parent: NSFileProviderItemIdentifier?
    var name: String?
    /// Whether it is a creation or change with contents, which stay on this Mac if it fails.
    var bringsContents = false
    var putsInTrash = false
    /// Whether all of it was sent, and no answer tells what became of it.
    var mayBeDone = false
    /// Tells the calls about one item apart. A later one is higher.
    let offer = String(format: "%017.6f ", Date().timeIntervalSinceReferenceDate) + UUID().uuidString

    static let scan = SyncOperation(kind: .scan, item: .workingSet)

    var concernsSystemContainer: Bool {
        [.rootContainer, .trashContainer, .workingSet].contains(item)
    }
}

///
/// The operations of one domain that failed and did not succeed since, kept in the metadata database.
///
/// A failure is added with the answer macOS gets, and removed
/// - when the same operation on the same item succeeds;
/// - when a download is no longer wanted: the user or macOS cancelled it, or the item or a folder above it is in the Trash now;
/// - when the item was deleted, here or on the server. A deletion on the server counts when macOS accepted it, because a running search can mark a moved item as deleted for a moment;
/// - when macOS no longer has a new item or one that was never downloaded, see ``FileProviderExtension/forgetItemsDeletedHere()``;
/// - when the user deleted the folder an item never downloaded was to be in, see ``FilesDatabaseManager/forgetNeverDownloaded(inDeletedFolder:)``;
/// - when a folder that could not be listed can be read again, see ``Enumerator/readFailedFoldersAgain(until:)``;
/// - when an item whose folder was missing is handed to macOS, see ``FilesDatabaseManager/forgetSetAside(_:)``.
///
/// Answers given while there is no database are kept in memory and stored once there is one.
///
final class FailureLog: @unchecked Sendable {
    private typealias Answered = (operation: SyncOperation, answer: ErrorPolicy.Answer, date: Date)

    private let lock = NSLock()
    private let logger: FileProviderLogger
    private let observationQueue = DispatchQueue(label: "com.nextcloud.desktopclient.fileprovider.failures")
    private var database: FilesDatabaseManager?
    /// Every database ever used. Requests which are still running can write to an earlier one.
    private let databases = NSHashTable<FilesDatabaseManager>.weakObjects()
    private var observation: AnyDatabaseCancellable?
    private var onChange: @Sendable () -> Void = {}
    private var notStored: [Answered] = []
    /// The account was removed, so answers to its last requests are not kept.
    private var isErased = false

    init(log: any FileProviderLogging) {
        logger = FileProviderLogger(category: "FailureLog", log: log)
    }

    /// - Parameter onChange: Called on another thread once in the beginning and whenever the list changed.
    func observe(_ onChange: @escaping @Sendable () -> Void) {
        lock.withLock {
            self.onChange = onChange
            startObservation()
        }
    }

    func setDatabase(_ database: FilesDatabaseManager?) {
        lock.withLock {
            self.database = database
            if let database {
                databases.add(database)
                isErased = false
                storeWaiting()
            }
            startObservation()
        }
    }

    /// A database which was closed, so that erasing does not try it.
    func discard(_ database: FilesDatabaseManager) {
        lock.withLock { databases.remove(database) }
    }

    func stopObserving() {
        lock.withLock {
            onChange = {}
            observation = nil
        }
    }

    /// Keep or remove a failure, depending on how the operation ended.
    func record(_ error: (any Error)?, of operation: SyncOperation) {
        let answer = ErrorPolicy.answer(with: error, to: operation)
        // The request was not tried.
        guard answer != .undecided, !ErrorPolicy.isWithoutDatabase(error) else { return }
        lock.withLock {
            guard !isErased else { return }
            notStored.append((operation, answer, Date()))
            storeWaiting()
        }
    }

    /// - Throws: When not every failure is known.
    func list() throws -> OpenFailureList {
        try lock.withLock {
            storeWaiting()
            guard let database, notStored.isEmpty else { throw ErrorPolicy.error(for: .database) }
            return try database.openFailures()
        }
    }

    func itemsDeletedWithoutNotice() -> [OpenFailureRecord] {
        lock.withLock { database }?.openFailuresOfItemsDeletedWithoutNotice() ?? []
    }

    /// - Parameter edit: The edit of the item when macOS was asked about it.
    func forget(_ record: OpenFailureRecord, edit: UnsentEditRecord?) -> Bool {
        lock.withLock { database }?.forgetFailure(record, edit: edit) ?? false
    }

    /// Delete the list of a removed account, which contains names of files, and store nothing more.
    ///
    /// - Returns: `false` if some of it can be left.
    func erase(databaseAt url: URL?) -> Bool {
        lock.withLock {
            isErased = true
            notStored = []
            do {
                for database in databases.allObjects {
                    try database.eraseFailures()
                    database.forgetIgnoredPlaces()
                }
                // It was signed out before, and no request uses the file.
                if databases.allObjects.isEmpty, let url {
                    try FilesDatabaseManager.eraseFailures(at: url)
                }
                return true
            } catch {
                logger.error("Could not delete the list of failures.", [.error: error])
                return false
            }
        }
    }

    /// Must be called with ``lock`` held. In order, because a success removes an earlier failure.
    private func storeWaiting() {
        guard let database else { return }
        while let next = notStored.first {
            do {
                try database.record(next.answer, to: next.operation, at: next.date)
                notStored.removeFirst()
            } catch {
                logger.error("Could not store how an operation ended.", [.error: error])
                return
            }
        }
    }

    /// Must be called with ``lock`` held.
    private func startObservation() {
        observation = database?.observeFailures(on: observationQueue, onChange)
    }
}

extension FilesDatabaseManager {
    /// A longer list is cut when it is sent to the app.
    static let longestFailureList = 500

    /// What the database knows about failures besides its rows.
    struct FailureState {
        /// The account was removed. A request which is still running must not store names of its files.
        var isErased = false
        /// How the last search for remote changes ended, until that is written.
        var unwrittenScan: (isFinished: Bool, couldReadAll: Bool, failure: SyncFailureKind?, endedAt: Date)?
    }

    func record(_ answer: ErrorPolicy.Answer, to operation: SyncOperation, at date: Date) throws {
        if answer == .undecided {
            return
        }
        if case let .failed(kind) = answer {
            return try database.write(durability: .full) { try insertFailure(kind, of: operation, at: date, in: $0) }
        }
        try endVersionQuestions(after: answer, to: operation)
        // Nearly every operation has nothing to remove, and a write waits for the disk.
        guard try database.reading({ db in try !OpenFailureRecord.filter(failures(endedBy: answer, to: operation, in: db)).isEmpty(db) }) else { return }
        try database.write(durability: .full) { db in
            _ = try OpenFailureRecord.filter(failures(endedBy: answer, to: operation, in: db)).deleteAll(db)
            try Self.endQuestionsWithoutFailure(in: db)
        }
    }

    /// Record how far a search for remote changes got. Until that is written, ``openFailures()`` fails.
    ///
    /// - Parameters:
    ///   - isFinished: Whether no change on the server is left to read.
    ///   - couldReadAll: Whether the search could read all it tried to. That ends the failure of an earlier one also while macOS offers every item again, or an edit holds a change back, which can take days.
    ///   - failure: Why something could not be read.
    func recordScan(isFinished: Bool, couldReadAll: Bool = false, failure: SyncFailureKind?) {
        failureState.withLock { $0.unwrittenScan = (isFinished, couldReadAll, failure, Date()) }
        do {
            try writeScanResult()
        } catch {
            logger.error("Could not record how far the search for remote changes got.", [.error: error])
        }
    }

    private func writeScanResult() throws {
        guard failureState.withLock({ $0.unwrittenScan }) != nil else { return }
        let written = try database.write(durability: .full) { db -> Date? in
            // Read inside the transaction, so that an earlier result never replaces a later one.
            guard let scan = failureState.withLock({ $0.unwrittenScan }) else { return nil }
            let states = StoreIdentityRecord.RemoteChanges.self
            let state = (scan.isFinished ? states.read : states.unread).rawValue
            // A search compares only what the database knows, so it proves nothing about the items a replaced one lost and macOS did not offer yet.
            let isOutdated = Column("remoteChanges") != state && ![states.replaced.rawValue, states.importing.rawValue].contains(Column("remoteChanges"))
            try StoreIdentityRecord.filter(isOutdated).updateAll(db, Column("remoteChanges").set(to: state))
            if let failure = scan.failure {
                try insertFailure(failure, of: .scan, at: scan.endedAt, in: db)
            } else if scan.isFinished || scan.couldReadAll {
                try OpenFailureRecord.filter(Self.failures(of: .scan)).deleteAll(db)
            }
            return scan.endedAt
        }
        failureState.withLock {
            // Another search can have ended meanwhile.
            if $0.unwrittenScan?.endedAt == written {
                $0.unwrittenScan = nil
            }
        }
    }

    private func insertFailure(_ kind: SyncFailureKind, of operation: SyncOperation, at date: Date, in db: Database) throws {
        // Read inside the transaction, so that a removal of the account either sees the row or prevents it.
        guard !failureState.withLock({ $0.isErased }) else { return }
        var failure = try failure(kind, of: operation, at: date, in: db)
        // An attempt that did not reach the server says nothing about the one before.
        failure.mayBeDone = try operation.mayBeDone || OpenFailureRecord.filter(Self.failures(of: operation)).fetchOne(db)?.mayBeDone == true
        try OpenFailureRecord.filter(Self.failures(of: operation)).deleteAll(db)
        try failure.insert(db)
        try noteUnsentEdit(ofFailed: operation, in: db)
    }

    /// Leaves a failure with the same reason as it is, so that the app hears only of a change.
    func insertFailureIfNew(_ kind: SyncFailureKind, of operation: SyncOperation, at date: Date, in db: Database) throws {
        let isKnown = try !OpenFailureRecord.filter(Self.failures(of: operation) && OpenFailureRecord.Columns.kind == kind.rawValue).isEmpty(db)
        if !isKnown {
            try insertFailure(kind, of: operation, at: date, in: db)
        }
    }

    /// Forget the failures of items whose deletion macOS accepted.
    func removeFailures(ofItems identifiers: some Collection<String>, in db: Database) throws {
        for chunk in Array(identifiers).chunked(into: MetadataDatabase.inClauseChunkSize) {
            _ = try OpenFailureRecord.filter(chunk.contains(OpenFailureRecord.Columns.itemIdentifier) && !Self.concernsUnsentContents).deleteAll(db)
        }
        try Self.endQuestionsWithoutFailure(in: db)
        try endVersionQuestions(ofItems: identifiers, in: db)
    }

    /// - Throws: When not every failure is known.
    func openFailures() throws -> OpenFailureList {
        try writeScanResult()
        return try database.reading { db in
            let kept = try keptDownloads(in: db)
            let records = try OpenFailureRecord
                .order(OpenFailureRecord.Columns.date.desc)
                .limit(Self.longestFailureList)
                .fetchAll(db)
            let states = StoreIdentityRecord.RemoteChanges.self
            let state = try StoreIdentityRecord.fetchOne(db)?.remoteChanges
            let total = try OpenFailureRecord.fetchCount(db)
            let listed = Set(records.map(\.itemIdentifier))
            let unlistedWaiting = total > records.count ? try String.fetchAll(db, sql: Self.itemsWaitingForServer).filter { !listed.contains($0) } : []
            return try OpenFailureList(
                failures: records.map(OpenFailure.init),
                totalCount: total,
                hasReadRemoteChanges: state == states.read.rawValue,
                isAwaitingImport: [states.replaced.rawValue, states.importing.rawValue].contains(state),
                hasKeptItems: kept.hasKeptItems,
                isListingKeptItems: kept.isListing,
                missingKeptFiles: kept.missingFiles.count,
                hasUnreadableKeptFolders: kept.hasUnreadableFolders,
                itemCount: Int.fetchOne(db, sql: "SELECT COUNT(*) FROM (\(Self.countedItems))") ?? 0,
                unlistedWaitingForServer: unlistedWaiting
            )
        }
    }

    /// A download which failed and can still succeed by waiting, as the app lists them.
    static let isWaitingDownload = """
    operation = \(SyncOperationKind.fetch.rawValue) AND kind IN (\([SyncFailureKind.serverUnreachable, .temporary, .diskFull, .signInRequired].map { "\($0.rawValue)" }.joined(separator: ",")))
    """

    /// The counted items of which nothing failed for another reason, and about which no question is open.
    private static let itemsWaitingForServer = """
    SELECT itemIdentifier FROM openFailure WHERE operation NOT IN (\(SyncOperationKind.enumerate.rawValue), \(SyncOperationKind.scan.rawValue))
    GROUP BY itemIdentifier HAVING MIN(kind = \(SyncFailureKind.serverUnreachable.rawValue)) = 1
    EXCEPT SELECT itemIdentifier FROM versionQuestion
    EXCEPT SELECT itemIdentifier FROM pendingDecision WHERE state IN (\(PendingDecisionRecord.State.cancelling.rawValue), \(PendingDecisionRecord.State.cancellingSent.rawValue), \(PendingDecisionRecord.State.cancellingBeforeImport.rawValue))
    """

    /// Each item once: what is not synced, apart from what could only not be read, and what a question about versions is about.
    private static let countedItems = """
    SELECT itemIdentifier FROM openFailure WHERE operation NOT IN (\(SyncOperationKind.enumerate.rawValue), \(SyncOperationKind.scan.rawValue))
    UNION SELECT itemIdentifier FROM versionQuestion
    UNION SELECT itemIdentifier FROM pendingDecision WHERE state IN (\(PendingDecisionRecord.State.cancelling.rawValue), \(PendingDecisionRecord.State.cancellingSent.rawValue), \(PendingDecisionRecord.State.cancellingBeforeImport.rawValue))
    """

    func itemsCounted(among identifiers: [String]) throws -> [String] {
        try database.reading { db in
            try identifiers.chunked(into: MetadataDatabase.inClauseChunkSize).flatMap { chunk in
                try String.fetchAll(
                    db, sql: "SELECT itemIdentifier FROM (\(Self.countedItems)) WHERE itemIdentifier IN (\(databaseQuestionMarks(count: chunk.count)))",
                    arguments: StatementArguments(chunk)
                )
            }
        }
    }

    /// Looks at every failure, also those ``openFailures()`` cuts off.
    func hasFailure(_ operation: SyncOperationKind, ofItem identifier: String) throws -> Bool {
        try database.reading { try !OpenFailureRecord.filter(Self.failures(of: SyncOperation(kind: operation, item: .init(identifier)))).isEmpty($0) }
    }

    /// The oldest first, so that each gets its turn.
    func openFailures(of operation: SyncOperationKind) -> [OpenFailureRecord] {
        openFailures(where: OpenFailureRecord.Columns.operation == operation.rawValue)
    }

    /// macOS does not tell when a new item is deleted, or one the server no longer has with the folder it is in.
    func openFailuresOfItemsDeletedWithoutNotice() -> [OpenFailureRecord] {
        openFailures(where: Self.concernsUnsentContents || OpenFailureRecord.Columns.kind == SyncFailureKind.neverDownloaded.rawValue)
    }

    /// Whether the folder the item was in when it failed is still there. Unknown is taken for yes.
    func hasFolder(of record: OpenFailureRecord) -> Bool {
        guard let folder = record.path.map({ ($0 as NSString).deletingLastPathComponent }), !folder.isEmpty else { return true }
        return database.read("Could not look up the folder of a failure.") { db in
            try rows.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: account.davFilesUrl + "/" + folder, in: db).map { !$0.deleted } ?? false
        } ?? true
    }

    private func openFailures(where condition: SQLExpression) -> [OpenFailureRecord] {
        database.read("Could not read the failures.") { db in
            try OpenFailureRecord
                .filter(condition)
                .order(OpenFailureRecord.Columns.date)
                .fetchAll(db)
        } ?? []
    }

    /// - Returns: Whether there was one.
    func removeFailure(of operation: SyncOperation) throws -> Bool {
        try database.write(durability: .full) { try OpenFailureRecord.filter(Self.failures(of: operation)).deleteAll($0) } > 0
    }

    /// Unless it failed again meanwhile, macOS offered other contents, or items are awaited.
    ///
    /// - Returns: Whether the item was forgotten.
    func forgetFailure(_ record: OpenFailureRecord, edit: UnsentEditRecord?) -> Bool {
        database.write("Could not remove a failure.", durability: .full) { db in
            guard try !Self.isAwaitingImport(in: db), try UnsentEditRecord.fetchOne(db, key: record.itemIdentifier) == edit else { return false }
            _ = try OpenFailureRecord
                .filter(
                    OpenFailureRecord.Columns.itemIdentifier == record.itemIdentifier
                        && OpenFailureRecord.Columns.operation == record.operation
                        && OpenFailureRecord.Columns.date == record.date
                )
                .deleteAll(db)
            guard db.changesCount > 0 else { return false }
            try endEdit(ofItem: record.itemIdentifier, settlesRow: true, in: db)
            return true
        } ?? false
    }

    func eraseFailures() throws {
        failureState.withLock { $0 = FailureState(isErased: true) }
        try database.write(durability: .full) { try Self.eraseFailures(in: $0) }
    }

    static func eraseFailures(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try DatabaseQueue(path: url.path, configuration: MetadataDatabase.configuration(label: "FailureLog")).write { db in
            guard try db.tableExists(OpenFailureRecord.databaseTableName) else { return }
            try eraseFailures(in: db)
        }
    }

    private static func eraseFailures(in db: Database) throws {
        try OpenFailureRecord.deleteAll(db)
        try eraseQuestions(in: db)
        // Finished creations have the paths of files, and nothing else removes them.
        if try db.tableExists(PendingCreateUploadRecord.databaseTableName) {
            try PendingCreateUploadRecord.filter(sql: "attemptIdentifier GLOB ?", arguments: [PendingCreateUploadRecord.finishedPrefix + "*"]).deleteAll(db)
        }
        if try db.tableExists(FilesDatabaseManager.unlistedKeptFolderTable) {
            try db.execute(sql: "DELETE FROM \(FilesDatabaseManager.unlistedKeptFolderTable)")
        }
        if try db.tableExists(UnsentEditRecord.databaseTableName) {
            try UnsentEditRecord.filter(!PendingDecisionRecord.identifiersOfCancelledUploads.contains(UnsentEditRecord.Columns.itemIdentifier)).deleteAll(db)
        }
        let states = StoreIdentityRecord.RemoteChanges.self
        try StoreIdentityRecord
            .filter(Column("remoteChanges") == states.read.rawValue)
            .updateAll(db, Column("remoteChanges").set(to: states.unread.rawValue))
    }

    func observeFailures(on queue: DispatchQueue, _ onChange: @escaping @Sendable () -> Void) -> AnyDatabaseCancellable {
        struct Observed: Equatable {
            let failures: [OpenFailureRecord]
            let remoteChanges: Int?
            let questions: [PendingDecisionRecord]
            let versionQuestions: [VersionQuestionRecord]
        }
        let observation = ValueObservation.trackingConstantRegion { db in
            let failures = try OpenFailureRecord.order(OpenFailureRecord.Columns.itemIdentifier, OpenFailureRecord.Columns.operation).fetchAll(db)
            return try Observed(failures: failures, remoteChanges: StoreIdentityRecord.fetchOne(db)?.remoteChanges, questions: PendingDecisionRecord.orderByPrimaryKey().fetchAll(db), versionQuestions: VersionQuestionRecord.orderByPrimaryKey().fetchAll(db))
        }
        func start(in reader: some DatabaseReader) -> AnyDatabaseCancellable {
            observation.removeDuplicates().start(
                in: reader,
                scheduling: .async(onQueue: queue),
                onError: { [logger] in logger.error("The list of failures is no longer observed.", [.error: $0]) },
                onChange: { _ in onChange() }
            )
        }
        return start(in: database.writer)
    }

    // MARK: - Which failures

    func removeReadingFailure(ofFolder ocId: String, in db: Database) throws {
        _ = try OpenFailureRecord.filter(Self.failures(of: SyncOperation(kind: .enumerate, item: .init(ocId)))).deleteAll(db)
    }

    private static func failures(of operation: SyncOperation) -> SQLExpression {
        OpenFailureRecord.Columns.operation == operation.kind.rawValue && OpenFailureRecord.Columns.itemIdentifier == operation.item.rawValue
    }

    private func failures(endedBy answer: ErrorPolicy.Answer, to operation: SyncOperation, in db: Database) throws -> SQLExpression {
        var ended = Self.failures(of: operation)
        let row = try operation.concernsSystemContainer ? nil : rows.itemMetadata(ocId: operation.item.rawValue, in: db)

        // An item the server's trash no longer has stays on this Mac, and so does what is known about it.
        if answer == .itemGone, operation.kind == .fetch, let row, !row.deleted, row.metadata.isTrashed {
            return ended
        }
        if answer == .itemGone {
            let isItem = OpenFailureRecord.Columns.itemIdentifier == operation.item.rawValue
            let isGone = if let row, row.directory { isItem || Self.concernsItems(below: row, ItemMetadataRecord.Columns.deleted == true) } else { isItem }
            // Where an item was says nothing about an edit that is only here: macOS can have it in another folder.
            return operation.kind == .delete ? isItem || (isGone && !Self.concernsUnsentContents) : ended || (isGone && !Self.concernsUnsentContents)
        }
        // macOS has the item now, so no search offers it again.
        if operation.kind == .modify {
            ended = ended || Self.failures(of: Self.handOver(of: operation.item.rawValue))
        }
        // The server can also have refused the move, and then the item is back in its folder.
        if operation.kind == .modify, operation.parent == .trashContainer, let row, row.metadata.isTrashed {
            let isInTrash = OpenFailureRecord.Columns.itemIdentifier == row.ocId || Self.concernsItems(below: row, true.sqlExpression)
            return ended || (OpenFailureRecord.Columns.operation == SyncOperationKind.fetch.rawValue && isInTrash)
        }
        return ended
    }

    private static func concernsItems(below folder: ItemMetadataRecord, _ condition: SQLExpression) -> SQLExpression {
        ItemMetadataRecord
            .filter(ItemMetadataRecord.Columns.account == folder.account)
            .filter(ItemMetadataRecord.hasServerUrl(equalTo: folder.remotePath(), includingDescendants: true))
            .filter(condition)
            .select(ItemMetadataRecord.Columns.ocId)
            .contains(OpenFailureRecord.Columns.itemIdentifier)
    }

    private func failure(_ kind: SyncFailureKind, of operation: SyncOperation, at date: Date, in db: Database) throws -> OpenFailureRecord {
        let (name, path) = try nameAndPath(of: operation, in: db)
        return OpenFailureRecord(
            itemIdentifier: operation.item.rawValue, operation: operation.kind.rawValue, name: name, path: path, kind: kind.rawValue, date: date.timeIntervalSinceReferenceDate,
            putsInTrash: operation.putsInTrash
        )
    }

    func nameAndPath(of operation: SyncOperation, in db: Database) throws -> (name: String, path: String?) {
        let row = operation.concernsSystemContainer ? nil : try rows.itemMetadata(ocId: operation.item.rawValue, in: db)?.metadata
        let name = operation.name ?? row?.fileName ?? ""
        let folder: String? = if let parent = operation.parent, parent != .rootContainer {
            try rows.itemMetadata(ocId: parent.rawValue, in: db)?.metadata.remotePath()
        } else {
            operation.parent == nil ? row?.serverUrl : account.davFilesUrl
        }
        // In the Trash the server's name has a suffix, which macOS does not show.
        let shownName = operation.name ?? row.map { Item.filename(for: $0) } ?? ""
        return (shownName, name.isEmpty ? nil : folder.flatMap { account.filesRootRelativePath(for: $0 + "/" + name) })
    }
}
