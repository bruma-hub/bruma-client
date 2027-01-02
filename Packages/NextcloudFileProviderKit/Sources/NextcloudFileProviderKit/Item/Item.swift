//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
@preconcurrency import FileProvider
import NextcloudKit
import UniformTypeIdentifiers

///
/// Data model implementation for file provider items as defined by the file provider framework and `NSFileProviderItemProtocol`.
///
public final class Item: NSObject, NSFileProviderItem, Sendable {
    public enum FileProviderItemTransferError: Error {
        case downloadError
        case uploadError
    }

    public let dbManager: FilesDatabaseManager
    public let metadata: SendableItemMetadata
    public let parentItemIdentifier: NSFileProviderItemIdentifier
    public let account: Account
    public let remoteInterface: RemoteInterface

    let displayFileActions: Bool
    let remoteSupportsTrash: Bool

    /// The stored lock can outlive the real one, because the server drops a lapsed lock only when it next reads or cleans up the lock. A lock without a known timeout counts as held.
    private var lockHasExpired: Bool {
        guard let lockTimeOut = metadata.lockTimeOut else {
            return false
        }

        return lockTimeOut <= Date()
    }

    private var lockStateAllowsModifications: Bool {
        metadata.lock == false || lockHasExpired || metadata.isUserLocked(by: account.id) || (
            metadata.lockOwnerType == NKLockType.token.rawValue &&
                account.id == metadata.lockOwner &&
                metadata.lockToken != nil
        )
    }

