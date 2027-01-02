//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

extension Enumerator {
    ///
    /// Read the folders again that could not be listed for macOS, and forget the failures of those which can be read now.
    ///
    /// macOS asks for a folder only while somebody looks at it, so its failure would stay after the server recovered.
    ///
    func readFailedFoldersAgain(until deadline: ContinuousClock.Instant) async {
        for failure in dbManager.openFailures(of: .enumerate) where failure.itemIdentifier != NSFileProviderItemIdentifier.workingSet.rawValue {
            // Reading it again cannot bring back a folder the server's trash no longer has.
            if failure.kind == SyncFailureKind.neverDownloaded.rawValue, dbManager.itemMetadata(ocId: failure.itemIdentifier)?.isTrashed == true {
                continue
            }
            guard scanLimits.now() < deadline, !isPaused(), !Task.isCancelled else { return }
            let operation = SyncOperation(kind: .enumerate, item: .init(failure.itemIdentifier))
            var readError: (any Error)?
            do {
                try await readAgain(operation.item)
            } catch {
                readError = error
            }
            do {
                try dbManager.record(ErrorPolicy.answer(with: readError, to: operation), to: operation, at: Date())
            } catch {
                logger.error("Could not record whether a folder can be read again.", [.item: operation.item, .error: error])
            }
        }
    }

    private func readAgain(_ container: NSFileProviderItemIdentifier) async throws {
        let error: NKError
        if container == .trashContainer {
            (_, _, _, error) = await remoteInterface.listingTrashAsync(
                filename: nil, showHiddenFiles: true, account: account.ncKitAccount, options: .init(), taskHandler: { _ in }
            )
        } else {
            try await Item.requireRecorded(container, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: Progress(), log: logger.log)
            let path = container == .rootContainer ? account.davFilesUrl : dbManager.itemMetadata(container)?.remotePath()
            guard let path else { throw ErrorPolicy.error(for: .database) }
            (_, error) = await Self.listedIdentifiers(at: path, depth: .targetAndDirectChildren, account: account, remoteInterface: remoteInterface)
        }
        // A 404 can also mean that the folder moved, so the next search for changes decides.
        if error != .success {
            throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }
    }
}
