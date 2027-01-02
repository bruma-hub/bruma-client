//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudFileProviderXPC
import NextcloudKit
import os

///
/// The file provider domain's metadata database.
///
/// It owns the units which work on the database, such as ``PendingUploads`` and ``ListingMerge``, and has the simple reads and writes itself. Every method enters the database exactly once, through ``MetadataDatabase``, and does its work in a worker which takes the open `Database`. Workers call only other workers, because the database access methods are not reentrant. Results leave the database as value types.
///
public final class FilesDatabaseManager: Sendable {
    public enum ErrorCode: Int {
        case metadataNotFound = -1000
        case parentMetadataNotFound = -1001
    }

    public enum ErrorUserInfoKey: String {
        case missingParentServerUrlAndFileName = "MissingParentServerUrlAndFileName"
    }

    static let errorDomain = "FilesDatabaseManager"

    /// Why the database could not be opened. The domain must not be set up until a later attempt succeeds.
    public enum OpenError: Error {
        /// Neither a custom nor the default support directory is available.
        case noDatabaseDirectory
        /// A Realm database exists but could not be imported; it is left in place for the next attempt.
        case importFailed(URL)
        /// The database file could not be opened or migrated.
        case openFailed(URL, underlying: any Error)
        /// The database is missing, damaged or of a newer build, and the user decides what happens to it.
        case unusable(DatabaseFault)
        /// What the user answered about is not wrong anymore.
        case problemGone
    }

    static func error(code: ErrorCode, userInfo: [String: String]) -> NSError {
        NSError(domain: errorDomain, code: code.rawValue, userInfo: userInfo)
    }

    static func parentMetadataNotFoundError(for metadata: SendableItemMetadata) -> NSError {
        error(
            code: .parentMetadataNotFound,
            userInfo: [ErrorUserInfoKey.missingParentServerUrlAndFileName.rawValue: metadata.serverUrl]
        )
    }

    let logger: FileProviderLogger
    let account: Account
    let database: MetadataDatabase
    let rows: ItemRows
    let placement: FolderPlacement
    let transfers: TransferOwnership
    let uploads: PendingUploads
    let listingMerge: ListingMerge
    let listingPages: ListingPages
    let itemReadMerge: ItemReadMerge

    /// See ``SyncTimeCorrection``.
    let syncTimeCorrection: SyncTimeCorrection

    var storeIdentity: String {
        database.storeIdentity
    }

    /// Whether opening it repaired the file without losing a row.
    let wasRepaired: Bool

    /// Location of the database file, `nil` when the database lives in memory.
    let databaseURL: URL?

    /// Downloads of this domain which the system has not yet reported as materialized, kept here because one process can host several domains and each has its own manager.
    let pendingMaterializations = PendingMaterializationRegistry()

    /// Set by a working-set pass which stopped at its budget, consumed when its last batch is acknowledged. Kept here, with the domain, because the framework may deliver that batch through another enumerator.
    let workingSetResumeRequest = ResumeRequest()

    /// See ``WorkingSetScanProgress``.
    let workingSetScanProgress = WorkingSetScanProgress()

    /// See ``OwnLocks``.
    let ownLocks = OwnLocks()

    /// See ``LockRequestTurns``.
    let lockRequestTurns = LockRequestTurns()

    /// See ``LockEndSignal``.
    let lockEndSignal = LockEndSignal()

    /// See ``FolderDeletionChecks``.
    let folderDeletionChecks = FolderDeletionChecks()

    /// The settings of the domain.
    let domainDefaults: FileProviderDomainDefaults

