//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudCapabilitiesKit
import NextcloudFileProviderXPC
import NextcloudKit
import os

/// Runs one check at a time. All requests made during a run share the next one.
final class SharedCheck: Sendable {
    private struct State {
        var latest: Task<Void, Never>?
        var next: Task<Void, Never>?
        var requests = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// How many requests have joined a run. Tests wait for it.
    var requests: Int { state.withLock { $0.requests } }

    func run(_ check: @escaping @Sendable () async -> Void) async {
        let run = state.withLock { state in
            state.requests += 1
            if let next = state.next { return next }
            let previous = state.latest
            let task = Task {
                await previous?.value
                self.state.withLock { $0.next = nil }
                await check()
            }
            state.next = task
            state.latest = task
            return task
        }
        await run.value
    }
}

extension FileProviderExtension {
    func observeFailures() {
        failureLog.observe { [weak self] in
            guard let self else { return }
            app?.reportOpenFailuresChanged(forDomainIdentifier: domain.identifier.rawValue)
        }
    }

    public func getOpenFailures(completionHandler: (@Sendable (OpenFailureList?, (any Error)?) -> Void)?) {
        do {
            try completionHandler?(namingLocks(in: failureLog.list()), nil)
        } catch {
            logger.error("Cannot list the failures.", [.error: error])
            completionHandler?(nil, NSError(.databaseUnavailable))
        }
        // The app asks regularly. It hears of a change like of any other.
        Task { await repeatEditsTakenOutOfTrash() }
        Task { await settleQuestionsAboutDeletions() }
        Task { await forgetItemsDeletedHere() }
        Task { await completeKeptFolders() }
    }

    public func getItemsCounted(among itemIdentifiers: [String], completionHandler: (@Sendable ([String]?) -> Void)?) {
        do {
            guard let dbManager = usableDatabase else { throw NSError(.databaseUnavailable) }
            try completionHandler?(dbManager.itemsCounted(among: itemIdentifiers))
        } catch {
            logger.error("Cannot tell which items are not synced.", [.error: error])
            completionHandler?(nil)
        }
    }

    public func getReportFacts(completionHandler: (@Sendable (OpenFailureList?, String?) -> Void)?) {
        let failures = (try? failureLog.list()).map(namingLocks)
        let account = ncKitAccount
        Task { [log] in
            // The app reads the log files after this answer.
            await log.flushProblems()
            var version: String?
            if let account, let capabilities = await RetrievedCapabilitiesActor.shared.getCapabilities(for: account)?.capabilities {
                version = "\(capabilities.major).\(capabilities.minor).\(capabilities.patch)"
            }
            completionHandler?(failures, version)
        }
    }

    /// A change which waits while its file is locked is listed with the lock as the reason, as long as the stored lock holds.
    private func namingLocks(in list: OpenFailureList) -> OpenFailureList {
        guard let dbManager, let user = ncAccount?.id else { return list }
        var isChanged = false
        let failures = list.failures.map { failure in
            guard failure.kind == .temporary, failure.operation == .modify || failure.operation == .delete,
                  let item = dbManager.itemMetadata(ocId: failure.itemIdentifier),
                  item.lock, item.lockTimeOut.map({ $0 > Date() }) ?? true
            else { return failure }
            let kind: SyncFailureKind
            switch item.lockOwnerType.flatMap(NKLockType.init(rawValue:)) {
                // A person's own lock does not refuse their changes.
                case .user? where item.lockOwner == user: return failure
                case .user?: kind = .lockedByOthers
                case .app?, .token?: kind = .lockedByApp
                default: kind = .locked
            }
            isChanged = true
            return OpenFailure(
                itemIdentifier: failure.itemIdentifier, operation: failure.operation, kind: kind, name: failure.name, path: failure.path, date: failure.date
            )
        }
        guard isChanged else { return list }
        return OpenFailureList(
            failures: failures, totalCount: list.totalCount, hasReadRemoteChanges: list.hasReadRemoteChanges, isAwaitingImport: list.isAwaitingImport,
            hasKeptItems: list.hasKeptItems, isListingKeptItems: list.isListingKeptItems, missingKeptFiles: list.missingKeptFiles,
            hasUnreadableKeptFolders: list.hasUnreadableKeptFolders, itemCount: list.itemCount, unlistedWaitingForServer: list.unlistedWaitingForServer
        )
    }

