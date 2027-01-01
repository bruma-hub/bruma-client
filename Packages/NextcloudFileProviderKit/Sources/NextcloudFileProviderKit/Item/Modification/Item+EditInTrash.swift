//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

extension Item {
    ///
    /// Answer new contents of an item in the Trash, which the server does not take there.
    ///
    /// They are only answered as done when the server's trash has them. Otherwise macOS keeps them, and sends them again when the item is restored.
    ///
    func answerEditInTrash(_ request: ModificationRequest, shownIn places: Set<NSFileProviderItemIdentifier>, in context: ModificationContext) async -> (Item?, Error?) {
        logger.info("Not uploading an edit made in the Trash.", [.item: itemIdentifier, .name: filename])
        // macOS keeps an edit that is refused, so a recorded upload has nothing left to send.
        guard context.dbManager.uploads.settleEarlierUpload(ocId: itemIdentifier.rawValue) else { return (nil, ErrorPolicy.error(for: .database)) }
        guard await areShownInTrash(places, in: context) else { return (nil, ErrorPolicy.error(for: .awaitingListing)) }

        if await serverTrashHasContents(of: request, in: context) {
            logger.info("The edit reached the server before the item went to its trash.", [.item: itemIdentifier, .name: filename])
            return (self, nil)
        }
        // This holds a move into another folder of the Trash back too, so macOS leaves the item there. Restored with that folder, it is asked for again, see ``FileProviderExtension/repeatEditsTakenOutOfTrash()``.
        return (nil, ErrorPolicy.error(for: .inTrash))
    }

    /// Whether an earlier attempt uploaded the edit and trashed the item, but macOS did not get that answer. Only an item this Mac trashed has a checksum there, see ``trash(_:account:dbManager:domain:deletedVersion:progress:log:)``.
    ///
    /// The checksum only says that it is worth asking. Somebody can have restored, changed and deleted the item since, and the trash lists no checksum, so the contents are compared.
    private func serverTrashHasContents(of request: ModificationRequest, in context: ModificationContext) async -> Bool {
        guard parentItemIdentifier == .trashContainer, !metadata.checksums.isEmpty,
              let contents = request.contents,
              let digest = try? Self.uploadDigest(at: contents, isCancelled: { context.isCancelled }).digest,
              metadata.lists(digest: digest),
              // The server's trash can have been emptied since.
              case let .resolved(remotePath) = await resolveTrashbinItemRemotePath(taskHandler: { _ in })
        else { return false }

        let download = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: download) }
        let progress = context.progress
        let error = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            await downloadFileContents(
                remotePath: remotePath, localPath: download.path, itemIdentifier: itemIdentifier, trashedItem: metadata, domain: nil, progress: progress, knownETag: "", cancellation: cancellation
            )
        }
        return error == .success && (try? Self.uploadDigest(at: download, isCancelled: { context.isCancelled }).digest) == digest
    }
}