    /// For files with the contents of items. It lies in the domain's directory of the app group, so that the app erases
    /// them with the account, also when no extension runs.
    var temporaryDirectory: URL {
        let parent = databaseURL?.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory
        let directory = parent.appendingPathComponent("tmp", isDirectory: true)
        // A failure shows when a file is written there.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// See ``whenFolderCountsChange(_:)``.
    let folderCountHandler = OSAllocatedUnfairLock<(@Sendable (Set<String>) -> Void)?>(initialState: nil)

    /// See ``ComparedVersions``.
    let comparedVersions = ComparedVersions()

    /// See ``FailureState``.
    let failureState = OSAllocatedUnfairLock(uncheckedState: FailureState())
    /// The kept folders which a listing reads now.
    let keptListingsUnderWay = OSAllocatedUnfairLock(initialState: Set<String>())
    /// In the order they began.
    let runningKeeps = OSAllocatedUnfairLock(initialState: [RunningKeep]())

    ///
    /// Open the domain's database, creating, importing or migrating it as needed.
    ///
    /// A database which is missing, damaged or left behind by a newer build is not replaced here, see ``resolve(_:databaseDirectory:fileProviderDomainIdentifier:log:defaults:)``. Damage which can be repaired without losing a row is, see ``DatabaseRepair``. A Realm database left behind by an older build is imported (see ``RealmStoreImporter``). Item sync times from the future are set to the current time when the database opens and whenever the system clock is set.
    ///
    /// - Parameters:
    ///     - account: The Nextcloud account for which the database is being created.
    ///     - customDatabaseDirectory: Optional custom directory where the database files should be stored. If not provided, the default directory will be used.
    ///     - fileProviderDomainIdentifier: The domain whose data this database holds; also names the file.
    ///     - log: The log to write to.
    ///     - defaults: Where the domain's settings, including the last seen store version, are kept.
    ///     - notificationCenter: Where the system announces that its clock was set.
    ///
    /// - Throws: ``OpenError`` when no usable database can be opened. The caller must not set the domain up with a substitute, because nothing written to one would survive, and the next attempt may well succeed.
    ///
    public init(account: Account, databaseDirectory customDatabaseDirectory: URL? = nil, fileProviderDomainIdentifier: NSFileProviderDomainIdentifier, log: any FileProviderLogging, defaults: UserDefaults = .standard, notificationCenter: NotificationCenter = .default) throws {
        self.account = account
        logger = FileProviderLogger(category: "FilesDatabaseManager", log: log)

        guard let databaseLocation = MetadataDatabase.databaseLocation(in: customDatabaseDirectory, for: fileProviderDomainIdentifier) else {
            logger.fault("Neither custom nor default database directory defined!")
            throw OpenError.noDatabaseDirectory
        }

        let databaseDirectory = databaseLocation.deletingLastPathComponent()
        databaseURL = databaseLocation

        var domainDefaults = FileProviderDomainDefaults(identifier: fileProviderDomainIdentifier, log: log, defaults: defaults)
        let realmLocation = databaseDirectory
            .appendingPathComponent(fileProviderDomainIdentifier.rawValue)
            .appendingPathExtension("realm")

        do {
            try DatabaseRepair.finishInstalling(at: databaseLocation)
        } catch {
            throw OpenError.openFailed(databaseLocation, underlying: error)
        }

        let hasFile = try Self.requireUsable(databaseLocation, realmLocation: realmLocation, defaults: domainDefaults, isCustomDirectory: customDatabaseDirectory != nil)

        if let seen = StoreVersionGuard.recordedVersion(at: databaseLocation), seen < StoreVersion.current, seen > 0 {
            logger.info("Migrating the metadata database.", [.url: databaseLocation.path, .name: "store version \(seen) to \(StoreVersion.current)"])
        }

        // The import replaces the database.
        if hasFile, FileManager.default.fileExists(atPath: realmLocation.path) {
            do {
                try DatabaseRepair.keepCopy(of: databaseLocation)
            } catch {
                throw OpenError.openFailed(databaseLocation, underlying: error)
            }
        }

        if RealmStoreImporter.importIfNeeded(realmURL: realmLocation, sqliteURL: databaseLocation, logger: logger) == .failed {
            // The next start retries the import; until then nothing may be written which that import would replace.
            throw OpenError.importFailed(realmLocation)
        }

        var repaired = false

        if hasFile, domainDefaults.damagedDatabasePath == databaseLocation.path {
            try Self.repairWithoutLoss(at: databaseLocation, logger: logger)
            domainDefaults.damagedDatabasePath = nil
            repaired = true
        }

        let isReplacement = domainDefaults.latestSeenDatabaseVersion != nil
        // Not through `self`, which is not complete yet.
        let openLogger = logger
        func open() throws -> MetadataDatabase {
            try MetadataDatabase(at: databaseLocation, label: fileProviderDomainIdentifier.rawValue, isReplacement: isReplacement, logger: openLogger)
        }

        do {
            database = try open()
        } catch let OpenError.openFailed(_, underlying) where DatabaseHealth.isDamage(underlying) {
            try Self.repairWithoutLoss(at: databaseLocation, logger: logger)
            database = try open()
            repaired = true
        }

        wasRepaired = repaired

        // Its setter only writes to `UserDefaults`, which any thread may.
        nonisolated(unsafe) let damageMarker = domainDefaults
        database.health.whenDamaged { damageMarker.damagedDatabasePath = databaseLocation.path }

        rows = ItemRows(account: account, logger: logger)
        placement = FolderPlacement(rows: rows, logger: logger)
        transfers = TransferOwnership(storeIdentity: database.storeIdentity)
        uploads = PendingUploads(account: account, database: database, rows: rows, transfers: transfers, logger: logger)
        syncTimeCorrection = SyncTimeCorrection(database: database, notificationCenter: notificationCenter)
        let listingRules = ListingRules(transfers: transfers, ownLocks: ownLocks)
        listingMerge = ListingMerge(account: account, database: database, rows: rows, placement: placement, rules: listingRules, logger: logger)
        listingPages = ListingPages(account: account, database: database, rows: rows, placement: placement, syncTimeCorrection: syncTimeCorrection, rules: listingRules, logger: logger)
        itemReadMerge = ItemReadMerge(database: database, rows: rows, placement: placement, rules: listingRules, logger: logger)
        logger.info("Opened metadata database.", [.url: databaseLocation.path])
        domainDefaults.latestSeenDatabaseVersion = StoreVersion.current
        domainDefaults.databasePath = databaseLocation.path
        self.domainDefaults = domainDefaults

        repairPersistedLogicalAddresses()
        syncTimeCorrection.clampFutureSyncTimes()
        withdrawTrashOnce(domainDefaults)
        reportFoldersForNewDeletionWarningLimit()

        syncTimeCorrection.followClock()
    }

    // MARK: - Access

    ///
    /// Concurrent queue for synchronous database calls made from an `async` context, concurrent
    /// because the pool already serialises writes and runs reads in parallel.
    ///
    private let blockingCallQueue: DispatchQueue = {
        let queue = DispatchQueue(
            label: "com.nextcloud.desktopclient.fileprovider.database", qos: .userInitiated, attributes: .concurrent
        )
        queue.setSpecific(key: blockingCallQueueKey, value: ())
        return queue
    }()

    private static let blockingCallQueueKey = DispatchSpecificKey<Void>()

    /// Whether the caller is running on ``blockingCallQueue``.
    var isOnBlockingCallQueue: Bool {
        DispatchQueue.getSpecific(key: Self.blockingCallQueueKey) != nil
    }

    ///
    /// Run `work` on ``blockingCallQueue``, suspending the caller rather than blocking a thread of the
    /// cooperative pool while SQLite waits for the writer or for a free reader.
    ///
    /// `work` calls the synchronous methods of this type, each of which enters the database on its own, so it must not run inside another database access.
    ///
    public func perform<T: Sendable>(
        _ work: @escaping @Sendable (FilesDatabaseManager) -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            blockingCallQueue.async { continuation.resume(returning: work(self)) }
        }
    }

