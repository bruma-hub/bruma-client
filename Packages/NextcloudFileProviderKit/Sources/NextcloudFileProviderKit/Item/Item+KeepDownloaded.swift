//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider

public extension Item {
    func toggle(keepDownloadedIn domain: NSFileProviderDomain) async throws {
        try await set(keepDownloaded: !keepDownloaded, domain: domain)
    }

    ///
    /// Apply or clear the "keep downloaded" state for this item and, when it is
    /// a directory, recursively for every descendant.
    ///
    /// When enabling on a directory, ``KeptFolderListing`` lists it first so
    /// the local database learns about every descendant on the server — even
    /// those that were never enumerated locally. This makes the user's intent
    /// ("pin the whole subtree") match reality regardless of prior browsing.
    ///
    /// When disabling, no server round-trip is needed: the flag is cleared on
    /// every descendant the database already knows about. Below a kept folder
    /// the item is also recorded as left out, which the folder does not undo.
    ///
    /// For every file descendant (including the item itself if it is a file),
    /// `requestDownloadForItem` is issued when the payload is not yet local, so
    /// content is pulled down immediately and automatically rather than lazily.
    ///
    /// - Parameters:
    ///   - progress: Counts the folders listed and the items macOS is told about. Its total grows as folders are found.
    ///   - didBegin: Called once a folder is recorded as kept, before it is listed.
    ///   - keepingChoices: For a folder, what was left out below it stays left out.
    /// - Throws: `CancellationError` if the task is canceled while enabling. What was kept and left out is then as before.
    ///
    func set(keepDownloaded: Bool, domain: NSFileProviderDomain, progress: Progress? = nil, didBegin: @Sendable () -> Void = {}, keepingChoices: Bool = false) async throws {
        guard let manager = NSFileProviderManager(for: domain) else {
            if #available(macOS 14.1, *) {
                throw NSFileProviderError(.providerDomainNotFound)
            } else {
                let providerDomainNotFoundErrorCode = -2013
                throw NSError(domain: NSFileProviderErrorDomain, code: providerDomainNotFoundErrorCode, userInfo: [NSLocalizedDescriptionKey: "Failed to get manager for domain."])
            }
        }

        // Every change of the database is made before the first signal, so that an unpin takes effect at once.
        guard keepDownloaded else {
            try dbManager.stopKeeping(metadata)
            let descendants = metadata.directory ? dbManager.childItems(directoryMetadata: metadata) : []
            try await signalKeepDownloaded(keepDownloaded: false, identifier: itemIdentifier, isDirectory: metadata.directory, isDownloaded: isDownloaded, manager: manager)
            for child in descendants {
                await signalDescendant(child, keepDownloaded: false, manager: manager)
            }
            return
        }

        let keep = try dbManager.beginKeep(of: metadata)
        defer { dbManager.endKeep(keep) }
        var isRecorded = false
        do {
            var folders = 0
            var descendants = [SendableItemMetadata]()
            if metadata.directory {
                // Listing a directory first finds the items never enumerated here.
                try await KeptFolderListing(account: account, remoteInterface: remoteInterface, dbManager: dbManager, domain: domain, log: logger.log).keep(metadata, keepingChoices: keepingChoices, didBegin: {
                    // The badge and "Allow Automatic Removal", which stops this, show at once.
                    try? await manager.requestModification(of: [.lastUsedDate], forItemWithIdentifier: itemIdentifier)
                    didBegin()
                }, report: { listed, found in
                    folders = found
                    progress?.totalUnitCount = Int64(found + 1)
                    progress?.completedUnitCount = Int64(listed)
                })
                descendants = try dbManager.keepKnownDescendants(of: metadata)
                // The user unpinned it while it was listed, and that signalled its state.
                guard dbManager.itemMetadata(ocId: metadata.ocId)?.keepDownloaded == true else { return }
            } else {
                try dbManager.chooseToKeep(metadata)
            }
            isRecorded = true

            progress?.totalUnitCount = Int64(folders + descendants.count + 1)
            try Task.checkCancellation()
            try await signalKeepDownloaded(keepDownloaded: true, identifier: itemIdentifier, isDirectory: metadata.directory, isDownloaded: isDownloaded, manager: manager)
            progress?.completedUnitCount = Int64(folders + 1)
            for child in descendants {
                try Task.checkCancellation()
                await signalDescendant(child, keepDownloaded: true, manager: manager)
                progress?.completedUnitCount += 1
            }
        } catch {
            let isCanceled = Task.isCancelled
            if isCanceled || !isRecorded {
                try dbManager.cancelKeep(keep)
            }
            guard isCanceled else { throw error }
            await signalRestored(manager: manager)
            throw CancellationError()
        }
    }

    /// After a choice was taken back. The rows changed again, which the working set delivers. The item itself is asked for at once, also when a folder above keeps it.
    private func signalRestored(manager: NSFileProviderManager) async {
        let isStillKept = dbManager.itemMetadata(ocId: metadata.ocId)?.keepDownloaded == true
        try? await signalKeepDownloaded(keepDownloaded: isStillKept, identifier: itemIdentifier, isDirectory: metadata.directory, isDownloaded: isDownloaded, manager: manager)
        try? await manager.signalEnumerator(for: .workingSet)
    }

    private func signalDescendant(_ child: SendableItemMetadata, keepDownloaded: Bool, manager: NSFileProviderManager) async {
        do {
            try await signalKeepDownloaded(keepDownloaded: keepDownloaded, identifier: NSFileProviderItemIdentifier(child.ocId), isDirectory: child.directory, isDownloaded: child.downloaded, manager: manager)
        } catch let error as NSFileProviderError where error.code == .noSuchItem {
            // Expected, because the framework's item store only knows what enumeration
            // handed it and the flag in the database applies when it first enumerates the item.
            logger.debug("Framework does not know this descendant yet; its pin applies when the item is first enumerated.", [.item: child.ocId, .name: child.fileName])
        } catch {
            logger.error("Could not signal keep-downloaded change to framework for descendant.", [.item: child.ocId, .name: child.fileName, .error: error])
        }
    }

    ///
    /// Ask the File Provider framework to realise a keep-downloaded change.
    ///
    /// When enabling and the item is a file whose payload is not yet local,
    /// request an immediate download; the framework will call back into our
    /// `fetchContents` to actually pull the bytes. Otherwise — for folders,
    /// already-downloaded files, and the disable path — just bump
    /// `lastUsedDate` so the framework re-evaluates eviction/pin state.
    ///
    private func signalKeepDownloaded(keepDownloaded: Bool, identifier: NSFileProviderItemIdentifier, isDirectory: Bool, isDownloaded: Bool, manager: NSFileProviderManager) async throws {
        if keepDownloaded, !isDirectory, !isDownloaded {
            // The user can have released it while others were signalled.
            guard dbManager.itemMetadata(ocId: identifier.rawValue)?.keepDownloaded == true else { return }
            try await manager.requestDownloadForItem(withIdentifier: identifier)
        } else {
            try await manager.requestModification(of: [.lastUsedDate], forItemWithIdentifier: identifier)
        }
    }
}
