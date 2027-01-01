//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import UniformTypeIdentifiers

///
/// What macOS asks to change about an item, and what that means for the stored one.
///
/// Nothing here reads the database or asks the server. The article <doc:ModifyingAnItem> lists what macOS is answered.
///
struct ModificationRequest {
    enum Kind: Equatable {
        /// The server has another version than the one the edit is based on.
        case editOfOutdatedVersion
        /// Changes of a package are not uploaded.
        case packageChange
        case lockFileChange
        /// The server takes no edits in its trash. That is the reason macOS gets only while it shows `places` in the Trash too.
        case editInTrash(places: Set<NSFileProviderItemIdentifier>)
        case conflictCopyUpload
        case conflictCopyUse
        case unsupportedConflictCopyChange
        case ignoredItemChange
        /// A listing must place the folder of the item again.
        case changeBelowParkedFolder
        case requestForAnotherItem
        case serverItemChange
    }

    /// Where the item is to be on the server.
    struct Destination: Equatable {
        let parent: NSFileProviderItemIdentifier
        let folderPath: String
        let name: String

        var remotePath: String { folderPath + "/" + name }
    }

    /// What ``Kind/serverItemChange`` means at its destination.
    enum ServerChange: Equatable {
        /// The item is not on the server and gets an ignored name or folder.
        case moveToIgnoredPlace
        /// The item is not on the server yet, for example because it was ignored.
        case creation
        case conflictBeforeFirstSync
        /// The server changes nothing in its trash, so the item keeps its place, but only while macOS shows `places` in the Trash too.
        case changeInTrash(places: Set<NSFileProviderItemIdentifier>)
        /// The folder of the edit went to the Trash after ``Kind`` was decided. The next attempt is an ``Kind/editInTrash(places:)``.
        case editOvertakenByTrash
        /// The server takes nothing into a folder of its trash, so an item macOS moves into `folder` there goes to the trash itself, but only while macOS shows the folder in the Trash too.
        case trashing(folder: NSFileProviderItemIdentifier?)
        /// Another name or folder, also out of the Trash, and new contents afterwards if there are any.
        case relocation
        case edit
        /// The server gets none of the changed fields.
        case nothing
    }

    /// The item as the database had it when macOS asked.
    let stored: SendableItemMetadata
    let storedParent: NSFileProviderItemIdentifier
    let target: NSFileProviderItem
    /// Whether the database has the folder macOS wants the item in as the Trash or in it.
    let targetIsInTrash: Bool
    let fields: NSFileProviderItemFields
    let contents: URL?
    let baseVersion: NSFileProviderItemVersion
    let options: NSFileProviderModifyItemOptions

    init(
        stored: SendableItemMetadata,
        storedParent: NSFileProviderItemIdentifier,
        storedMetadataVersion: @autoclosure () -> Data,
        target: NSFileProviderItem,
        targetFolder: SendableItemMetadata?,
        changedFields: NSFileProviderItemFields,
        contents: URL?,
        baseVersion: NSFileProviderItemVersion,
        options: NSFileProviderModifyItemOptions
    ) {
        self.stored = stored
        self.storedParent = storedParent
        self.target = target
        targetIsInTrash = target.parentItemIdentifier == .trashContainer || targetFolder?.isTrashed == true
        self.contents = contents
        self.baseVersion = baseVersion
        self.options = options
        // A retry can still request the original destination after another client has moved the file.
        let repeatsUnconfirmedUpload = changedFields.contains(.contents)
            && stored.uploadRecovery?.editReceipt?.destination == Item.uploadDestination(target)
            && baseVersion.metadataVersion != storedMetadataVersion()
        fields = repeatsUnconfirmedUpload ? changedFields.subtracting(Self.place) : changedFields
    }

    private static let place: NSFileProviderItemFields = [.filename, .parentItemIdentifier]

    var changesContents: Bool { fields.contains(.contents) }
    var changesName: Bool { fields.contains(.filename) }
    var changesFolder: Bool { fields.contains(.parentItemIdentifier) }
    var changesPlace: Bool { !fields.isDisjoint(with: Self.place) }

    /// Whether macOS wants an edit which meets another version on the server back as a conflict.
    var failsOnConflict: Bool { Item.usesNativeConflictHandling(options) }

    // MARK: - What the request is

    ///
    /// - Parameters:
    ///   - isIgnored: Whether the ignore list has the stored path.
    ///   - isExcludedFromSync: Whether the item was excluded from sync before. Only asked for a package.
    ///
    func kind(isIgnored: Bool, isExcludedFromSync: @autoclosure () -> Bool) -> Kind {
        if changesContents, !hasRefreshedBase {
            return .editOfOutdatedVersion
        }
        if changesPackage, !movesUnchangedPackage || isExcludedFromSync() {
            return .packageChange
        }
        if stored.isLockFile {
            return .lockFileChange
        }
        if changesContents, stored.isTrashed, !changesFolder || targetIsInTrash {
            return editInTrash
        }
        if stored.isPendingConflictCopy {
            return conflictCopyKind
        }
        // The ignore list only keeps new items from being uploaded, so one the server has stays synchronized whatever its name.
        if isIgnored, !stored.isOnServer {
            return .ignoredItemChange
        }
        if stored.isAtHoldingPath, changesContents || changesPlace {
            return .changeBelowParkedFolder
        }
        return namesStoredItem ? .serverItemChange : .requestForAnotherItem
    }

