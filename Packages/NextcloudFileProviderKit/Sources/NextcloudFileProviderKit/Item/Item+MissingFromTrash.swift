//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

/// Taking an item out of the Trash that the server's trash no longer has. This Mac can hold the only copy.
extension Item {
    private enum TrashLookup {
        /// The server still lists the item where the database has it.
        case present
        case elsewhere(SendableItemMetadata)
        /// The server confirmed that it has the item neither in its trash nor in its files.
        case gone
        case undecided(any Error)
    }

    ///
    /// Find out why the item could not be taken out of the server's trash, and create it again when the server has it nowhere.
    ///
    /// - Parameters:
    ///   - failure: The error to answer with when the item is still in the trash.
    ///   - requestContents: Has macOS send the contents of a file. Throws `ubiquitousFileUnavailable` when this Mac does not have them.
    ///   - requestItem: Has macOS send an item of a folder that was created again.
    /// - Returns: The new item, which has another identifier, or an error. The item is never reported as missing, because macOS would delete it here.
    ///
    func createAgainIfMissing(
        after failure: any Error,
        itemTarget: NSFileProviderItem,
        contents: URL?,
        ignoredFiles: IgnoredFilesMatcher?,
        domain: NSFileProviderDomain?,
        forcedChunkSize: Int?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?,
        requestContents: (@Sendable (NSFileProviderItemIdentifier) async throws -> Void)?,
        requestItem: (@Sendable (NSFileProviderItemIdentifier, _ isFolder: Bool) async throws -> Void)?
    ) async -> (Item?, Error?) {
        switch await lookUpAfterFailedRestore(progress: progress, dbManager: dbManager) {
            case .present:
                return (nil, failure)
            case let .undecided(error):
                logger.error("Could not find out whether the server still has an item taken out of the Trash.", [.item: itemIdentifier, .name: filename, .error: error])
                return (nil, error)
            case let .elsewhere(found):
                logger.info("The server has an item taken out of the Trash in a folder again.", [.item: itemIdentifier, .name: filename, .url: found.remotePath()])
                recordRestored(found, dbManager: dbManager)
                // macOS repeats the request, which then starts from there.
                return (nil, ErrorPolicy.error(for: .awaitingListing))
            case .gone:
                break
        }

        let isFolder = metadata.directory
        guard let children = isFolder ? dbManager.immediateChildItems(directoryMetadata: metadata)?.filter({ !$0.deleted }) : [] else {
            return (nil, ErrorPolicy.error(for: .database))
        }
        guard !isFolder || metadata.visitedDirectory || !children.isEmpty || metadata.size == 0 else {
            logger.error("The server no longer has a folder whose contents are not on this Mac.", [.item: itemIdentifier, .name: filename])
            return (nil, ErrorPolicy.error(for: .neverDownloaded))
        }
        if !isFolder, contents == nil {
            do {
                try await requestContents?(itemIdentifier)
                return (nil, ErrorPolicy.error(for: .awaitingListing))
            } catch CocoaError.ubiquitousFileUnavailable {
                logger.error("The server no longer has a file whose contents are not on this Mac.", [.item: itemIdentifier, .name: filename])
                return (nil, ErrorPolicy.error(for: .neverDownloaded))
            } catch {
                logger.error("macOS does not offer the contents of a file the server no longer has.", [.item: itemIdentifier, .name: filename, .error: error])
                return (nil, ErrorPolicy.error(for: .awaitingListing))
            }
        }

        logger.info("Creating an item again that the server no longer has.", [.item: itemIdentifier, .name: itemTarget.filename])
        let (created, error) = await Self.create(
            basedOn: template(for: itemTarget, contents: contents),
            contents: contents,
            domain: domain,
            account: account,
            remoteInterface: remoteInterface,
            ignoredFiles: ignoredFiles,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy,
            log: logger.log
        )
        guard let created, error == nil else { return (created, ErrorPolicy.errorForExistingItem(error)) }

        // macOS repeats the request for the folder until each item in it was asked for, and does not send them by itself.
        for child in children {
            let identifier = NSFileProviderItemIdentifier(child.ocId)
            do {
                try await requestItem?(identifier, child.directory)
            } catch NSFileProviderError.noSuchItem {
                logger.error("macOS does not know an item of a folder that was created again.", [.item: identifier, .name: child.fileName])
            } catch {
                logger.error("macOS does not send an item of a folder that was created again.", [.item: identifier, .name: child.fileName, .error: error])
                return (nil, ErrorPolicy.error(for: .awaitingListing))
            }
        }

        guard (try? dbManager.carryKeepChoice(from: metadata.ocId, to: created.metadata.ocId)) != nil else { return (nil, ErrorPolicy.error(for: .database)) }
        guard metadata.keepDownloaded, !created.metadata.keepDownloaded else { return (created, nil) }
        guard let kept = try? dbManager.set(keepDownloaded: true, for: created.metadata) else { return (nil, ErrorPolicy.error(for: .database)) }
        return (created.copy(with: kept), nil)
    }

