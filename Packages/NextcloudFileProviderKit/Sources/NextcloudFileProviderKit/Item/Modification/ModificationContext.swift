//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC

/// What carrying out a ``ModificationRequest`` needs. The parameters of ``Item/modify(itemTarget:baseVersion:changedFields:contents:options:request:ignoredFiles:domain:forcedChunkSize:progress:dbManager:appProxy:locateItem:requestContents:requestItem:exclusionMarkerWriter:)`` with the same names describe the properties.
struct ModificationContext {
    let ignoredFiles: IgnoredFilesMatcher?
    let domain: NSFileProviderDomain?
    let forcedChunkSize: Int?
    let progress: Progress
    let dbManager: FilesDatabaseManager
    let appProxy: (any AppProtocol)?
    let locateItem: (@Sendable (NSFileProviderItemIdentifier) async throws -> URL)?
    let requestContents: (@Sendable (NSFileProviderItemIdentifier) async throws -> Void)?
    let requestItem: (@Sendable (NSFileProviderItemIdentifier, _ isFolder: Bool) async throws -> Void)?
    let exclusionMarkerWriter: (@Sendable (String) -> Bool)?

    var isCancelled: Bool { progress.isCancelled || Task.isCancelled }

    /// Whether macOS shows the item in the Trash. The database has it there until its restore succeeded.
    func isShownInTrash(_ identifier: NSFileProviderItemIdentifier) async -> Bool {
        (try? await locateItem?(identifier))?.isInTrash == true
    }
}

extension URL {
    /// Whether macOS shows this file in the Trash of its File Provider folder.
    var isInTrash: Bool { pathComponents.contains(".Trash") }
}
