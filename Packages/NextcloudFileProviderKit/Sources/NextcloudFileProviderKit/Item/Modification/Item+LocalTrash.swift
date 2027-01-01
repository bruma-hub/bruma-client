//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation

/// A folder the user puts in the Trash after somebody deleted it on the server.
extension Item {
    ///
    /// Record a folder as trashed only on this Mac, if the server has it neither in its files nor by itself in its trash.
    ///
    /// It is as if the server's trash had been emptied: edits in it wait in the Trash, and the folder is created again when it is taken out. Excluded from sync, macOS would first download what is in it, and repeat that without a pause when nobody has the contents.
    ///
    /// - Returns: Nil if the folder goes to the server's trash as usual.
    ///
    func trashedOnThisMac(_ request: ModificationRequest, in context: ModificationContext) async -> Item? {
        let dbManager = context.dbManager
        let place = ModificationRequest.Destination(parent: parentItemIdentifier, folderPath: metadata.serverUrl, name: metadata.fileName)
        let look = ServerLook(account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: context.progress, log: logger.log)
        guard metadata.directory, !metadata.isTrashed,
              case .deleted = await look.find(metadata.ocId, fileId: metadata.fileId, destination: place),
              case let .success(trash) = await listServerTrash(taskHandler: taskRegistration(with: context.domain)),
              !trash.contains(where: { $0.isEntry(of: metadata) })
        else { return nil }

        let originalLocation = account.filesRootRelativePath(for: metadata.remotePath()) ?? ""
        guard let trashed = dbManager.recordTrashedOnThisMac(metadata.ocId, named: request.target.filename, from: originalLocation) else { return nil }
        logger.info("Leaving a folder in the Trash of this Mac, because the server no longer has it.", [.item: itemIdentifier, .name: filename])
        return Item(
            metadata: trashed, parentItemIdentifier: .trashContainer, account: account, remoteInterface: remoteInterface, dbManager: dbManager,
            displayFileActions: displayFileActions, remoteSupportsTrash: remoteSupportsTrash, log: logger.log
        )
    }
}