    ///
    /// Forget the failures of new items the user deleted before they were uploaded, of items never downloaded which the server no longer has, and of items whose folder is gone.
    ///
    /// macOS does not tell when such an item is gone. It finds the item by its temporary identifier also after it was renamed, moved or put in the Trash, so only its own answer that there is no such item counts.
    ///
    func forgetItemsDeletedHere() async {
        await deletedItemsCheck.run { [failureLog, locateItem, requestContents, itemsLookedUp, runningOperations, dbManager, remote, logger] in
            await Self.forgetItemsDeletedHere(in: failureLog, dbManager: dbManager, locateItem: locateItem) { edit in runningOperations.isRunning(offer: edit.offer) }
            await self.askForEditsOfRestoredFolders()
            // It asks the server.
            if let dbManager, !self.blockSync {
                await Self.forgetItemsWithoutFolder(in: dbManager, remoteInterface: remote, logger: logger, requestContents: requestContents) { identifier in
                    itemsLookedUp.withLock { $0[identifier] = false }
                    do {
                        _ = try await locateItem(identifier)
                        itemsLookedUp.withLock { $0[identifier] = nil }
                        return nil
                    } catch {
                        let wasAsked = itemsLookedUp.withLock { $0.removeValue(forKey: identifier) } == true
                        return (error, wasAsked)
                    }
                }
            }
        }
    }

    /// Asked once more after an answer that does not tell, as while macOS still restores the folder.
    private func askForEditsOfRestoredFolders() async {
        guard let dbManager else { return }
        for edit in editsToAskFor.withLock({ edits in
            defer { edits = [] }
            return edits
        }) where dbManager.unsentEdit(of: edit.itemIdentifier) == edit {
            if await !askForEdit(ofItem: edit.itemIdentifier, offer: edit.offer, in: dbManager) {
                editsToAskFor.withLock { $0.append(edit) }
            }
        }
    }

    /// Only that macOS does not have the item ends an edit, and only the one it had when it was asked.
    private static func forgetItemsDeletedHere(
        in failureLog: FailureLog, dbManager: FilesDatabaseManager?, locateItem: @Sendable (NSFileProviderItemIdentifier) async throws -> URL,
        isBeingUploaded: @Sendable (UnsentEditRecord) -> Bool
    ) async {
        for record in failureLog.itemsDeletedWithoutNotice() {
            let edit = dbManager?.unsentEdit(of: record.itemIdentifier)
            guard edit.map(isBeingUploaded) != true else { continue }
            let isNeverDownloaded = record.kind == SyncFailureKind.neverDownloaded.rawValue
            do {
                _ = try await locateItem(.init(record.itemIdentifier))
            } catch {
                // macOS keeps trying to create an item it still knows from the engine in a folder that was deleted.
                let isDeletedWithFolder = isNeverDownloaded && (error as? CocoaError)?.code == .fileReadUnknown && dbManager?.hasFolder(of: record) == false
                guard (error as? NSFileProviderError)?.code == .noSuchItem || (isDeletedWithFolder && edit == nil) else { continue }
                if failureLog.forget(record, edit: edit), isNeverDownloaded {
                    dbManager?.deleteItemMetadata(ocId: record.itemIdentifier)
                }
            }
        }
        for edit in dbManager?.unsentEditsWithoutFailure() ?? [] where !isBeingUploaded(edit) {
            do {
                _ = try await locateItem(.init(edit.itemIdentifier))
            } catch NSFileProviderError.noSuchItem {
                _ = try? dbManager?.endEdit(ofItem: edit.itemIdentifier, offer: edit.offer, settlesRow: true, asMacOSLacksIt: true)
            } catch {}
        }
    }

    /// - Parameter failureToLocate: Nil if macOS has the item. Otherwise its error, and whether it asked this extension for the item.
    private static func forgetItemsWithoutFolder(
        in dbManager: FilesDatabaseManager, remoteInterface: any RemoteInterface, logger: FileProviderLogger,
        requestContents: @Sendable (NSFileProviderItemIdentifier) async throws -> Void,
        failureToLocate: @Sendable (NSFileProviderItemIdentifier) async -> (error: any Error, wasAsked: Bool)?
    ) async {
        for ocId in dbManager.itemsWithoutFolder() {
            let edit = dbManager.unsentEdit(of: ocId)
            guard let (error, wasAsked) = await failureToLocate(.init(ocId)) else { continue }
            // macOS passes on what this extension answered about the missing folder, and has no failure to write of its own here.
            let isAnswerOfExtension = wasAsked && (error as? CocoaError)?.code == .fileWriteUnknown
            var isGone = (error as? NSFileProviderError)?.code == .noSuchItem || (isAnswerOfExtension && edit == nil)
            if isAnswerOfExtension, edit != nil {
                // An edit only ends when macOS itself says that it does not have the item. This request does not reach the extension.
                do { try await requestContents(.init(ocId)) } catch { isGone = (error as? NSFileProviderError)?.code == .noSuchItem }
            }
            guard isGone else {
                logger.debug("macOS does not say whether it has an item whose folder is missing.", [.item: ocId, .error: error])
                continue
            }
            guard dbManager.forgetItemWithoutFolder(ocId, edit: edit) else { continue }
            logger.info("Forgot an item that was deleted with its folder.", [.item: ocId])
            discardChunkUploads(forItemIdentifiers: [ocId], usingRemoteInterface: remoteInterface, dbManager: dbManager, logger: logger)
        }
    }
}
