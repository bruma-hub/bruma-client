//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

extension Item {
    ///
    /// The item to answer a refused move to the Trash with.
    ///
    /// `modifyItem` has no error for a refused deletion. Returning the server's item where it is, without an error, makes macOS put it back in that version.
    ///
    static func itemGivenBack(by error: (any Error)?) -> Item? {
        guard let error = error as? NSFileProviderError, error.code == .deletionRejected else { return nil }
        return error.userInfo[NSFileProviderErrorItemKey] as? Item
    }

    ///
    /// Give an item the server keeps its earlier name back, because the new one was only meant for the Trash.
    ///
    /// - Returns: The item where the server has it, under the new name when that could not be taken back.
    ///
    func takingBackName(_ earlierName: String, domain: NSFileProviderDomain?, progress: Progress, dbManager: FilesDatabaseManager) async -> Item {
        guard filename != earlierName else { return self }
        let (renamed, error) = await moveWhileModifying(
            newFileName: earlierName,
            newParentItemIdentifier: parentItemIdentifier,
            newParentItemRemotePath: metadata.serverUrl,
            domain: domain,
            progress: progress,
            dbManager: dbManager
        )
        guard let renamed else {
            logger.error("Could not take back the name an item got for the Trash.", [.item: itemIdentifier, .name: filename, .error: error])
            return self
        }
        return renamed
    }
}