    private var changesPackage: Bool {
        // Excluded for less, for example the date of last use which `requestModification` sends after each download, a package would no longer belong to the server's.
        let changesMoreThanItsUse = changesContents || changesPlace || fields.contains(.contentModificationDate)
        return changesMoreThanItsUse && Item.isBundleOrPackage(contentType: Item.contentType(for: stored), filename: Item.filename(for: stored))
    }

    /// Whether macOS moves a package of the server into or out of the Trash, or renames it there, without a change of its contents, which works as for any folder. One that was excluded has changes the server never gets, and stays on this Mac.
    private var movesUnchangedPackage: Bool {
        fields.isDisjoint(with: [.contents, .contentModificationDate])
            && stored.directory && stored.isOnServer
            && (storedParent == .trashContainer || changesFolder && targetIsInTrash)
    }

    private var namesStoredItem: Bool { target.itemIdentifier.rawValue == stored.ocId }

    /// After a version conflict, require File Provider to supply the content version from refreshed metadata.
    private var hasRefreshedBase: Bool {
        guard let needsRefresh = stored.uploadRecovery?.conflictNeedsRefresh else { return true }
        guard !needsRefresh,
              baseVersion.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
              etagForConditionalWrite(stored.etag) != nil
        else { return false }
        return stored.isServerVersion(baseVersion.contentVersion)
    }

    private var editInTrash: Kind {
        let isMoved = changesFolder && ![.trashContainer, storedParent].contains(target.parentItemIdentifier)
        return .editInTrash(places: isMoved ? [storedPlaceInTrash, target.parentItemIdentifier] : [storedPlaceInTrash])
    }

    /// The error for the Trash waits until this is restored: the item, or the folder the database has it in.
    private var storedPlaceInTrash: NSFileProviderItemIdentifier {
        storedParent == .trashContainer ? NSFileProviderItemIdentifier(stored.ocId) : storedParent
    }

    private var conflictCopyKind: Kind {
        guard namesStoredItem, !stored.isAtHoldingPath else { return .unsupportedConflictCopyChange }
        if fields == .lastUsedDate {
            return .conflictCopyUse
        }
        return changesContents && contents != nil ? .conflictCopyUpload : .unsupportedConflictCopyChange
    }

    // MARK: - What changes on the server

    /// What must be in the Trash here for a change to stay inside the Trash.
    private func placesInTrash(with destination: Destination) -> Set<NSFileProviderItemIdentifier> {
        guard storedParent == .trashContainer else {
            return Set([storedParent, destination.parent]).subtracting([.trashContainer])
        }
        // macOS repeats the move of an item to the Trash which the server already did.
        let isMovedToTrash = changesFolder && destination.parent == .trashContainer
        return isMovedToTrash ? [] : Set([NSFileProviderItemIdentifier(stored.ocId), destination.parent]).subtracting([.trashContainer])
    }

    /// A name or folder macOS did not change can be from before a change on the server.
    private var keepsStoredPlace: Bool {
        // A retry may still carry the item snapshot from before a server-side rename.
        let retriesFailedUpload = stored.uploadRecovery != nil || stored.status == Status.uploadError.rawValue
        // macOS leaves a changed item in the Trash until the change is settled, also when the server has the item in a folder again.
        let isRestoredElsewhere = targetIsInTrash && !stored.isTrashed
        return retriesFailedUpload || isRestoredElsewhere
    }

    var destinationParent: NSFileProviderItemIdentifier {
        keepsStoredPlace && !changesFolder ? storedParent : target.parentItemIdentifier
    }

    var destinationName: String {
        keepsStoredPlace && !changesName ? Item.filename(for: stored) : target.filename
    }

    var isEditBeforeFirstSync: Bool {
        changesContents
            && baseVersion.contentVersion == NSFileProviderItemVersion.beforeFirstSyncComponent
            && stored.uploadRecovery == nil
    }

    var concernsFolder: Bool { Item.contentType(for: stored).conforms(to: .directory) }

    /// The server takes contents of files only, and none in its trash.
    func uploadsContents(to destination: Destination) -> Bool {
        changesContents && !concernsFolder && destination.parent != .trashContainer
    }

    ///
    /// - Parameters:
    ///   - trashPath: Where the server has its trash.
    ///   - isIgnored: Whether the ignore list has the destination.
    ///
    func serverChange(to destination: Destination, trashPath: String, isIgnored: Bool) -> ServerChange {
        if isIgnored, !stored.isOnServer {
            return .moveToIgnoredPlace
        }
        if !stored.uploaded, stored.directory || stored.downloaded, stored.etag.isEmpty {
            return .creation
        }
        if isEditBeforeFirstSync, failsOnConflict, !concernsFolder {
            return .conflictBeforeFirstSync
        }
        if changesPlace, stored.isTrashed, destination.folderPath.hasPrefix(trashPath) {
            return changesContents ? .editOvertakenByTrash : .changeInTrash(places: placesInTrash(with: destination))
        }
        if changesFolder, destination.folderPath.hasPrefix(trashPath) {
            return .trashing(folder: destination.parent == .trashContainer ? nil : destination.parent)
        }
        if changesPlace {
            return .relocation
        }
        return uploadsContents(to: destination) ? .edit : .nothing
    }
}