    // MARK: - Lookups

    public func anyItemMetadatasForAccount(_ account: String) -> Bool {
        database.read("Could not look up whether the account has any item metadata.", [.account: account]) { db in
            try !ItemMetadataRecord.filter(ItemMetadataRecord.Columns.account == account).isEmpty(db)
        } ?? false
    }

    public func itemMetadata(ocId: String) -> SendableItemMetadata? {
        database.read("Could not look up item metadata.", [.item: ocId]) { db in
            try rows.itemMetadata(ocId: ocId, in: db)?.metadata
        } ?? nil
    }

    /// The stored rows for the given identifiers, keyed by identifier, with identifiers without a row absent, or `nil` when the read failed.
    func itemMetadatas(ocIds: [String]) -> [String: SendableItemMetadata]? {
        database.read("Could not look up item metadata by identifiers.") { db in
            try rows.itemMetadatas(ocIds: ocIds, in: db).mapValues(\.metadata)
        }
    }

    public func itemMetadata(_ identifier: NSFileProviderItemIdentifier) -> SendableItemMetadata? {
        itemMetadata(ocId: identifier.rawValue)
    }

    /// Look up metadata for a server operation, skipping deleted items and pending conflict copies.
    func itemMetadataForRemoteAction(_ identifier: NSFileProviderItemIdentifier) -> SendableItemMetadata? {
        guard let metadata = itemMetadata(identifier), metadata.allowsRemoteActions else { return nil }
        return metadata
    }

    /// Return whether metadata exists for any numeric WebDAV file ID received from notify-push.
    public func containsAnyItemMetadata(fileIds: Set<String>) -> Bool {
        guard !fileIds.isEmpty else {
            return false
        }

        return database.read("Could not look up item metadata by file identifiers.") { db in
            for chunk in Array(fileIds).chunked(into: MetadataDatabase.inClauseChunkSize) {
                if try !ItemMetadataRecord.filter(chunk.contains(ItemMetadataRecord.Columns.fileId)).isEmpty(db) {
                    return true
                }
            }

            return false
        } ?? false
    }

