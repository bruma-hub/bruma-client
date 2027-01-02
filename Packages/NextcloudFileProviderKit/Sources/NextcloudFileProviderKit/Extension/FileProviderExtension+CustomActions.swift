//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudFileProviderXPC
import OSLog

extension FileProviderExtension: NSFileProviderCustomAction {
    public func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier, onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier], completionHandler: @Sendable @escaping ((any Error)?) -> Void) -> Progress {
        waitForRestoration()

        switch actionIdentifier {
            case .fileActions:
                guard let itemIdentifier = itemIdentifiers.first else {
                    logger.error("Failed to get first item identifier for file actions action.")
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return Progress()
                }

                guard let dbManager = usableDatabase else {
                    logger.error("Cannot fetch metadata for item file actions due to database manager not being available.", [.item: itemIdentifier])
                    completionHandler(ErrorPolicy.error(for: .menuCommand))
                    return Progress()
                }

                guard dbManager.itemMetadataForRemoteAction(itemIdentifier) != nil else {
                    completionHandler(ErrorPolicy.error(for: .menuCommand))
                    return Progress()
                }

                Task {
                    guard let userVisibleURL = try await manager?.getUserVisibleURL(for: itemIdentifier) else {
                        logger.error("Failed to get user-visible URL for item.", [.item: itemIdentifier])
                        completionHandler(NSFileProviderError(.noSuchItem))
                        return
                    }

                    guard let metadata = dbManager.itemMetadataForRemoteAction(itemIdentifier) else {
                        logger.error("Failed to get metadata for item.", [.item: itemIdentifier])
                        completionHandler(ErrorPolicy.error(for: .menuCommand))
                        return
                    }

                    let path = userVisibleURL.path
                    let domainIdentifier = domain.identifier.rawValue
                    logger.info("Telling main app to present file actions.", [.item: path, .domain: domainIdentifier])
                    guard let app = connectedApp else {
                        completionHandler(Self.appNotRunningError)
                        return
                    }
                    app.presentFileActions(metadata.ocId, path: path, remoteItemPath: metadata.path, withDomainIdentifier: domainIdentifier)
                    completionHandler(nil)
                }

                return Progress()
            case .openInBrowser:
                guard let itemIdentifier = itemIdentifiers.first else {
                    logger.error("Failed to get first item identifier for open in browser action.")
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return Progress()
                }

                guard itemIdentifier != .rootContainer else {
                    guard let app = connectedApp else {
                        completionHandler(Self.appNotRunningError)
                        return Progress()
                    }

                    app.openItemInBrowser("", remoteItemPath: "/", forDomainIdentifier: domain.identifier.rawValue)
                    completionHandler(nil)
                    return Progress()
                }

                guard let dbManager = usableDatabase else {
                    logger.error("Cannot fetch metadata for open in browser action due to database manager not being available.", [.item: itemIdentifier])
                    completionHandler(ErrorPolicy.error(for: .menuCommand))
                    return Progress()
                }

                guard let metadata = dbManager.itemMetadataForRemoteAction(itemIdentifier) else {
                    logger.error("Failed to get metadata for open in browser action.", [.item: itemIdentifier])
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return Progress()
                }

                // The main app needs the numeric file ID to build the internal link.
                guard !metadata.fileId.isEmpty else {
                    logger.error("Cannot open item in browser because the metadata has no fileId.", [.item: itemIdentifier])
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return Progress()
                }

                let domainIdentifier = domain.identifier.rawValue
                guard let app = connectedApp else {
                    completionHandler(Self.appNotRunningError)
                    return Progress()
                }

                logger.info("Telling main app to open item in browser.", [.item: metadata.path, .domain: domainIdentifier])
                app.openItemInBrowser(metadata.fileId, remoteItemPath: metadata.path, forDomainIdentifier: domainIdentifier)
                completionHandler(nil)

                return Progress()
            case .copyInternalLink:
                guard let itemIdentifier = itemIdentifiers.first else {
                    logger.error("Failed to get first item identifier for copy internal link action.")
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return Progress()
                }

                guard let dbManager = usableDatabase else {
                    logger.error("Cannot fetch metadata for copy internal link action due to database manager not being available.", [.item: itemIdentifier])
                    completionHandler(ErrorPolicy.error(for: .menuCommand))
                    return Progress()
                }

                guard let metadata = dbManager.itemMetadataForRemoteAction(itemIdentifier) else {
                    logger.error("Failed to get metadata for copy internal link action.", [.item: itemIdentifier])
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return Progress()
                }

                // The main app needs the numeric file ID to build the internal link.
                guard !metadata.fileId.isEmpty else {
                    logger.error("Cannot copy internal link because the metadata has no fileId.", [.item: itemIdentifier])
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return Progress()
                }

                let domainIdentifier = domain.identifier.rawValue
                guard let app = connectedApp else {
                    completionHandler(Self.appNotRunningError)
                    return Progress()
                }

                logger.info("Telling main app to copy internal link.", [.item: metadata.path, .domain: domainIdentifier])
                app.copyInternalLink(forItem: metadata.fileId, remoteItemPath: metadata.path, forDomainIdentifier: domainIdentifier)
                completionHandler(nil)

                return Progress()
            case .lock, .unlock:
                return performLockAction(locking: actionIdentifier == .lock, onItemsWithIdentifiers: itemIdentifiers, completionHandler: completionHandler)
            case .keepDownloaded:
                return performKeepDownloadedAction(keepDownloaded: true, onItemsWithIdentifiers: itemIdentifiers, completionHandler: completionHandler)
            case .evictAutomatically:
                return performKeepDownloadedAction(keepDownloaded: false, onItemsWithIdentifiers: itemIdentifiers, completionHandler: completionHandler)
            case .evict, .evictDescendants:
                // Same handler for both — the folder variant exists only to carry
                // a folder-appropriate menu label ("Remove downloaded items").
                // `evictItem` recurses into a directory's contents.
                return performEvictAction(onItemsWithIdentifiers: itemIdentifiers, completionHandler: completionHandler)
            default:
                logger.error("Unsupported action: \(actionIdentifier.rawValue)")
                completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
                return Progress()
        }
    }

    /// Nil without a connection, as when the app quit.
    private var connectedApp: (any AppProtocol)? {
        hasConnections ? app : nil
    }

    private static var appNotRunningError: NSError {
        NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError, userInfo: [
            NSLocalizedDescriptionKey: String(localized: "Open Bruma, then try again.", bundle: .module),
        ])
    }

    private func performKeepDownloadedAction(
        keepDownloaded: Bool,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @Sendable @escaping ((any Error)?) -> Void
    ) -> Progress {
        guard let ncAccount else {
            logger.error("Not setting keep offline for items, account not set up yet.")
            completionHandler(unavailableError)
            return Progress()
        }
        guard let dbManager = usableDatabase else {
            logger.error("Not setting keep offline for items as database is unreachable.")
            completionHandler(ErrorPolicy.error(for: .menuCommand))
            return Progress()
        }

        let progress = Progress()

        // If there are no items, complete successfully immediately.
        if itemIdentifiers.isEmpty {
            logger.info("No items to process for keepDownloaded action.")
            completionHandler(nil)
            return progress
        }

        // Explicitly set totalUnitCount for clarity, though addChild with pendingUnitCount also defines this.
        progress.totalUnitCount = Int64(itemIdentifiers.count)

        let work = Task {
            let localNcKit = self.remote
            let localDomain = self.domain

            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for identifier in itemIdentifiers {
                        let itemProgress = Progress(totalUnitCount: 1)
                        progress.addChild(itemProgress, withPendingUnitCount: 1)
                        group.addTask {
                            // This task processes one item.
                            guard let item = await Item.storedItem(
                                identifier: identifier,
                                account: ncAccount,
                                remoteInterface: localNcKit,
                                dbManager: dbManager,
                                log: self.log
                            ) else {
                                throw NSError.fileProviderErrorForNonExistentItem(
                                    withIdentifier: identifier
                                )
                            }
                            try await item.set(keepDownloaded: keepDownloaded, domain: localDomain, progress: itemProgress) {
                                // So that the status panel shows the downloads being checked.
                                self.app?.reportOpenFailuresChanged(forDomainIdentifier: localDomain.identifier.rawValue)
                            }
                            itemProgress.completedUnitCount = itemProgress.totalUnitCount
                        }
                    }

                    try await group.waitForAll()
                }
                logger.info("All items successfully processed for keepDownloaded=\(keepDownloaded)")
                // The app must not keep saying what was true before.
                app?.reportOpenFailuresChanged(forDomainIdentifier: localDomain.identifier.rawValue)
                completionHandler(nil)
            } catch is CancellationError {
                logger.info("The keepDownloaded action was canceled.")
                app?.reportOpenFailuresChanged(forDomainIdentifier: localDomain.identifier.rawValue)
                completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            } catch {
                logger.error("Error during keepDownloaded=\(keepDownloaded) action: \(error.localizedDescription)")
                completionHandler(error)
            }
        }
        // Allowing removal changes the database at once, so only keeping has anything to stop.
        if keepDownloaded {
            progress.cancellationHandler = { work.cancel() }
        }
        return progress
    }

    ///
    /// Handle "Remove download" (a file) and "Remove downloaded items" (a folder or the root) — both routed here.
    ///
    /// macOS refuses `evictItem` on items whose `contentPolicy` is `.downloadEagerlyAndKeepDownloaded`.
    ///
    /// - For a **file**: to honour the user's explicit gesture even on a pinned file, we first clear its keep-downloaded flag — which flips `contentPolicy` back to `.inherited` and signals the framework — and then evict it.
    /// - For a **directory** (including the root): we evict each *evictable* (downloaded, non-pinned) descendant file individually rather than calling `evictItem` on the directory. This leaves individually-pinned descendants materialized (honouring the explicit per-item choice), never asks the framework to evict strict-pinned content (so it cannot hit -2008), and does not rely on `evictItem` recursing into a directory or the root pseudo-container.
    ///
    private func performEvictAction(onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier], completionHandler: @Sendable @escaping ((any Error)?) -> Void) -> Progress {
        guard let ncAccount else {
            logger.error("Not removing downloads because account is not set up yet.")
            completionHandler(unavailableError)
            return Progress()
        }

        guard let dbManager = usableDatabase else {
            logger.error("Not removing downloads because database is unreachable.")
            completionHandler(ErrorPolicy.error(for: .menuCommand))
            return Progress()
        }

        guard let manager else {
            logger.error("Not removing downloads because file provider manager is not available.")
            completionHandler(NSFileProviderError(.providerNotFound))
            return Progress()
        }

        let progress = Progress()

        if itemIdentifiers.isEmpty {
            logger.info("No items to process for remove download action.")
            completionHandler(nil)
            return progress
        }

        progress.totalUnitCount = Int64(itemIdentifiers.count)

        Task {
            let localNcKit = self.remote
            let localDomain = self.domain

            do {
                var tally = DownloadRemoval.Tally()
                try await withThrowingTaskGroup(of: DownloadRemoval.Tally.self) { group in
                    for identifier in itemIdentifiers {
                        group.addTask {
                            guard let item = await Item.storedItem(identifier: identifier, account: ncAccount, remoteInterface: localNcKit, dbManager: dbManager, log: self.log) else {
                                throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
                            }

                            let holdsUnsentEdit = item.metadata.isPendingConflictCopy || dbManager.hasUnsentEdit(identifier.rawValue)
                            let isAlone = itemIdentifiers.count == 1

                            if item.metadata.directory, !holdsUnsentEdit {
                                // "Remove downloaded items" on a folder or the root: evict each
                                // evictable (downloaded, non-pinned) descendant file individually.
                                // This leaves individually-pinned descendants materialized —
                                // honoring the user's explicit "Always keep downloaded" — and never
                                // asks the framework to evict strict-pinned content, so it cannot hit
                                // -2008 NonEvictable. It also does not depend on `evictItem`
                                // recursing into a directory (incl. the root pseudo-container).
                                let descendants = dbManager.evictableDescendantFileIdentifiers(directoryMetadata: item.metadata)
                                return await DownloadRemoval.remove(descendants) { try await manager.evictItem(identifier: $0) }
                            }

                            // "Remove download" on a single file. Clear keep-downloaded first so
                            // contentPolicy changes from `.downloadEagerlyAndKeepDownloaded` back
                            // to `.inherited`; `set(keepDownloaded:)` awaits the framework's
                            // acknowledgement, so the policy refresh has propagated by the time it
                            // returns.
                            if item.keepDownloaded, !holdsUnsentEdit {
                                try await item.set(keepDownloaded: false, domain: localDomain)
                            }

                            return try await DownloadRemoval.remove(identifier, holdsUnsentEdit: holdsUnsentEdit, isAlone: isAlone) { try await manager.evictItem(identifier: $0) }
                        }
                    }

                    for try await kept in group {
                        tally += kept
                        progress.completedUnitCount += 1
                    }
                }

                guard tally.kept == 0 else {
                    completionHandler(DownloadRemoval.error(for: tally))
                    return
                }
                logger.info("All items successfully processed by evict action.")
                completionHandler(nil)
            } catch {
                logger.error("Error during eviction: \(error.localizedDescription)")
                completionHandler(error)
            }
        }

        return progress
    }
}