    /// The trash lists when the item was deleted, and macOS names only the dates that changed. The contents it sends have the dates of the file.
    private func template(for itemTarget: NSFileProviderItem, contents: URL?) -> Item {
        let file = try? contents?.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        var template = metadata
        template.apply(fileName: itemTarget.filename)
        template.trashbinFileName = ""
        template.date = (itemTarget.contentModificationDate as? Date) ?? file?.contentModificationDate ?? metadata.date
        template.creationDate = (itemTarget.creationDate as? Date) ?? file?.creationDate ?? metadata.creationDate
        return Item(
            metadata: template,
            parentItemIdentifier: itemTarget.parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteSupportsTrash,
            log: logger.log
        )
    }

    private func lookUpAfterFailedRestore(progress: Progress, dbManager: FilesDatabaseManager) async -> TrashLookup {
        let source = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            await readSourceFile(at: metadata.remotePath(), cancellation: cancellation, taskHandler: { _ in })
        }
        guard source.error.isNotFoundError else { return .present }

        // Nothing is found either when the server has no trash, or has the item there under another name.
        if let trashed = itemInTrash(dbManager: dbManager) {
            switch await trashed.resolveTrashbinItemRemotePath(taskHandler: { _ in }) {
                case let .resolved(path) where path == trashed.metadata.remotePath() && trashed.metadata.ocId != metadata.ocId:
                    // The folder is where it was, so only the item in it is gone.
                    break
                case let .resolved(path):
                    let name = (path as NSString).lastPathComponent
                    if trashed.metadata.directory {
                        _ = dbManager.renameDirectoryAndPropagateToChildren(ocId: trashed.metadata.ocId, newServerUrl: account.trashUrl, newFileName: name)
                    } else {
                        dbManager.renameItemMetadata(ocId: trashed.metadata.ocId, newServerUrl: account.trashUrl, newFileName: name)
                    }
                    return .undecided(ErrorPolicy.error(for: .awaitingListing))
                case let .unresolved(error):
                    return .undecided(error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply))
                case .alreadyGone:
                    break
            }
        }

        do {
            switch try await Self.lookUpOnServer(itemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: logger.log) {
                case let .found(found): return .elsewhere(found)
                case .missing: return .gone
                case .notFromServer: return .undecided(ErrorPolicy.error(for: .awaitingListing))
            }
        } catch {
            return .undecided(error)
        }
    }

    /// What the server's trash lists for this item: itself, or the folder it was trashed with. Nil when that folder was already found to be gone.
    private func itemInTrash(dbManager: FilesDatabaseManager) -> Item? {
        var trashed = metadata
        while trashed.serverUrl != account.trashUrl {
            guard let folder = dbManager.parentDirectoryMetadataForItem(trashed), !folder.deleted else { return nil }
            trashed = folder
        }
        return copy(with: trashed)
    }

    private func recordRestored(_ found: SendableItemMetadata, dbManager: FilesDatabaseManager) {
        var restored = found
        restored.visitedDirectory = metadata.visitedDirectory
        restored.keepDownloaded = metadata.keepDownloaded
        restored.downloaded = metadata.downloaded
        if restored.directory {
            _ = dbManager.renameDirectoryAndPropagateToChildren(ocId: restored.ocId, newServerUrl: restored.serverUrl, newFileName: restored.fileName)
        }
        dbManager.addItemMetadata(restored)
    }
}
