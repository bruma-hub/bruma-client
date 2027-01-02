// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
@preconcurrency import FileProvider

/// An account's folder in Finder. Its identifier is the account's.
struct AccountFolder: Sendable {
    let domain: NSFileProviderDomain
    let isEnabled: Bool
}

protocol FolderService: Sendable {
    func folders() async throws -> [UUID: AccountFolder]
    func addFolder(id: UUID, displayName: String) async throws
    /// Keeps the files that were not uploaded yet. Throws without removing the folder if it cannot be read.
    func removeFolder(id: UUID, asking: @escaping MacOSRequest) async throws -> RemovedFolder
    /// As `removeFolder`, for a folder that is added again: it also copies first what exists only on this Mac, and
    /// refuses a folder that is turned off.
    func removeFolderToRebuild(id: UUID, asking: @escaping MacOSRequest) async throws -> RemovedFolder
    /// Removes the folder with everything in it, also what was not uploaded. Only for a wipe the server ordered.
    func eraseFolder(id: UUID) async throws
    /// Deletes what the app holds of earlier removals of the folder, also while macOS does not answer.
    func forgetRemovals(ofFolder id: UUID) throws
    func traces(ofFolder id: UUID) -> FolderTraces
    func forgetTraces(ofFolder id: UUID) throws
    /// Where the engine keeps its database of the folder.
    func supportFilesPath(id: UUID) -> String
    func erase(_ path: String) throws
    /// False only if it is seen that nothing is there.
    func isOnDisk(_ path: String) -> Bool
    /// The results of removals that an earlier run of the app did not finish or could not record.
    func finishRemovals(existing: Set<UUID>) async -> [RemovedFolder]
    /// To be called when the user can know the result; until then every launch returns it.
    func forgetRemoval(_ id: UUID) throws
    /// Deletes what the engine kept about a folder that was removed.
    func deleteSupportFiles(id: UUID) throws
    /// Deletes the log files of folders which are not in `ids`.
    func deleteLogs(keeping ids: Set<UUID>) throws
    /// The URL is security-scoped.
    func location(of folder: AccountFolder) async throws -> URL
    func changes() -> AsyncStream<Void>

    // What macOS knows about the items of a folder.
    func pendingItems(of folder: AccountFolder) async throws -> PendingItems
    /// Changes in any folder.
    func pendingItemChanges() -> AsyncStream<Void>
    /// Without the items whose state cannot be read.
    func states(ofItemsAt paths: [String], in folder: AccountFolder) async throws -> [String: ReportedItemState]
    func transfers(of folder: AccountFolder) -> AsyncStream<TransferProgress?>
    /// Has macOS try the items again that wait because of one of these errors. Returns whether macOS accepted all.
    func retryItems(of folder: AccountFolder, waitingFor errors: [NSFileProviderError.Code]) async -> Bool
    /// Has macOS offer the item to the engine once more, with its contents if they were not uploaded. See `ItemOffer`
    /// for what an error means.
    func offerAgain(_ identifier: String, in folder: AccountFolder) async throws
    func files(in folder: AccountFolder) throws -> ItemFiles

    /// Where macOS has the item now. The URL is security-scoped.
    func location(ofItem identifier: String, in folder: AccountFolder) async throws -> URL
    func startDownload(at location: URL) async throws
    /// Waits for macOS to begin the download, if it has not. Returns false if it did not begin within the limit.
    func cancelDownload(at location: URL, within limit: Duration) async -> Bool
}

extension FolderService {
    func removeFolder(id: UUID) async throws -> RemovedFolder {
        try await removeFolder(id: id) { try await $0() }
    }
}

/// What became of an item that the engine reported as excluded from sync.
enum ReportedItemState { case excluded, synced, missing }

struct DomainService: FolderService {
    let supportDirectory: URL
    let removalsDirectory: URL
    let itemPaths = ItemPaths()