    ///
    /// Look up the item metadata by its account identifier and remote address.
    ///
    /// - Parameters:
    ///     - account: The account this item is scoped by.
    ///     - remoteURL: The full remote URL of the item as a `String`.
    ///
    /// - Returns: Metadata related to the item found by the parameters.
    ///
    public func itemMetadata(account: String, locatedAtRemoteUrl rawRemoteURL: String) -> SendableItemMetadata? {
        database.read("Could not look up item metadata by remote URL.", [.account: account, .url: rawRemoteURL]) { db in
            try rows.itemMetadata(account: account, locatedAtRemoteUrl: rawRemoteURL, in: db)?.metadata
        } ?? nil
    }

    ///
    /// Fetch the metadata object for the root container of the given account.
    ///
    /// This is useful for when you have only the `NSFileProviderItemIdentifier.rootContainer` but no `ocId` to look up metadata by.
    ///
    public func rootItemMetadata(account: Account) -> SendableItemMetadata? {
        database.read("Could not look up the root item metadata.", [.account: account.ncKitAccount]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.account == account.ncKitAccount
                        && ItemMetadataRecord.Columns.directory == true
                        && ItemMetadataRecord.Columns.path == Account.webDavFilesUrlSuffix
                )
                .order(ItemMetadataRecord.Columns.ocId)
                .fetchRecord(db, logger: logger)?
                .metadata
        } ?? nil
    }

    public func itemMetadatas(account: String) -> [SendableItemMetadata] {
        database.read("Could not fetch the account's item metadata.", [.account: account]) { db in
            try ItemMetadataRecord
                .filter(ItemMetadataRecord.Columns.account == account)
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        } ?? []
    }

    public func itemMetadatas(
        account: String, underServerUrl serverUrl: String
    ) -> [SendableItemMetadata] {
        database.read("Could not fetch the item metadata under a server URL.", [.account: account, .url: serverUrl]) { db in
            try ItemMetadataRecord
                .filter(
                    ItemMetadataRecord.Columns.account == account
                        && ItemMetadataRecord.hasServerUrl(equalTo: serverUrl, includingDescendants: true)
                )
                .fetchRecords(db, logger: logger)
                .map(\.metadata)
        } ?? []
    }

    ///
    /// Resolve the parent's "Always keep downloaded" flag for a metadata
    /// that is about to be persisted as a fresh row.
    ///
    /// Mirrors the inheritance applied to locally-created items in
    /// `Item+Create.swift` so a sibling appearing via remote enumeration
    /// acquires the same `contentPolicy` and Finder overlay without the user
    /// having to re-toggle the parent.
    ///
    /// Checking only the immediate parent is sufficient: the recursive
    /// enable in `Item.set(keepDownloaded:domain:)` sets the flag on every
    /// then-known descendant of the pinned ancestor, so every intermediate
    /// directory between the pin root and this new item is itself pinned.
    ///
    /// Falls back to the root container when no parent row exists at the
    /// item's `serverUrl` — items directly under the user's home are stored
    /// against a synthesised root keyed by ocId, not by serverUrl/fileName.
    ///
    func inheritedKeepDownloaded(for metadata: SendableItemMetadata) -> Bool {
        database.read("Could not look up the inherited keep-downloaded flag.", [.item: metadata.ocId]) { db in
            try rows.inheritedKeepDownloaded(for: metadata, in: db)
        } ?? false
    }

    // MARK: - Writing

    /// Persist `metadata`, evicting any other live row at its logical address first.
    ///
    /// - Parameter durability: ``WriteDurability/full`` unless the row only mirrors the server.
    ///
    public func addItemMetadata(_ metadata: SendableItemMetadata, durability: WriteDurability = .full) {
        database.write("Failed to add item metadata.", [.item: metadata.ocId, .name: metadata.fileName, .url: metadata.serverUrl], durability: durability) { db in
            try rows.insertItemMetadata(metadata, in: db)
        }
    }

    /// Set the given `downloaded` and `visitedDirectory` values of several rows in one write transaction, leaving every other column and every missing row untouched; a failure discards the whole batch.
    ///
    /// - Parameter durability: ``WriteDurability/full`` unless the flags only mirror the system's materialized set, which the next reconciliation pass rebuilds.
    ///
    func setMaterializationStates(_ states: [(ocId: String, downloaded: Bool?, visitedDirectory: Bool?)], durability: WriteDurability = .full) {
        guard !states.isEmpty else { return }

        database.write("Failed to update the materialization state of item metadata records.", durability: durability) { db in
            for state in states {
                var assignments = [ColumnAssignment]()

                if let downloaded = state.downloaded {
                    assignments.append(ItemMetadataRecord.Columns.downloaded.set(to: downloaded))
                }

                if let visitedDirectory = state.visitedDirectory {
                    assignments.append(ItemMetadataRecord.Columns.visitedDirectory.set(to: visitedDirectory))
                }

                guard !assignments.isEmpty else { continue }

                try ItemMetadataRecord
                    .filter(key: state.ocId)
                    .updateAll(db, assignments)
            }
        }
    }

    ///
    /// Mark an item as deleted.
    ///
    /// This is a soft delete and does not actually delete data for which there is ``removeItemMetadata(ocId:)``.
    ///
    /// - Parameters:
    ///     - ocId: The unique identifier of the item.
    ///
    @discardableResult public func deleteItemMetadata(ocId: String) -> Bool {
        database.write("Could not mark item as deleted.", [.item: ocId]) { db in
            try ItemMetadataRecord
                .filter(key: ocId)
                .updateAll(db, ItemMetadataRecord.Columns.deleted.set(to: true))
            logger.debug("Marked item as deleted.", [.item: ocId])
            return true
        } ?? false
    }

    ///
    /// Hard delete an item.
    ///
    /// Unlike ``deleteItemMetadata(ocId:)``, this actually deletes a data record.
    ///
    /// - Parameters:
    ///     - ocId: The unique identifier of the item.
    ///
    public func removeItemMetadata(ocId: String) {
        database.write("Could not remove item metadata.", [.item: ocId]) { db in
            _ = try ItemMetadataRecord.deleteOne(db, key: ocId)
            logger.debug("Removed item metadata from database.", [.item: ocId])
        }
    }

    public func renameItemMetadata(ocId: String, newServerUrl: String, newFileName: String) {
        database.write("Could not rename filename of item metadata with ocID: \(ocId) to proposed name \(newFileName) at proposed serverUrl \(newServerUrl).") { db in
            try rows.renameItemMetadata(ocId: ocId, newServerUrl: newServerUrl, newFileName: newFileName, in: db)
        }
    }

    func reconcileCompletedMove(
        ocId: String,
        sourcePath: String,
        newServerUrl: String,
        newFileName: String,
        isCancelled: @Sendable @escaping () -> Bool
    ) async throws -> SendableItemMetadata {
        try await database.writer.writeWithoutTransaction { db in
            try self.database.writeTransaction(in: db, durability: .full) { db in
                guard !isCancelled() else { throw CancellationError() }
                guard var metadata = try rows.itemMetadata(ocId: ocId, in: db)?.metadata, !metadata.deleted else {
                    throw ErrorPolicy.error(for: .changedMeanwhile)
                }
                if metadata.hasSameRemotePath(as: newServerUrl + "/" + newFileName) {
                    return metadata
                }
                guard metadata.hasSameRemotePath(as: sourcePath) else {
                    throw ErrorPolicy.error(for: .changedMeanwhile)
                }

                metadata.serverUrl = newServerUrl
                metadata.fileName = newFileName
                metadata.fileNameView = newFileName
                metadata.lockToken = nil
                // Stamped, so a listing of the new parent started before the move does not take the row for one it never returned.
                metadata.syncTime = Date()
                _ = try placement.placeDirectory(metadata, in: db)
                try rows.insertItemMetadata(metadata, in: db)
                guard !isCancelled() else { throw CancellationError() }
                return try rows.withStoredPins([metadata], in: db)[0]
            }
        }
    }

    public func parentItemIdentifierFromMetadata(
        _ metadata: SendableItemMetadata
    ) -> NSFileProviderItemIdentifier? {
        let homeServerFilesUrl = metadata.urlBase + Account.webDavFilesUrlSuffix + metadata.userId
        let trashServerFilesUrl = metadata.urlBase + Account.webDavTrashUrlSuffix + metadata.userId + "/trash"
        // Children of the files root can carry the path the DAV response parser normalized, and only a path ending like the files root can be that.
        let isInFilesRoot = metadata.serverUrl == homeServerFilesUrl
            || metadata.serverUrl.hasSuffix(Account.webDavFilesUrlSuffix + metadata.userId)
            && Account.davResponseForms(of: homeServerFilesUrl, below: metadata.urlBase).contains(metadata.serverUrl)

        if isInFilesRoot {
            return .rootContainer
        } else if metadata.serverUrl == trashServerFilesUrl {
            return .trashContainer
        }

        guard let parentDirectoryMetadata = parentDirectoryMetadataForItem(metadata) else {
            logger.error("Could not get item parent directory item metadata for metadata.", [.item: metadata.ocId])

            return nil
        }

        return NSFileProviderItemIdentifier(parentDirectoryMetadata.ocId)
    }
}
