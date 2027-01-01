//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

/// An edit the user puts in the Trash after the server lost its file.
extension Item {
    ///
    /// The answer to an edit in the Trash whose file somebody deleted on the server. Nil for anything else, also when that is not certain.
    ///
    /// macOS keeps the file with the edit in the Trash of this Mac and offers it as a new one when it is taken out. It must have sent the contents: it downloads what it excludes, and repeats that without a pause when nobody has them.
    ///
    /// - Parameter contents: The edit. Nil when macOS did not send one.
    ///
    func answerDiscardedEdit(of target: NSFileProviderItem, contents: URL?, in context: ModificationContext) async -> (Item?, Error?)? {
        guard contents != nil, target.parentItemIdentifier == .trashContainer, target.itemIdentifier == itemIdentifier,
              !Self.contentType(for: metadata).conforms(to: .directory), !metadata.isLockFile,
              await context.isShownInTrash(itemIdentifier),
              // An earlier attempt can have recorded something since this item was looked up.
              let row = context.dbManager.itemMetadata(ocId: metadata.ocId),
              !row.mayHaveCreatedConflictCopy,
              await copy(with: row).isGoneFromServer(in: context)
        else { return nil }

        // Without the record, the deletion macOS asks for next is not known to be local.
        guard context.exclusionMarkerWriter?(metadata.ocId) ?? context.dbManager.markItemAsExcludedFromSync(ocId: metadata.ocId) else {
            return (nil, ErrorPolicy.error(for: .database))
        }
        logger.info("Leaving a discarded edit in the Trash of this Mac, because the server no longer has its file.", [.item: itemIdentifier, .name: filename])
        return (nil, NSFileProviderError(.excludedFromSync))
    }

    /// Whether the server confirmed that the item is not in the account's files. If macOS trashed it together with the server, it must not be by itself in the server's trash either: an edit made since then waits for the restore.
    private func isGoneFromServer(in context: ModificationContext) async -> Bool {
        let lookup = try? await Self.lookUpOnServer(
            itemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: context.dbManager, progress: context.progress, log: logger.log
        )
        let isMissing = switch lookup {
            case .missing: true
            case .notFromServer: metadata.isNeverUploaded
            case .found, nil: false
        }
        guard isMissing,
              let folders = foldersAbove(in: context.dbManager),
              await isMissingAtItsPath(in: context)
        else { return false }
        guard metadata.isTrashed else { return true }
        guard case let .success(trash) = await listServerTrash(taskHandler: taskRegistration(with: context.domain)) else { return false }

        // An item in a trashed folder was put there with it.
        let places = [metadata] + folders
        return !trash.contains { entry in
            places.contains { place in
                [entry.ocId, entry.fileId].contains { $0 == place.ocId || place.isNamed(byFileId: $0) }
            }
        }
    }

    /// The search can leave out an external storage that is not available. Another item can have the path meanwhile.
    private func isMissingAtItsPath(in context: ModificationContext) async -> Bool {
        let registerTask = taskRegistration(with: context.domain)
        let source = await NetworkOperationCancellation(log: logger.log).run(progress: context.progress) { [self] cancellation in
            await readSourceFile(at: metadata.remotePath(), cancellation: cancellation, taskHandler: registerTask)
        }
        return source.error.isNotFoundError || source.file.map { $0.ocId != metadata.ocId && !metadata.isNamed(byFileId: $0.fileId) } == true
    }

    /// Nil if one of them is not known.
    private func foldersAbove(in dbManager: FilesDatabaseManager) -> [SendableItemMetadata]? {
        var folders: [SendableItemMetadata] = []
        var folderPath = metadata.serverUrl
        while folderPath != account.davFilesUrl, folderPath != account.trashUrl {
            guard let folder = dbManager.itemMetadata(account: metadata.account, locatedAtRemoteUrl: folderPath) else { return nil }
            folders.append(folder)
            folderPath = folder.serverUrl
        }
        return folders
    }
}
