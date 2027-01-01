//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import os
import UniformTypeIdentifiers

extension SendableItemMetadata {
    func isInsidePackage(of account: Account) -> Bool {
        guard let folder = isTrashed ? pathInTrash(of: account) : account.filesRootRelativePath(for: serverUrl, sourceMetadata: self) else { return false }
        // Not every bundle is a package: macOS lists what is in a framework.
        return folder.split(separator: "/").contains { Self.isPackageName(String($0)) }
    }

    static func isPackageName(_ name: String) -> Bool {
        let fileExtension = name.fileExtension
        return !fileExtension.isEmpty && UTType(filenameExtension: fileExtension, conformingTo: .directory)?.conforms(to: .package) == true
    }

    /// The server's trash adds the time of the deletion to the name of what was deleted.
    private func pathInTrash(of account: Account) -> String? {
        guard serverUrl.hasPrefix(account.trashUrl + "/") else { return nil }
        return String(serverUrl.dropFirst(account.trashUrl.count + 1)).replacing(/^([^\/]*)\.d\d+(?=\/|$)/) { $0.1 }
    }
}

extension [SendableItemMetadata] {
    ///
    /// Concurrently compact chunks of an array of ``SendableItemMetadata`` to an array of ``Item``.
    ///
    func toFileProviderItems(account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager, log: any FileProviderLogging) async throws -> [Item] {
        let converted = try await convertedToFileProviderItems(account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
        if let first = converted.withoutFolder.first {
            throw FilesDatabaseManager.parentMetadataNotFoundError(for: first)
        }
        return converted.items
    }

    /// Like ``toFileProviderItems(account:remoteInterface:dbManager:log:)``, with every item whose folder the database does not have, so that they can be read together.
    func convertedToFileProviderItems(account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager, log: any FileProviderLogging) async throws -> (items: [Item], withoutFolder: [SendableItemMetadata]) {
        let logger = FileProviderLogger(category: "toFileProviderItems", log: log)
        let remoteSupportsTrash = await dbManager.offersTrash(on: remoteInterface)
        let allFilters = await Item.getContextMenuItemTypeFilters(account: account, remoteInterface: remoteInterface)

        let withoutFolder = OSAllocatedUnfairLock(initialState: Set<String>())
        let items = try await concurrentChunkedCompactMap { (itemMetadata: SendableItemMetadata) -> Item? in
            guard !itemMetadata.ocId.isEmpty else {
                logger.error("Skipping metadata with empty ocId in enumeration.", [.name: itemMetadata.fileName, .url: itemMetadata.serverUrl])
                return nil
            }

            // Reporting the server's file ID would create a second item for the root macOS tracks as .rootContainer.
            if itemMetadata.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue,
               account.matchesDAVResponsePath(itemMetadata.remotePath(), to: account.davFilesUrl, sourceMetadata: itemMetadata)
            {
                logger.debug("Skipping the files root stored under the server's file ID in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            guard !itemMetadata.e2eEncrypted else {
                logger.info("Skipping encrypted metadata in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            // macOS has a package as one item. It tries without end to place an item reported inside.
            guard !itemMetadata.isInsidePackage(of: account) else {
                logger.debug("Skipping metadata inside a package in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            guard !isLockFileName(itemMetadata.fileName) else {
                logger.info("Skipping remote lock file item metadata in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            // The parked folder above the row is or will be reported deleted, and the row is enumerated again once a listing has placed it.
            guard !itemMetadata.isAtHoldingPath else {
                logger.debug("Skipping metadata below a parked folder in enumeration.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                return nil
            }

            guard let parentItemIdentifier = dbManager.parentItemIdentifierFromMetadata(itemMetadata) else {
                logger.error("Could not get valid parentItemIdentifier for item by ocId.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])
                _ = withoutFolder.withLock { $0.insert(itemMetadata.ocId) }
                return nil
            }

            let displayFileActions = Item.typeHasApplicableContextMenuItems(filters: allFilters, candidate: itemMetadata.contentType)

            let item = Item(
                metadata: itemMetadata,
                parentItemIdentifier: parentItemIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                displayFileActions: displayFileActions,
                remoteSupportsTrash: remoteSupportsTrash,
                log: log
            )

            logger.debug("Will enumerate item.", [.item: itemMetadata.ocId, .name: itemMetadata.fileName])

            return item
        }
        let missing = withoutFolder.withLock { $0 }
        return (items, filter { missing.contains($0.ocId) })
    }
}