    /// Longer than the limit after which the app says that macOS is slow, which is to be said first.
    private static let listingLimit = Duration.seconds(120)

    func folders() async throws -> [UUID: AccountFolder] {
        try await Reply.value(within: Self.listingLimit) { reply in
            NSFileProviderManager.getDomainsWithCompletionHandler { @Sendable domains, error in
                if let error {
                    reply.finish(.failure(error))
                    return
                }
                let folders = domains.compactMap { domain in
                    UUID(uuidString: domain.identifier.rawValue).map {
                        ($0, AccountFolder(domain: domain, isEnabled: domain.userEnabled))
                    }
                }
                reply.finish(.success(Dictionary(folders) { first, _ in first }))
            }
        }
    }

    func addFolder(id: UUID, displayName: String) async throws {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(id.uuidString),
            displayName: displayName
        )
        domain.supportsSyncingTrash = true
        try await NSFileProviderManager.add(domain)
    }

    func removeFolder(id: UUID, asking: @escaping MacOSRequest) async throws -> RemovedFolder {
        try await remover(of: id).removeFolder(id: id, asking: asking)
    }

    func removeFolderToRebuild(id: UUID, asking: @escaping MacOSRequest) async throws -> RemovedFolder {
        try await remover(of: id).removeFolder(id: id, savingFiles: true, asking: asking)
    }

    func traces(ofFolder id: UUID) -> FolderTraces { FolderRemover.traces(ofFolder: id, in: removalsDirectory) }

    func forgetTraces(ofFolder id: UUID) throws {
        try FolderRemover.forgetTraces(ofFolder: id, in: removalsDirectory)
    }

    func supportFilesPath(id: UUID) -> String {
        supportDirectory.appending(path: id.uuidString).path(percentEncoded: false)
    }

    func erase(_ path: String) throws {
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch CocoaError.fileNoSuchFile {}
    }

    func isOnDisk(_ path: String) -> Bool {
        var status = stat()
        return lstat(path, &status) == 0 || errno != ENOENT
    }

    private func remover(of id: UUID) -> FolderRemover {
        FolderRemover(
            directory: removalsDirectory,
            find: { try await folders()[id] },
            locate: { try await Self.location(of: .rootContainer, in: manager(of: $0)) },
            remove: { try await NSFileProviderManager.remove($0.domain, mode: .preserveDirtyUserData) }
        )
    }

    func eraseFolder(id: UUID) async throws {
        if let folder = try await folders()[id] {
            _ = try await NSFileProviderManager.remove(folder.domain, mode: .removeAll)
        }
        try forgetRemovals(ofFolder: id)
    }

    func forgetRemovals(ofFolder id: UUID) throws {
        try FolderRemover.forgetRemovals(ofFolder: id, in: removalsDirectory)
    }

    func finishRemovals(existing: Set<UUID>) async -> [RemovedFolder] {
        await FolderRemover.finishRemovals(in: removalsDirectory, existing: existing)
    }

    func forgetRemoval(_ id: UUID) throws { try FolderRemover.forgetRemoval(id, in: removalsDirectory) }

    func deleteSupportFiles(id: UUID) throws {
        do {
            try FileManager.default.removeItem(at: supportDirectory.appending(path: id.uuidString))
        } catch CocoaError.fileNoSuchFile {}
    }

    func deleteLogs(keeping ids: Set<UUID>) throws { try LeftoverLogs.delete(in: supportDirectory, keeping: ids) }

    func location(of folder: AccountFolder) async throws -> URL {
        try await Self.location(of: .rootContainer, in: manager(of: folder))
    }

    func changes() -> AsyncStream<Void> { Self.notifications(named: .fileProviderDomainDidChange) }

    static func notifications(named name: Notification.Name) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            // macOS posts them only after the domains were read once.
            nonisolated(unsafe) let observer = NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: nil
            ) { _ in continuation.yield() }
            continuation.onTermination = { _ in NotificationCenter.default.removeObserver(observer) }
        }
    }
}
