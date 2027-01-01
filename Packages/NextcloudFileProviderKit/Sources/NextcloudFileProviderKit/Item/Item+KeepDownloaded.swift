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
    /// every descendant the database already knows about.
    ///
    /// For every file descendant (including the item itself if it is a file),
    /// `requestDownloadForItem` is issued when the payload is not yet local, so
    /// content is pulled down immediately and automatically rather than lazily.
    ///
    func set(keepDownloaded: Bool, domain: NSFileProviderDomain) async throws {
        guard let manager = NSFileProviderManager(for: domain) else {
            if #available(macOS 14.1, *) {
                throw NSFileProviderError(.providerDomainNotFound)
            } else {
                let providerDomainNotFoundErrorCode = -2013
                throw NSError(domain: NSFileProviderErrorDomain, code: providerDomainNotFoundErrorCode, userInfo: [NSLocalizedDescriptionKey: "Failed to get manager for domain."])
            }
        }

        var outcome: FragmentationOutcome?
        // Listing a directory first finds the items never enumerated here. Every change of the
        // database is made before the first signal, so that an unpin takes effect at once.
        if !keepDownloaded {
            outcome = try dbManager.stopKeeping(metadata)
        } else if metadata.directory {
            try await KeptFolderListing(account: account, remoteInterface: remoteInterface, dbManager: dbManager, domain: domain, log: logger.log).keep(metadata)
        } else {
            _ = try dbManager.set(keepDownloaded: true, for: metadata)
        }

        var descendants = [SendableItemMetadata]()
        if metadata.directory {
            if keepDownloaded {
                descendants = try dbManager.keepKnownDescendants(of: metadata)
                // The user unpinned it while it was listed, and that signalled its state.
                guard dbManager.itemMetadata(ocId: metadata.ocId)?.keepDownloaded == true else { return }
            } else {
                descendants = dbManager.childItems(directoryMetadata: metadata)
            }
        }

        try await signalKeepDownloaded(keepDownloaded: keepDownloaded, identifier: itemIdentifier, isDirectory: metadata.directory, isDownloaded: isDownloaded, manager: manager)

        // Items beside the path of an unpinned one are pinned themselves now, and its ancestors
        // no longer are.
        if let outcome {
            await signalFragmentation(outcome, manager: manager)
        }

        for child in descendants {
            do {
                try await signalKeepDownloaded(
                    keepDownloaded: keepDownloaded,
                    identifier: NSFileProviderItemIdentifier(child.ocId),
                    isDirectory: child.directory,
                    isDownloaded: child.downloaded,
                    manager: manager
                )
            } catch let error as NSFileProviderError where error.code == .noSuchItem {
                // Expected, because the framework's item store only knows what enumeration
                // handed it and the flag in the database applies when it first enumerates the item.
                logger.debug(
                    "Framework does not know this descendant yet; its pin applies when the item is first enumerated.",
                    [.item: child.ocId, .name: child.fileName]
                )
            } catch {
                logger.error(
                    "Could not signal keep-downloaded change to framework for descendant.",
                    [.item: child.ocId, .name: child.fileName, .error: error]
                )
            }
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

    ///
    /// Tell the framework what cutting the pins above this item changed.
    ///
    /// The framework refuses `evictItem` on items whose effective content policy is
    /// `.downloadEagerlyAndKeepDownloaded`, and that policy inherits down the tree, so unpinning a
    /// deep item takes its ancestors out of the pin and pins the items beside the path.
    ///
    private func signalFragmentation(_ outcome: FragmentationOutcome, manager: NSFileProviderManager) async {
        // Cousins newly transitioned from `.inherited` (under a strict-pinned
        // ancestor) to an explicit pin must be told to the framework so it
        // refreshes their `contentPolicy` to `.downloadEagerlyAndKeepDownloaded`
        // — otherwise the unpin of the path ancestors would silently take
        // them down with the path.
        for cousin in outcome.newlyPinnedCousins {
            do {
                try await signalKeepDownloaded(keepDownloaded: true, identifier: NSFileProviderItemIdentifier(cousin.ocId), isDirectory: cousin.directory, isDownloaded: cousin.downloaded, manager: manager)
            } catch {
                logger.error("Could not signal newly-pinned cousin during unpin-path fragmentation.", [.item: cousin.ocId, .name: cousin.fileName, .error: error])
            }
        }

        // Apply ancestor flips top-down (pin root first). Order does not affect
        // correctness — each ancestor is independent — but matches the
        // conceptual order of "cut from the top of the strict-pin chain
        // downward".
        for ancestor in outcome.unpinnedAncestors.reversed() {
            do {
                try await signalKeepDownloaded(keepDownloaded: false, identifier: NSFileProviderItemIdentifier(ancestor.ocId), isDirectory: ancestor.directory, isDownloaded: ancestor.downloaded, manager: manager)
            } catch {
                logger.error("Could not signal fragmented ancestor unpin to framework.", [.item: ancestor.ocId, .name: ancestor.fileName, .error: error])
            }
        }
    }

    ///
    /// Outcome of a database-only fragmentation walk.
    ///
    /// `unpinnedAncestors` are listed bottom-up (immediate parent first, pin
    /// root last) — the order in which the walk discovered them. Callers that
    /// signal the framework should emit the unpin events top-down to mirror
    /// the conceptual "cut from the top of the strict-pin chain downward".
    ///
    internal struct FragmentationOutcome {
        let unpinnedAncestors: [SendableItemMetadata]
        let newlyPinnedCousins: [SendableItemMetadata]
    }

    /// The database part of an unpin above this item alone, without signalling the framework.
    internal func fragmentPathToRootInDatabase() throws -> FragmentationOutcome {
        try dbManager.database.write(durability: .full) { try dbManager.fragmentPins(above: metadata, in: $0) }
    }
}
