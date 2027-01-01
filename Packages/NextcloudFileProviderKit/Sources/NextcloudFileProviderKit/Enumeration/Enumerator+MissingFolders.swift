//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

/// Items the database has without their folder, which macOS needs to place them.
extension Enumerator {
    ///
    /// Convert the items for macOS, and read each folder the database does not have from the server once.
    ///
    /// What is in a folder that cannot be handed over is set aside, so that it does not stop everything else, see ``FilesDatabaseManager/setAside(_:because:)``.
    ///
    /// - Parameter setsAside: Pass `false` for the listing of one container, where a missing item would count as deleted.
    /// - Returns: The items, with the folders read for them in front, and the identifiers which do not count as reported: these folders, and what was set aside.
    /// - Throws: What macOS is told when a folder could not be read for a reason that can pass.
    ///
    func itemsWithTheirFolders(
        _ metadatas: [SendableItemMetadata],
        setsAside: Bool,
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled }
    ) async throws -> (items: [Item], notReported: Set<String>) {
        var remaining = metadatas
        var notReported = Set<String>()
        var readPaths = Set<String>()
        var readFolders: [SendableItemMetadata] = []
        var topFolderAnswers: Bool?

        // A round reads every folder that is missing now, so the batch is converted once more per level, not per folder.
        while true {
            let converted = try await remaining.convertedToFileProviderItems(account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: logger.log)
            guard !converted.withoutFolder.isEmpty else { return (converted.items, notReported) }

            var folders: [SendableItemMetadata] = []
            var pathsRead = Set<String>()
            var leftOut = Set<String>()
            // The higher ones first: what is set aside with one needs no read for the ones below it.
            for child in converted.withoutFolder.sorted(by: { $0.serverUrl.count < $1.serverUrl.count }) {
                let path = child.serverUrl
                guard !leftOut.contains(child.ocId), !pathsRead.contains(path) else { continue }

                var reason = SyncFailureKind.temporary
                if readPaths.insert(path).inserted {
                    logger.info("Reading the missing folder of an item.", [.item: child.ocId, .url: path])
                    let result = await Self.readServerUrl(
                        path, account: account, sourceMetadata: child, remoteInterface: remoteInterface, dbManager: dbManager, depth: .target, isCancelled: isCancelled, log: logger.log
                    )
                    if let folder = result.metadatas?.first, result.error == nil || result.error == .success {
                        notReported.insert(folder.ocId)
                        folders.append(folder)
                        pathsRead.insert(path)
                        continue
                    }
                    let error = result.error ?? .invalidResponseError
                    guard setsAside, let lasting = await reasonToSetAside(for: error, topFolderAnswers: &topFolderAnswers) else {
                        logger.error("Could not read the missing folder of an item.", [.item: child.ocId, .url: path, .error: error])
                        throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
                    }
                    reason = lasting
                } else if !setsAside {
                    // The server has a folder there, but the database has it elsewhere.
                    throw ErrorPolicy.error(for: .awaitingListing)
                }

                let withoutFolder = (remaining + folders).filter { !leftOut.contains($0.ocId) && ($0.ocId == child.ocId || $0.isDescendant(of: path)) }.map(\.ocId)
                logger.error("Leaving out \(withoutFolder.count) item(s) whose folder cannot be handed over.", [.item: child.ocId, .url: path])
                guard dbManager.setAside(withoutFolder, because: reason) else { throw ErrorPolicy.error(for: .database) }
                notReported.formUnion(withoutFolder)
                leftOut.formUnion(withoutFolder)
            }

            let read = Set(folders.map(\.ocId))
            readFolders = (readFolders.filter { !read.contains($0.ocId) } + folders).filter { !leftOut.contains($0.ocId) }
            remaining = Self.parentsFirst(readFolders, then: remaining.filter { !leftOut.contains($0.ocId) })
        }
    }

    /// The folders read and then the rest, each folder before what is in it, whichever of the two it belongs to and whenever it was read.
    private static func parentsFirst(_ folders: [SendableItemMetadata], then others: [SendableItemMetadata]) -> [SendableItemMetadata] {
        let all = folders.sorted { $0.remotePath().count < $1.remotePath().count } + others
        let byPath = Dictionary(all.map { ($0.remotePath(), $0) }) { first, _ in first }
        var placed = Set<String>()
        var ordered: [SendableItemMetadata] = []

        func place(_ item: SendableItemMetadata) {
            guard placed.insert(item.ocId).inserted else { return }
            if let parent = byPath[item.serverUrl] {
                place(parent)
            }
            ordered.append(item)
        }

        all.forEach(place)
        return ordered
    }

    /// A failure of the server is one of this folder, such as a broken external storage, only if the server answers for the top-level folder.
    ///
    /// - Parameter topFolderAnswers: Whether it does, kept for the whole batch. Nil until it was asked.
    private func reasonToSetAside(for error: NKError, topFolderAnswers: inout Bool?) async -> SyncFailureKind? {
        if let reason = ErrorPolicy.reasonToSetAside(for: error) {
            return reason
        }
        guard error.isServerFailure else { return nil }
        if topFolderAnswers == nil {
            topFolderAnswers = await Self.listedIdentifiers(at: account.davFilesUrl, depth: .target, account: account, remoteInterface: remoteInterface).error == .success
        }
        return topFolderAnswers == true ? .temporary : nil
    }

    static func isMissingFolder(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == FilesDatabaseManager.errorDomain && error.code == FilesDatabaseManager.ErrorCode.parentMetadataNotFound.rawValue
    }
}