    public var itemIdentifier: NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(metadata.ocId)
    }

    public var capabilities: NSFileProviderItemCapabilities {
        var capabilities: NSFileProviderItemCapabilities = []
        let permissions = metadata.permissions.uppercased()

        if permissions.contains("G"), metadata.directory { // Readable
            capabilities.insert(.allowsContentEnumerating)
        } else if permissions.contains("G") {
            capabilities.insert(.allowsReading)
        }

        let allowsModifications = lockStateAllowsModifications
        // Deleting a pending conflict copy only discards the synthetic local item.
        if metadata.isPendingConflictCopy || (allowsModifications && permissions.contains("D")) {
            capabilities.insert(.allowsDeleting)
        }
        // The server's trash lists no permissions. A pending conflict copy that cannot be trashed can only be deleted at once, with the edit.
        let mayBeTrashed = metadata.isPendingConflictCopy || (allowsModifications && (permissions.contains("D") || metadata.isTrashed))
        if remoteSupportsTrash, mayBeTrashed, !isLockFileName(filename) {
            capabilities.insert(.allowsTrashing)
        }

        if allowsModifications {
            if permissions.contains("W"), !metadata.directory { // Updateable (file)
                capabilities.insert(.allowsWriting)
            }

            if permissions.contains("NV"), !metadata.isPendingConflictCopy { // Renameable, moveable
                capabilities.formUnion([.allowsRenaming, .allowsReparenting])
            }

            if permissions.contains("CK"), metadata.directory { // Folder not changeable but adding sub-files & -folders
                capabilities.insert(.allowsWriting)
            }
        }

        // Intentionally NOT vending `.allowsExcludingFromSync`: Finder's "Do not
        // synchronize" is delivered to the extension as an ordinary `deleteItem` call
        // (the system force-downloads the item, then deletes it), and the framework gives
        // no way to distinguish that from a genuine delete — `NSFileProviderDeleteItemOptions`
        // has only `.recursive`, and `NSFileProviderRequest`'s actor flags are documented
        // as invalid for the sync-up methods (createItem/modifyItem/deleteItem). As a
        // result `Item.delete` would issue a real server-side DELETE and the file would
        // disappear from the server and other devices. Do not re-add without a safe,
        // provider-driven exclusion path (custom action → requestModificationOfFields →
        // modifyItem returns `.excludedFromSync` → deleteItem recognizes the excluded item
        // and skips the remote delete).

        return capabilities
    }

    /// To be raised when ``userInfo`` gets another meaning.
    private static let userInfoRevision = 1

    public var itemVersion: NSFileProviderItemVersion {
        // `metadataVersion` embeds the running extension's `CFBundleShortVersionString`
        // alongside the server etag so the framework's cached snapshot is detected as stale
        // after any extension update that changes how `userInfo` / `contentPolicy` /
        // `fileSystemFlags` / etc. are derived from `metadata`. Without the extension-version
        // component, an item whose server etag is unchanged would carry the same
        // `metadataVersion` we previously handed the framework, the framework would treat
        // its cached snapshot as still valid, and the new derivations would never reach the
        // system — leaving e.g. the `displayOpenInBrowser` / `displayCopyInternalLink`
        // userInfo keys missing on items enumerated by older builds. `contentVersion` normally
        // follows the etag, but lock-only etag transitions preserve the prior value because the
        // file bytes did not change. Existing rows without that separately stored value fall back
        // to the etag.
        //
        let extensionVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        // The extension version stays the same between builds, and the settings change without the item.
        let settings = dbManager.domainDefaults
        var metadataVersionString = "\(metadata.etag)|\(extensionVersion)"
        metadataVersionString += "|\(Self.userInfoRevision)\(settings.serverCanLock ? 1 : 0)\(settings.serverCanShare ? 1 : 0)"
        let includesLocation = metadata.isPendingConflictCopy || metadata.awaitsUploadVerification
        if includesLocation {
            metadataVersionString += "|\(parentItemIdentifier.rawValue)|\(metadata.fileName)"
            metadataVersionString += "|\(requiresExplicitConflictCopyRecovery)"
        }

        // Reacquiring an existing lock can restore the local token without changing the etag.
        // Include the resulting capability state so File Provider re-reads the item as writable.
        if metadata.lock {
            metadataVersionString += "|\(lockStateAllowsModifications)"
        }

        // A directory's `displayEvictDescendants` ("Remove downloaded items")
        // depends on whether it holds an evictable descendant file — state that
        // lives outside the folder's own etag. Fold that boolean into
        // `metadataVersion` so the framework detects its cached snapshot as stale
        // and re-reads the recomputed `userInfo` when a descendant materializes or
        // is evicted. Without this, the ancestor-refresh nudge (see
        // `FileProviderExtension.materializedItemsDidChange`) would hand back an
        // unchanged version and the framework would drop the update — the same
        // versioning rationale as the extension-version component above. A bool
        // suffices: it flips exactly at the 0↔≥1 boundary where
        // the folder action itself flips, so it does not over-invalidate on every
        // descendant change.
        if metadata.directory {
            metadataVersionString += "|\(dbManager.hasEvictableDescendantFile(directoryMetadata: metadata))"
            // The deletion alert reads both from `userInfo`.
            let warning = deletionWarning
            metadataVersionString += "|\(warning.limit)|\(warning.fileCount ?? 0)"
        }

        let contentVersion = metadata.fileProviderContentVersion ?? metadata.etag
        let attributes = Data(metadataVersionString.utf8)
        // A fresh base at a rediscovered location can request a new move to the original destination.
        let metadataVersion = includesLocation ? Data(SHA256.hash(data: attributes)) : attributes
        return NSFileProviderItemVersion(
            contentVersion: Data(contentVersion.utf8),
            metadataVersion: metadataVersion
        )
    }

    public var filename: String {
        Self.filename(for: metadata)
    }

    static func filename(for metadata: any ItemMetadata) -> String {
        metadata.isTrashed && !metadata.trashbinFileName.isEmpty ?
            metadata.trashbinFileName : !metadata.fileName.isEmpty ?
            metadata.fileName : "unnamed file"
    }

    public var contentType: UTType {
        Self.contentType(for: metadata)
    }

    static func contentType(for metadata: any ItemMetadata) -> UTType {
        let filename = Self.filename(for: metadata)
        if metadata.ocId == NSFileProviderItemIdentifier.rootContainer.rawValue || (metadata.contentType.isEmpty && metadata.directory) {
            return .folder
        } else if metadata.contentType == "httpd/unix-directory", metadata.directory {
            let filenameComponents = filename.components(separatedBy: ".")

            if filenameComponents.count > 1, let ext = filenameComponents.last {
                // macOS makes up a type for an unknown ending, which is no folder.
                guard let type = UTType(filenameExtension: ext, conformingTo: .directory), !type.isDynamic else { return .folder }
                return type
            }

            return .folder
        } else if !metadata.contentType.isEmpty, let type = UTType(metadata.contentType) {
            return type
        }

        let filenameExtension = filename.components(separatedBy: ".").last ?? ""

        return UTType(filenameExtension: filenameExtension) ?? .content
    }

    public var documentSize: NSNumber? {
        NSNumber(value: metadata.size)
    }

    public var creationDate: Date? {
        metadata.creationDate as Date
    }

    public var lastUsedDate: Date? {
        metadata.date as Date
    }

    public var contentModificationDate: Date? {
        metadata.date as Date
    }

    public var isDownloaded: Bool {
        metadata.directory || metadata.downloaded
    }

    public var isDownloading: Bool {
        metadata.isDownload
    }

    public var downloadingError: Error? {
        if metadata.status == Status.downloadError.rawValue {
            return FileProviderItemTransferError.downloadError
        }
        return nil
    }

    public var isUploaded: Bool {
        metadata.uploaded
    }

    private var requiresExplicitConflictCopyRecovery: Bool {
        metadata.requiresExplicitConflictCopyRecovery || dbManager.uploads.conflictCopyWasPublishedAtAnotherPath(metadata)
    }

    public var isUploading: Bool {
        metadata.isUpload && !requiresExplicitConflictCopyRecovery
    }

    static var unconfirmedConflictCopyUploadError: any Error {
        ErrorPolicy.error(
            for: .unconfirmedConflictCopy,
            userInfo: [
                NSLocalizedDescriptionKey: String(
                    localized: "The upload could not be confirmed. To keep your edits, copy this file to a local folder that isn't synced.",
                    bundle: .module
                ),
                NSLocalizedRecoverySuggestionErrorKey: String(
                    localized: "Before uploading the saved file, check whether a copy already exists on the server.",
                    bundle: .module
                )
            ]
        )
    }

    public var uploadingError: Error? {
        if requiresExplicitConflictCopyRecovery {
            Self.unconfirmedConflictCopyUploadError
        } else if metadata.hasUploadError {
            FileProviderItemTransferError.uploadError
        } else {
            nil
        }
    }

    public var isShared: Bool {
        false // !metadata.shareType.isEmpty // Interim solution to counteract Finder misleadingly displaying shared items with an iCloud branded banner.
    }

    public var isSharedByCurrentUser: Bool {
        false // isShared && metadata.ownerId == account.id // Interim solution to counteract Finder misleadingly displaying shared items with an iCloud branded banner.
    }

    public var ownerNameComponents: PersonNameComponents? {
        guard isShared, !isSharedByCurrentUser else { return nil }
        let formatter = PersonNameComponentsFormatter()
        return formatter.personNameComponents(from: metadata.ownerDisplayName)
    }

    ///
    /// The number of items directly inside this container, or `nil` when the directory has not been
    /// enumerated and its contents are therefore unknown.
    ///
    public var childItemCount: NSNumber? {
        guard metadata.directory else { return nil }

        let known = dbManager.childItemCount(directoryMetadata: metadata)

        // Any children at all means the database has something to say.
        guard known == 0 else { return NSNumber(integerLiteral: known) }

        // Zero is ambiguous, and `visitedDirectory` separates a directory that has been read
        // and is empty from one that simply holds no rows yet.
        return metadata.visitedDirectory ? NSNumber(integerLiteral: 0) : nil
    }

    public var fileSystemFlags: NSFileProviderFileSystemFlags {
        if metadata.isLockFileOfLocalOrigin {
            return [
                .hidden,
                .userReadable,
                .userWritable
            ]
        }

        // `lockStateAllowsModifications` already treats a lapsed lock as released.
        if metadata.lock, !lockStateAllowsModifications {
            return [
                .userReadable
            ]
        }

        return [
            .userReadable,
            .userWritable
        ]
    }

    /// What the rules of the deletion alert read from a folder. One file above the limit decides, so no more are counted.
    private var deletionWarning: (limit: Int, fileCount: Int?) {
        let limit = dbManager.domainDefaults.deletionWarningLimit
        // Nothing is compared at Never, and the top-level folders cannot be deleted.
        let isCounted = limit < FileProviderDomainDefaults.neverWarnsLimit && ![.rootContainer, .trashContainer].contains(itemIdentifier)
        return (limit, isCounted ? dbManager.knownFileCount(below: metadata, atMost: limit + 1) : nil)
    }

    public var userInfo: [AnyHashable: Any]? {
        var userInfoDict = [AnyHashable: Any]()
        userInfoDict["allowsRemoteActions"] = metadata.allowsRemoteActions
        userInfoDict["displayFileActions"] = displayFileActions && metadata.allowsRemoteActions

        if metadata.lock, metadata.allowsRemoteActions {
            // Can be used to display lock/unlock context menu entries for FPUIActions
            // Note that only files, not folders, should be lockable/unlockable
            userInfoDict["locked"] = metadata.lock
        }

        let lockable = dbManager.domainDefaults.serverCanLock
            && metadata.allowsRemoteActions
            && !metadata.directory
            && !metadata.isTrashed
            && !metadata.isLockFileOfLocalOrigin
            && metadata.uploaded
            && !metadata.fileId.isEmpty
        userInfoDict["displayLock"] = lockable && metadata.permissions.uppercased().contains("W") && (!metadata.lock || lockHasExpired)
        userInfoDict["displayUnlock"] = lockable && metadata.isUserLocked(by: account.id)

        userInfoDict["displayKeepDownloaded"] = !metadata.keepDownloaded
        userInfoDict["displayAllowAutoEvicting"] = metadata.keepDownloaded
        // "Remove download" is split into two actions that share the same evict
        // handler but carry different, statically-declared labels:
        //
        // - `displayEvict` → "Remove download", for a *file* whose own payload is
        //   materialized. Files carry that state in `downloaded`.
        // - `displayEvictDescendants` → "Remove downloaded items", for a *folder*
        //   (including the root) that holds at least one *evictable* descendant
        //   file: downloaded, not pinned via "Always keep downloaded" (an
        //   individually-pinned descendant is not removable and can't be evicted —
        //   -2008 NonEvictable). Folders never get `downloaded == true`
        //   during sync, and the file label would misdescribe a folder. Sub-folders
        //   alone do not count; unlike the sticky `visitedDirectory`, this clears
        //   itself after eviction because it tracks descendants' `downloaded` flags,
        //   which the materialized-set observer resets.
        //
        // Both are restricted to non-pinned items so the action only appears once
        // the framework has refreshed `contentPolicy` to `.inherited`. This field
        // and `contentPolicy` are read from the same `Item` returned by
        // `item(for:)`, so they always agree — preventing the -2008 NonEvictable
        // race that would otherwise occur if we tried to evict while
        // `requestModification`'s unpin signal was still queued. Pinning a
        // folder recursively sets `keepDownloaded` on the folder itself, so the
        // same guard keeps the folder action hidden until the two-step unpin flow.
        let notPinned = !metadata.keepDownloaded
        if metadata.directory {
            userInfoDict["displayEvict"] = false
            userInfoDict["displayEvictDescendants"] = dbManager.hasEvictableDescendantFile(directoryMetadata: metadata) && notPinned
            // Every folder carries the limit: macOS refreshes inherited values only one level below a changed item.
            let warning = deletionWarning
            userInfoDict["deletionThreshold.inherited"] = warning.limit
            if let fileCount = warning.fileCount {
                userInfoDict["fileCount"] = fileCount
            }
        } else {
            userInfoDict["displayEvict"] = metadata.downloaded && notPinned && !metadata.isPendingConflictCopy
            userInfoDict["displayEvictDescendants"] = false
        }

        // Gate the "Open in browser" context menu action on items that have a
        // server-side counterpart whose private link the main app can resolve.
        // This excludes:
        // - the root and trash pseudo-containers (no fileId, no web page),
        // - lock files of local origin (placeholders not present on the server),
        // - ignored items and freshly-created items that have not been
        //   uploaded yet (`uploaded == false` ⇒ no server-side record).
        // The numeric `fileId` check is defensive — a successfully uploaded
        // item should always carry one, and internal links require it.
        // The main folder has no file ID and stands for all files.
        userInfoDict["displayOpenInBrowser"] = itemIdentifier == .rootContainer || metadata.allowsRemoteActions
            && itemIdentifier != .trashContainer
            && !metadata.isLockFileOfLocalOrigin
            && metadata.uploaded
            && !metadata.fileId.isEmpty

        // Copying and opening an internal link require the same server file ID.
        userInfoDict["displayCopyInternalLink"] = metadata.allowsRemoteActions
            && ![.rootContainer, .trashContainer].contains(itemIdentifier)
            && !metadata.isLockFileOfLocalOrigin
            && metadata.uploaded
            && !metadata.fileId.isEmpty

        // https://docs.nextcloud.com/server/latest/developer_manual/client_apis/WebDAV/basic.html
        if metadata.allowsRemoteActions,
           dbManager.domainDefaults.serverCanShare,
           metadata.permissions.uppercased().contains("R"),
           ![.rootContainer, .trashContainer].contains(itemIdentifier)
        {
            userInfoDict["displayShare"] = true
        }

        return userInfoDict
    }

    public var contentPolicy: NSFileProviderContentPolicy {
        // Without a policy of its own, macOS would take that of the kept folder above.
        if dbManager.isLeftOut(metadata.ocId) {
            return .downloadLazily
        }

        if metadata.keepDownloaded {
            return .downloadEagerlyAndKeepDownloaded
        }

        return .inherited
    }

    public var keepDownloaded: Bool {
        metadata.keepDownloaded
    }

    ///
    /// Factory method to create a root container item.
    ///
    /// - Returns: A file provider item for the root container of the given account.
    ///
    public static func rootContainer(
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        remoteSupportsTrash: Bool,
        log: any FileProviderLogging
    ) -> Item {
        var metadata = SendableItemMetadata(
            ocId: NSFileProviderItemIdentifier.rootContainer.rawValue,
            account: account.ncKitAccount,
            classFile: NKTypeClassFile.directory.rawValue,
            contentType: "", // Placeholder as not set in original code
            creationDate: syntheticContainerFallbackDate,
            date: syntheticContainerFallbackDate,
            directory: true,
            e2eEncrypted: false, // Default as not set in original code
            etag: "", // Placeholder as not set in original code
            fileId: "", // Placeholder as not set in original code
            fileName: "/",
            fileNameView: "/",
            hasPreview: false, // Default as not set in original code
            iconName: "", // Placeholder as not set in original code
            mountType: "", // Placeholder as not set in original code
            ownerId: "", // Placeholder as not set in original code
            ownerDisplayName: "", // Placeholder as not set in original code
            path: "", // Placeholder as not set in original code
            permissions: "RGDNVCK",
            serverUrl: account.davFilesUrl,
            size: 0, // Default as not set in original code
            uploaded: true,
            urlBase: "", // Placeholder as not set in original code
            user: "", // Placeholder as not set in original code
            userId: "" // Placeholder as not set in original code
        )

        // Merge persisted state for the root from the database so that
        // per-item toggles (most importantly `keepDownloaded`) survive across
        // calls to this factory. Without this, the root is always rebuilt
        // with defaults and `userInfo` keeps offering "Always keep downloaded"
        // even after the user has enabled it — `displayKeepDownloaded` /
        // `displayAllowAutoEvicting` and `contentPolicy` all derive from the
        // freshly-synthesised (and therefore stale) metadata.
        metadata.mergePersistedSyntheticContainerState(dbManager: dbManager)

        return Item(
            metadata: metadata,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: false,
            remoteSupportsTrash: remoteSupportsTrash,
            log: log
        )
    }

    public static func trashContainer(
        remoteInterface: RemoteInterface,
        account: Account,
        dbManager: FilesDatabaseManager,
        remoteSupportsTrash: Bool,
        log: any FileProviderLogging
    ) -> Item {
        var metadata = SendableItemMetadata(
            ocId: NSFileProviderItemIdentifier.trashContainer.rawValue,
            account: account.ncKitAccount,
            classFile: NKTypeClassFile.directory.rawValue,
            contentType: "", // Placeholder as not set in original code
            creationDate: syntheticContainerFallbackDate,
            date: syntheticContainerFallbackDate,
            directory: true,
            e2eEncrypted: false, // Default as not set in original code
            etag: "", // Placeholder as not set in original code
            fileId: "", // Placeholder as not set in original code
            fileName: "Trash",
            fileNameView: "Trash",
            hasPreview: false, // Default as not set in original code
            iconName: "", // Placeholder as not set in original code
            mountType: "", // Placeholder as not set in original code
            ownerId: "", // Placeholder as not set in original code
            ownerDisplayName: "", // Placeholder as not set in original code
            path: "", // Placeholder as not set in original code
            permissions: "RGDNVCK",
            serverUrl: account.trashUrl,
            size: 0, // Default as not set in original code
            uploaded: true,
            urlBase: "", // Placeholder as not set in original code
            user: "", // Placeholder as not set in original code
            userId: "" // Placeholder as not set in original code
        )

        // See the matching rationale in `rootContainer(...)`: merge persisted
        // per-item toggles from the database so the trash container does not
        // forget its state between factory invocations.
        metadata.mergePersistedSyntheticContainerState(dbManager: dbManager)

        return Item(
            metadata: metadata,
            parentItemIdentifier: .trashContainer,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: false,
            remoteSupportsTrash: remoteSupportsTrash,
            log: log
        )
    }

    let logger: FileProviderLogger

    public required init(
        metadata: SendableItemMetadata,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        displayFileActions: Bool,
        remoteSupportsTrash: Bool,
        log: any FileProviderLogging
    ) {
        self.metadata = metadata
        self.parentItemIdentifier = parentItemIdentifier
        self.account = account
        logger = FileProviderLogger(category: "Item", log: log)
        self.remoteInterface = remoteInterface
        self.dbManager = dbManager
        self.displayFileActions = displayFileActions
        self.remoteSupportsTrash = remoteSupportsTrash
        super.init()
    }

    public static func storedItem(
        identifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled },
        log: any FileProviderLogging
    ) async -> Item? {
        try? await resolveStoredItem(
            identifier: identifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            taskHandler: taskHandler,
            isCancelled: isCancelled,
            log: log
        )
    }

    static func resolveStoredItem(
        identifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        includeDeleted: Bool = true,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled },
        log: any FileProviderLogging
    ) async throws -> Item {
        func checkCancellation() throws {
            if isCancelled() {
                throw CocoaError(.userCancelled)
            }
        }

        try checkCancellation()
        guard !identifier.rawValue.isEmpty else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
        }

        let remoteSupportsTrash = await dbManager.offersTrash(on: remoteInterface)
        try checkCancellation()

        guard identifier != .rootContainer else {
            return Item.rootContainer(
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                remoteSupportsTrash: remoteSupportsTrash,
                log: log
            )
        }
        guard identifier != .trashContainer else {
            return Item.trashContainer(
                remoteInterface: remoteInterface,
                account: account,
                dbManager: dbManager,
                remoteSupportsTrash: remoteSupportsTrash,
                log: log
            )
        }

        // An item which cannot be read must not be reported as missing.
        guard let stored = dbManager.itemMetadatas(ocIds: [identifier.rawValue]) else {
            throw ErrorPolicy.error(for: .database)
        }
        guard let metadata = stored[identifier.rawValue], includeDeleted || !metadata.deleted else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
        }

        let parentItemIdentifier: NSFileProviderItemIdentifier? = if metadata.isTrashed {
            // Not asked from the server, because the trash lists folders under other identifiers.
            dbManager.parentItemIdentifierFromMetadata(metadata) ?? .trashContainer
        } else {
            await Enumerator.parentItemIdentifierWithRemoteFallback(
                fromMetadata: metadata,
                remoteInterface: remoteInterface,
                account: account,
                dbManager: dbManager,
                taskHandler: taskHandler,
                isCancelled: isCancelled
            )
        }

        try checkCancellation()
        // A failed parent read says nothing about whether the cached child was removed.
        guard let parentItemIdentifier else {
            throw ErrorPolicy.error(for: .awaitingListing)
        }

        // Display File Actions

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: metadata.contentType)

        try checkCancellation()

        return Item(
            metadata: metadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteSupportsTrash,
            log: log
        )
    }

    /// What modifying an item needs to start from.
    enum ModificationSource {
        case stored(Item)
        /// The server confirmed that it does not have the item, so its contents must become a new file.
        case missingOnServer
    }

    ///
    /// Find the item macOS wants to modify. An item the database does not know, for example after the database was replaced, is looked up on the server by its identifier and recorded.
    ///
    /// Reporting such an item as missing makes macOS delete it from disk together with the change.
    ///
    /// - Parameter baseVersion: The content version the change is based on.
    /// - Throws: An error macOS retries when it cannot be decided whether the server has the item, or `noSuchItem` when the server does not have a file whose contents did not change.
    ///
    static func resolveItemToModify(
        _ target: NSFileProviderItem,
        baseVersion: Data,
        changesContents: Bool,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        log: any FileProviderLogging
    ) async throws -> ModificationSource {
        let identifier = target.itemIdentifier
        func storedItem() async throws -> Item {
            try await resolveStoredItem(identifier: identifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
        }

        guard let stored = dbManager.itemMetadatas(ocIds: [identifier.rawValue]) else {
            throw ErrorPolicy.error(for: .database)
        }
        let discardsContents = changesContents && stored[identifier.rawValue]?.deleted == true
        if [.rootContainer, .trashContainer].contains(identifier) || (stored[identifier.rawValue] != nil && !discardsContents) {
            return try await .stored(storedItem())
        }

        let readStartedAt = Date()
        let lookup = try await lookUpOnServer(identifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log)
        guard case var .found(metadata) = lookup else {
            guard changesContents else {
                // A folder can hold edits which macOS did not send yet, so its deletion is left to the next listing. A file the server never had exists only on this Mac.
                let isFolder = target.contentType?.conforms(to: .directory) == true
                var isOnlyLocal = false
                if case .notFromServer = lookup {
                    isOnlyLocal = true
                }
                throw isFolder || isOnlyLocal ? ErrorPolicy.error(for: .awaitingListing) : NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
            }
            // The folder can be gone too, which is asked with the edit. Only one the database cannot name stays undecided.
            if try await recordIfUnknown(target.parentItemIdentifier, includingDeleted: true, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log) != .recorded,
               dbManager.directoryMetadata(ocId: target.parentItemIdentifier.rawValue) == nil
            {
                throw ErrorPolicy.error(for: .awaitingListing)
            }
            return .missingOnServer
        }

        let baseIsKnown = baseVersion != NSFileProviderItemVersion.beforeFirstSyncComponent
            && etagForConditionalWrite(String(data: baseVersion, encoding: .utf8)) != nil
        let isConflict = changesContents && !baseIsKnown
        if changesContents {
            metadata.downloaded = true
        }
        if isConflict {
            // The same state as after the server rejected the edit, so that it waits for macOS to base it on the server's version.
            metadata.status = Status.uploadError.rawValue
            metadata.session = UploadRecovery.conflict(needsRefresh: true).makeSessionIdentifier()
        }
        try await record(metadata, readStartedAt: readStartedAt, dbManager: dbManager)
        guard let recorded = dbManager.itemMetadata(identifier),
              !recorded.deleted,
              !isConflict || recorded.uploadRecovery?.conflictNeedsRefresh != nil
        else {
            throw ErrorPolicy.error(for: .database)
        }
        try await recordFolder(target.parentItemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log)
        return try await .stored(storedItem())
    }

    ///
    /// Look up an item the database does not know, for example after the database was replaced, and record it. macOS deletes an item reported as missing, so only the server decides that.
    ///
    /// Requests are bounded: the instance ID is read once per account, an identifier which is not the server's causes none, and every other unknown identifier costs one search. At most ``workingSetScanConcurrency`` searches run at a time for an account, and a found item is recorded, so it is not searched again. A caller which needs the item itself also reads its folder while that is not recorded.
    ///
    /// - Parameter includingDeleted: Also ask about an item recorded as deleted.
    /// - Throws: An error macOS retries when it cannot be decided.
    ///
    static func recordIfUnknown(
        _ identifier: NSFileProviderItemIdentifier,
        includingDeleted: Bool = false,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        log: any FileProviderLogging
    ) async throws -> RecordedItem {
        guard try isUnknown(identifier, includingDeleted: includingDeleted, dbManager: dbManager) else { return .recorded }
        let readStartedAt = Date()
        switch try await lookUpOnServer(identifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log) {
            case let .found(metadata):
                try await record(metadata, readStartedAt: readStartedAt, dbManager: dbManager)
                return .recorded
            case .missing:
                return .missing
            case .notFromServer:
                return .notFromServer
        }
    }

    /// Like ``recordIfUnknown(_:includingDeleted:account:remoteInterface:dbManager:progress:log:)``, for callers which need the item.
    ///
    /// - Throws: `noSuchItem` only when the server confirmed that it does not have the item. An identifier which is not the server's can belong to a file only this Mac has, so it is an error macOS retries.
    static func requireRecorded(
        _ identifier: NSFileProviderItemIdentifier,
        includingDeleted: Bool = false,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        log: any FileProviderLogging
    ) async throws {
        switch try await recordIfUnknown(identifier, includingDeleted: includingDeleted, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log) {
            case .recorded:
                return
            case .missing:
                throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
            case .notFromServer:
                throw ErrorPolicy.error(for: .awaitingListing)
        }
    }

    enum RecordedItem {
        case recorded
        /// The server confirmed that it does not have the item.
        case missing
        /// The server never gave out this identifier.
        case notFromServer
    }

    enum ServerLookup {
        case found(SendableItemMetadata)
        case missing
        case notFromServer
    }

    static func isUnknown(_ identifier: NSFileProviderItemIdentifier, includingDeleted: Bool = false, dbManager: FilesDatabaseManager) throws -> Bool {
        guard ![.rootContainer, .trashContainer, .workingSet].contains(identifier) else { return false }
        guard let stored = dbManager.itemMetadatas(ocIds: [identifier.rawValue]) else {
            throw ErrorPolicy.error(for: .database)
        }
        return stored[identifier.rawValue].map { includingDeleted && $0.deleted && !$0.isAtHoldingPath } ?? true
    }

    ///
    /// Find the item macOS wants to delete.
    ///
    /// - Returns: `nil` when the server does not have the item, so there is nothing to delete there.
    ///
    static func resolveItemToDelete(
        _ identifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        log: any FileProviderLogging
    ) async throws -> Item? {
        guard try await recordIfUnknown(identifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log) == .recorded else {
            // The server can restore the item later, and its deletion then has to reach the server.
            guard dbManager.removeExcludedFromSyncMarker(ocId: identifier.rawValue) else { throw ErrorPolicy.error(for: .database) }
            return nil
        }
        return try await resolveStoredItem(identifier: identifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
    }

    /// Record the folder an edit belongs to, so that the edit can be uploaded or moved into it.
    private static func recordFolder(
        _ identifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        log: any FileProviderLogging
    ) async throws {
        guard try await recordIfUnknown(identifier, includingDeleted: true, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log) == .recorded else {
            throw ErrorPolicy.error(for: .awaitingListing)
        }
    }

    static func record(_ metadata: SendableItemMetadata, readStartedAt: Date, dbManager: FilesDatabaseManager) async throws {
        do {
            _ = try await dbManager.itemReadMerge.reconcileItemMetadataFromRemoteRead(metadata, readStartedAt: readStartedAt, isAskedFor: true, isCancelled: { Task.isCancelled })
        } catch {
            throw ErrorPolicy.error(for: .changedMeanwhile)
        }
    }

    /// macOS and local files use identifiers of another form, so the server cannot have them.
    static func hasFormOfServer(_ identifier: NSFileProviderItemIdentifier) -> Bool {
        let paddedFileIdLength = 8
        return identifier.rawValue.prefix(while: \.isNumber).count >= paddedFileIdLength
    }

    static func lookUpOnServer(
        _ identifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        log: any FileProviderLogging
    ) async throws -> ServerLookup {
        guard hasFormOfServer(identifier) else { return .notFromServer }

        let root = Item.rootContainer(account: account, remoteInterface: remoteInterface, dbManager: dbManager, remoteSupportsTrash: false, log: log)
        let result = await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation -> FileIdSearchResult? in
            let instance = await ServerInstanceIds.shared.instanceId(forAccount: account.ncKitAccount) {
                // Not the caller's cancellation, because the request is shared.
                let (folder, _, error) = await root.readSourceFile(at: account.davFilesUrl, cancellation: NetworkOperationCancellation(log: log), taskHandler: { _ in })
                return folder.flatMap(instanceId(ofServerWith:)).map { .success($0) } ?? .failure(error == .success ? .invalidResponseError : error)
            }
            switch instance {
                case let .failure(error):
                    return .undecided(error)
                case let .success(instanceId):
                    guard let fileId = fileId(ofItem: identifier.rawValue, instanceId: instanceId) else { return nil }
                    let limiter = await ServerInstanceIds.shared.searchLimiter(forAccount: account.ncKitAccount)
                    guard await limiter.acquireUnlessCancelled() else { return .undecided(.cancelled) }
                    let result = await root.searchServer(forFileId: fileId, cancellation: cancellation)
                    await limiter.release()
                    return result
            }
        }

        switch result {
            case let .found(file):
                let metadata = file.toItemMetadata()
                guard file.ocId == identifier.rawValue,
                      !file.etag.isEmpty,
                      account.filesRootRelativePath(for: metadata.remotePath(), sourceMetadata: metadata) != nil
                else {
                    throw ErrorPolicy.error(for: .unexpectedReply)
                }
                return .found(metadata)
            case .missing:
                return .missing
            case nil:
                return .notFromServer
            // The request can be cancelled after the server answered it.
            case .undecided where progress.isCancelled:
                throw CocoaError(.userCancelled)
            case let .undecided(error):
                throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }
    }

    public func localUrlForContents(domain: NSFileProviderDomain) async -> URL? {
        guard isDownloaded else {
            logger.error("Unable to get local URL for item contents. Item is not materialised.", [.name: filename])

            return nil
        }

        guard let manager = NSFileProviderManager(for: domain), let fileUrl = try? await manager.getUserVisibleURL(for: itemIdentifier) else {
            logger.error("Unable to get manager or user visible url for item. Cannot provide local URL for contents.", [.name: filename])

            return nil
        }

        let fm = FileManager.default
        let tempLocation = dbManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let coordinator = NSFileCoordinator()
        var readData: Data?

        coordinator.coordinate(readingItemAt: fileUrl, options: [], error: nil) { readURL in
            readData = try? Data(contentsOf: readURL)
        }

        guard let readData else {
            return nil
        }

        do {
            try readData.write(to: tempLocation)
        } catch {
            logger.error("Unable to write file item contents to temporary URL.", [.name: filename, .error: error])
        }

        return tempLocation
    }
}
