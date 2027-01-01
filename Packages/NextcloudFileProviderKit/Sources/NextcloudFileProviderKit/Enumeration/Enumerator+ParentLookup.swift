//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

extension Enumerator {
    /// The parent of an item, asked from the server when the database does not have its folder.
    static func parentItemIdentifierWithRemoteFallback(
        fromMetadata metadata: SendableItemMetadata,
        remoteInterface: RemoteInterface,
        account: Account,
        dbManager: FilesDatabaseManager,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled }
    ) async -> NSFileProviderItemIdentifier? {
        guard !isCancelled() else { return nil }
        if let parentItemIdentifier = dbManager.parentItemIdentifierFromMetadata(metadata) {
            return parentItemIdentifier
        }

        let readResult = await readServerUrl(
            metadata.serverUrl,
            account: account,
            sourceMetadata: metadata,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            depth: .target,
            taskHandler: taskHandler,
            isCancelled: isCancelled,
            log: dbManager.logger.log
        )

        guard !isCancelled() else { return nil }

        guard readResult.error == nil, let parentMetadata = readResult.metadatas?.first else {
            // Another request can have recorded the folder meanwhile, which makes this read stale.
            if let parentItemIdentifier = dbManager.parentItemIdentifierFromMetadata(metadata) {
                return parentItemIdentifier
            }

            dbManager.logger.error("Could not retrieve parent item identifier remotely.", [
                .error: readResult.error,
                .item: metadata.ocId,
                .name: metadata.fileName
            ])

            return nil
        }
        return NSFileProviderItemIdentifier(parentMetadata.ocId)
    }
}
