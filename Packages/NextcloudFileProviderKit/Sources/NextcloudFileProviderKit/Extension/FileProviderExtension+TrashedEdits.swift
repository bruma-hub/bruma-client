//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import os

extension FileProviderExtension {
    ///
    /// macOS repeats an edit that was refused in the Trash only when it is told to, also when the item was restored elsewhere.
    ///
    /// It is told once per failure, because it then retries every item it cannot synchronize, and each new failure makes the app ask again.
    ///
    func repeatEditsTakenOutOfTrash() async {
        guard let edits = dbManager?.editsRefusedInTrash() else { return }
        var waiting = Set(edits.takenOut)
        // Moved into a folder of the Trash, the item leaves it with that folder here, and stays in the trash of the server.
        for edit in edits.inTrash {
            if let url = try? await locateItem(NSFileProviderItemIdentifier(edit.itemIdentifier)), !url.isInTrash {
                waiting.insert(edit)
            }
        }
        await repeatOnce(waiting, remembering: editsRepeatedAfterTrash)
    }

    /// Have macOS offer these changes again, unless it was told so already. After an error it is told again.
    func repeatOnce(_ waiting: Set<OpenFailureRecord>, remembering told: OSAllocatedUnfairLock<Set<OpenFailureRecord>>) async {
        let unknown = told.withLock { told in
            defer { told = waiting }
            return waiting.subtracting(told)
        }
        guard !unknown.isEmpty else { return }
        do {
            try await repeatHeldChanges()
        } catch {
            logger.error("Could not have macOS offer the changes again that can succeed now.", [.error: error])
            told.withLock { $0.subtract(unknown) }
        }
    }

    ///
    /// Ask macOS for the edits which are recorded as waiting for upload but were answered as done, and for those a store does not tell from other changes.
    ///
    /// The edit can exist only on this Mac, so its row is not settled until macOS offers the contents again or does not have them.
    ///
    func requestEditsLeftWaiting() async {
        guard let dbManager else { return }
        let waiting = dbManager.uploadsWithoutFailure()
        for ocId in waiting + dbManager.assumedEdits().map(\.itemIdentifier).filter({ !waiting.contains($0) }) {
            _ = await askForEdit(ofItem: ocId, offer: dbManager.unsentEdit(of: ocId)?.offer, in: dbManager)
        }
    }

    ///
    /// Have macOS offer the contents of an item, or end its edit if macOS says that it has none.
    ///
    /// - Parameter offer: The last one of the item, as recorded. A later one ends nothing.
    /// - Returns: Whether macOS said what became of the edit.
    ///
    func askForEdit(ofItem ocId: String, offer: String?, in dbManager: FilesDatabaseManager) async -> Bool {
        let identifier = NSFileProviderItemIdentifier(ocId)
        do {
            logger.info("Asking macOS for an edit that is not on the server.", [.item: identifier])
            try await requestContents(identifier)
            return true
        } catch CocoaError.ubiquitousFileUnavailable {
            logger.info("macOS has no contents of the item, so no edit is waiting.", [.item: identifier])
        } catch NSFileProviderError.noSuchItem {
            // It also says that of a new item that it can locate.
            guard await isGoneHere(identifier) else { return false }
            logger.info("macOS does not have the item anymore, so no edit is waiting.", [.item: identifier])
        } catch {
            logger.error("macOS does not offer an edit again.", [.item: identifier, .error: error])
            return false
        }
        do {
            // An edit kept for an import is asked about again.
            let isEnded = try dbManager.endEdit(ofItem: ocId, offer: offer, settlesRow: true, asMacOSLacksIt: true)
            return isEnded || !dbManager.isAwaitingImport
        } catch {
            logger.error("Could not end an edit that macOS does not have.", [.item: identifier, .error: error])
            return false
        }
    }

    private func isGoneHere(_ identifier: NSFileProviderItemIdentifier) async -> Bool {
        do {
            _ = try await locateItem(identifier)
            return false
        } catch {
            return (error as? NSFileProviderError)?.code == .noSuchItem
        }
    }

    ///
    /// Ask macOS for the contents of a file the server no longer has.
    ///
    /// A file in a trashed folder gets a new version, and until it is downloaded macOS keeps the earlier one without offering it. Reading the file brings that back, and macOS then sends the item again.
    ///
    /// - Throws: `ubiquitousFileUnavailable` when the file still has no contents after it was read and the server said that it does not have it.
    ///
    func requestContentsToCreateAgain(_ identifier: NSFileProviderItemIdentifier) async throws {
        do {
            try await requestContents(identifier)
        } catch CocoaError.ubiquitousFileUnavailable {
            let earlierRead = contentsReads.withLock { reads in
                defer { reads[identifier] = reads[identifier] ?? .running }
                return reads[identifier]
            }
            if earlierRead == .finished {
                throw CocoaError(.ubiquitousFileUnavailable)
            }
            if earlierRead == nil {
                Task { await readContentsNotOffered(identifier) }
            }
        }
    }

    private func readContentsNotOffered(_ identifier: NSFileProviderItemIdentifier) async {
        logger.info("Reading a file whose contents macOS does not offer.", [.item: identifier])
        await readContents(identifier)
        let isFinished = contentsReads.withLock { reads in
            guard reads[identifier] == .confirmedMissing else { return false }
            reads[identifier] = .finished
            return true
        }
        guard !isFinished else { return }
        logger.info("Reading a file did not tell whether its contents are on this Mac.", [.item: identifier])
        try? await Task.sleep(for: contentsReadRetryDelay)
        contentsReads.withLock { $0[identifier] = nil }
    }
}
