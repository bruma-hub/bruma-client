//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

///
/// Translating derived metadata into the `NSFileProviderEnumerationObserver` /
/// `NSFileProviderChangeObserver` callbacks the framework expects.
///
extension Enumerator {
    ///
    /// Report one page of items to the enumeration observer and finish on the given continuation page.
    ///
    /// Callers paginate: each invocation passes a single page's worth of `itemMetadatas` together with the
    /// already-encoded `nextPage` to continue from (`nil` ends the enumeration). Keeping each page under
    /// the framework's per-page limit is the caller's responsibility — see ``effectiveBatchSize(suggested:)``.
    ///
    /// Right before the observer takes the page, every item of it is marked as reported, including the rows
    /// the conversion leaves out on purpose, which are never handed over at all. A folder read for
    /// the page is not marked: it is not a child of the enumerated container. Neither is an item without a folder, which is set aside. When the mark cannot be
    /// written, the page is not handed over and the enumeration finishes with an error. A page for
    /// an invalidated enumerator may never be ingested, so it is handed over without marking the rows it
    /// delivers in their stored state, also when the invalidation lands while the marks are written. Rows it
    /// delivers in another state are still repaired, as the system may take the page all the same.
    ///
    /// - Parameter expectedParentIdentifier: The parent every reported item must have. A missing or different parent expires the page.
    /// - Parameter isCancelled: Returns `true` when a cancelled or superseded request should finish with `.pageExpired`.
    func completeEnumerationObserver(
        _ observer: NSFileProviderEnumerationObserver,
        nextPage: NSFileProviderPage?,
        itemMetadatas: [SendableItemMetadata],
        expectedParentIdentifier: NSFileProviderItemIdentifier? = nil,
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled }
    ) {
        Task {
            guard !isCancelled() else {
                observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                return
            }
            let signposter = EnumerationSignposter.signposter
            let toItemsState = signposter.beginInterval(
                "ToFileProviderItems",
                id: signposter.makeSignpostID(),
                "count=\(itemMetadatas.count)"
            )
            do {
                let (items, notReported) = if expectedParentIdentifier == nil {
                    try await itemsWithTheirFolders(itemMetadatas, setsAside: enumeratedItemIdentifier == .workingSet, isCancelled: isCancelled)
                } else {
                    try await (itemMetadatas.toFileProviderItems(account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: self.logger.log), Set<String>())
                }
                signposter.endInterval("ToFileProviderItems", toItemsState)

                await MainActor.run {
                    let hasDifferentParent = expectedParentIdentifier.map { parent in
                        items.contains { $0.parentItemIdentifier != parent }
                    } ?? false
                    guard !isCancelled(), !hasDifferentParent else {
                        observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                        return
                    }
                    // Marked on the main actor together with the hand-over, so the marks follow the order in which pages and replies reach the system.
                    if !dbManager.markReported(itemMetadatas.filter { !notReported.contains($0.ocId) }, unless: { invalidation.isSet }) {
                        logger.error("Not handing over the page because its reported state could not be recorded.", [.item: enumeratedItemIdentifier])
                        observer.finishEnumeratingWithError(ErrorPolicy.error(for: .database))
                        return
                    }

                    dbManager.forgetSetAside(items.map(\.itemIdentifier.rawValue))

                    // Begin/end stay in this MainActor scope; both observer calls are synchronous.
                    let reportState = signposter.beginInterval(
                        "ObserverReport", id: signposter.makeSignpostID(), "items=\(items.count)"
                    )
                    observer.didEnumerate(items)
                    logger.info("Did enumerate \(items.count) items. Next page is nil: \(nextPage == nil)")
                    observer.finishEnumerating(upTo: nextPage)
                    signposter.endInterval("ObserverReport", reportState)
                }
            } catch {
                signposter.endInterval("ToFileProviderItems", toItemsState)
                let isExpired = isCancelled() || (expectedParentIdentifier != nil && Self.isMissingFolder(error))
                observer.finishEnumeratingWithError(isExpired ? NSFileProviderError(.pageExpired) : error)
            }
        }
    }

    ///
    /// Run a lookup of the stored change-delivery state.
    ///
    /// When the state cannot be read, the enumeration is finished with an error and `nil` is returned. Nothing is reset or acknowledged, so the framework asks again from the same anchor and the stored changes are neither re-derived nor discarded.
    ///
    func readDeliveryState<T>(reportingTo observer: NSFileProviderChangeObserver, _ lookup: () throws -> T) -> T? {
        do {
            return try lookup()
        } catch {
            logger.error("Could not read the stored change delivery session. Finishing the enumeration with an error.", [.item: enumeratedItemIdentifier, .error: error])
            observer.finishEnumeratingWithError(ErrorPolicy.error(for: .database))
            return nil
        }
    }

    ///
    /// Pop the next batch from ``changeBuffer`` and report it.
    ///
    /// Intermediate batches (`moreComing == true`) return a durable continuation anchor. Only the final
    /// batch returns the buffered `finalAnchor` (the working set advances to ``currentAnchor``; a regular
    /// container preserves its incoming anchor).
    ///
    func drainChangeBuffer(
        for observer: NSFileProviderChangeObserver,
        finalAnchor: NSFileProviderSyncAnchor,
        suggested: Int?
    ) {
        guard let batch = changeBuffer.prepareChangeDeliveryBatch(maxItems: effectiveBatchSize(suggested: suggested)) else {
            // The stored changes stay put; the framework asks again later with the same anchor.
            logger.error("Could not prepare the next change batch. Finishing the enumeration with an error.", [.item: enumeratedItemIdentifier])
            observer.finishEnumeratingWithError(ErrorPolicy.error(for: .database))
            return
        }

        let reportedAnchor = if let continuationAnchorRawValue = batch.continuationAnchorRawValue {
            NSFileProviderSyncAnchor(rawValue: continuationAnchorRawValue)
        } else if let finalAnchorRawValue = batch.finalAnchorRawValue {
            NSFileProviderSyncAnchor(rawValue: finalAnchorRawValue)
        } else {
            finalAnchor
        }
        logger.info(
            "Reporting change batch. updated: \(batch.updated.count), deleted: \(batch.deleted.count), moreComing: \(batch.moreComing)",
            [.item: enumeratedItemIdentifier]
        )
        completeChangesBatch(
            observer,
            updated: batch.updated,
            deleted: batch.deleted,
            anchor: reportedAnchor,
            moreComing: batch.moreComing,
            acknowledgement: batch.acknowledgement
        )
    }

    /// Report one batch of changes and acknowledge it after the observer finishes.
    /// The caller keeps the batch within the framework's size limit and orders updates parents-first.
    /// Deletions remain available for replay until acknowledgement. A `nil` acknowledgement means the batch was not
    /// prepared from the change buffer and has nothing to acknowledge.
    func completeChangesBatch(
        _ observer: NSFileProviderChangeObserver,
        updated: [SendableItemMetadata],
        deleted: [SendableItemMetadata],
        anchor: NSFileProviderSyncAnchor,
        moreComing: Bool,
        acknowledgement: (sessionId: String, endSequence: Int)?
    ) {
        let updated = dbManager.atStoredLocations(updated)

        // Per-item trace so a debug archive can reconstruct exactly which items each batch carried.
        for metadata in updated {
            logger.debug("Reporting updated item in change batch.", [.item: metadata.ocId, .name: metadata.fileName])
        }

        for metadata in deleted {
            logger.debug("Reporting deleted item in change batch.", [.item: metadata.ocId, .name: metadata.fileName])
        }

        reportBatchUpdates(
            observer,
            updated: updated,
            deleted: deleted,
            anchor: anchor,
            moreComing: moreComing,
            acknowledgement: acknowledgement
        )
    }

    ///
    /// Convert updated items, report the deletions and the updates, finish the batch, then acknowledge it.
    /// An update whose folder is missing on the server is set aside, see ``itemsWithTheirFolders(_:setsAside:isCancelled:)``.
    ///
    /// A buffered snapshot which differs from the stored state of a row the system holds a state of is left
    /// out, so newer state is not overwritten, and so is a deletion whose row is live again. Batches are not
    /// marked as reported: the framework may ask again from the anchor this batch started at, and the
    /// advancing anchor already keeps delivered rows out of the next derivation.
    ///
    private func reportBatchUpdates(
        _ observer: NSFileProviderChangeObserver,
        updated: [SendableItemMetadata],
        deleted: [SendableItemMetadata],
        anchor: NSFileProviderSyncAnchor,
        moreComing: Bool,
        acknowledgement: (sessionId: String, endSequence: Int)?
    ) {
        Task { [updated, deleted] in
            do {
                let convertedItems = try await itemsWithTheirFolders(updated, setsAside: true).items

                Task { @MainActor in
                    // Checked on the main actor right before the hand-over, so a page marked during the conversion is seen.
                    let updatedItems = dbManager.notYetReported(convertedItems, metadata: \.metadata)
                    if updatedItems.count < convertedItems.count {
                        logger.debug("Leaving buffered updates out of the batch because their rows hold newer state.", [.item: enumeratedItemIdentifier, .name: "\(convertedItems.count - updatedItems.count) item(s)"])
                    }

                    let storedDeletions = dbManager.itemMetadatas(ocIds: deleted.map(\.ocId))
                    let deletedIdentifiers = deleted.compactMap { metadata -> NSFileProviderItemIdentifier? in
                        guard !metadata.ocId.isEmpty else {
                            return nil
                        }

                        guard storedDeletions?[metadata.ocId]?.deleted != false else {
                            logger.debug("Leaving a buffered deletion out of the batch because the item is live again.", [.item: metadata.ocId])
                            return nil
                        }

                        return NSFileProviderItemIdentifier(metadata.ocId)
                    }

                    if !deletedIdentifiers.isEmpty {
                        observer.didDeleteItems(withIdentifiers: deletedIdentifiers)
                    }

                    if !updatedItems.isEmpty {
                        observer.didUpdate(updatedItems)
                        dbManager.folderCountsChanged(byUnmarkedFilesIn: updatedItems.map(\.metadata))
                    }
                    dbManager.forgetSetAside(updatedItems.map(\.itemIdentifier.rawValue))

                    observer.finishEnumeratingChanges(upTo: anchor, moreComing: moreComing)
                    changeBuffer.acknowledgeBatch(acknowledgement)

                    // The enumeration is no longer outstanding from here on; a pass which stopped early asks for the next one now.
                    if !moreComing, enumeratedItemIdentifier == .workingSet, dbManager.workingSetResumeRequest.consume() {
                        resumeAfterDelay()
                    }
                }
            } catch {
                logger.error("Could not read the folder of an updated item. Finishing the enumeration of changes with an error.", [.item: enumeratedItemIdentifier, .error: error])
                observer.finishEnumeratingWithError(error)
            }
        }
    }
}
