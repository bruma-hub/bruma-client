//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import os

/// What the import of the items on disk needs from macOS.
struct ItemImport: Sendable {
    /// Another one means that macOS lost what it knew about the items, and offers all of them again. It stays the same as long as an instance of the extension lives.
    let backingStore: Data?
    /// macOS ends this instance while it handles this.
    let request: @Sendable () async throws -> Void
    var retryDelay = Duration.seconds(60)
    var requests = ImportRequests()
}

/// What was asked of macOS by any instance of the extension which shares this.
final class ImportRequests: Sendable {
    static let ofProcess = ImportRequests()

    /// By the identity of the database.
    private struct State {
        var sent = Set<String>()
        /// The ones whose request has no answer yet.
        var running = Set<String>()
        /// Refused a moment ago, so it is not asked again on its own yet.
        var cooling = Set<String>()
        var questionsWhileRunning = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Returns: `false` if a request was sent and neither refused nor ended by an import. A new process may send one again.
    func claim(_ database: String, isAutomatic: Bool) -> Bool {
        state.withLock { state in
            guard !(isAutomatic && state.cooling.contains(database)), state.sent.insert(database).inserted else { return false }
            state.running.insert(database)
            return true
        }
    }

    func answered(_ database: String) {
        state.withLock { _ = $0.running.remove(database) }
    }

    /// The user may ask at once.
    func refused(_ database: String) {
        state.withLock {
            $0.running.remove(database)
            $0.sent.remove(database)
            $0.cooling.insert(database)
        }
    }

    func endCooling(_ database: String) {
        state.withLock { _ = $0.cooling.remove(database) }
    }

    /// Gives up a claim for which nothing was sent.
    func release(_ database: String) {
        state.withLock {
            $0.running.remove(database)
            $0.sent.remove(database)
        }
    }

    func importEnded(_ database: String) {
        state.withLock { _ = $0.sent.remove(database) }
    }

    func isRunning(_ database: String) -> Bool {
        state.withLock { state in
            let isRunning = state.running.contains(database)
            if isRunning { state.questionsWhileRunning += 1 }
            return isRunning
        }
    }

    /// How often the end of an import found a request still running. Tests wait for it.
    var questionsWhileRunning: Int { state.withLock { $0.questionsWhileRunning } }
}

extension FileProviderExtension {
    ///
    /// With a replaced database macOS must offer everything again, because it lists only the working set by itself.
    ///
    /// A second request makes macOS drop what it knows a second time, and the backing store of the first can still be recorded then. So an accepted request is not repeated, by any process. Until it is accepted nothing tells that it arrived, so every process repeats it, but only once each: macOS starts another instance while it still drops what it knew.
    ///
    @discardableResult
    func requestImportIfNeeded(beforeClaim: (@Sendable () async -> Void)? = nil) -> Task<Void, Never>? {
        guard let database = dbManager else { return nil }
        let settings = config
        let accepted = acceptedImportRequest(of: database, backingStore: database.recordedBackingStore)
        let isNeeded = { @Sendable [itemImport] in database.needsImport(into: itemImport.backingStore) && settings.acceptedImportRequest != accepted }
        return Task { [weak self, itemImport, logger] in
            while self?.isActive == true, self?.dbManager === database, isNeeded() {
                await beforeClaim?()
                guard itemImport.requests.claim(database.storeIdentity, isAutomatic: true) else {
                    try? await Task.sleep(for: itemImport.retryDelay)
                    continue
                }
                // The user's request can have been refused since the check above, which restores what it had set.
                guard isNeeded() else {
                    itemImport.requests.release(database.storeIdentity)
                    continue
                }

                do {
                    logger.info("Asking macOS to offer all items again, because the database was replaced.")
                    FilesDatabaseManager.backingStoreLog.notice("Asking macOS to offer all items again, on its own.")
                    try await itemImport.request()
                    FilesDatabaseManager.backingStoreLog.notice("macOS accepted the request.")
                    settings.acceptedImportRequest = accepted
                    itemImport.requests.answered(database.storeIdentity)
                    return
                } catch {
                    logger.error("macOS does not offer the items again.", [.error: error])
                    FilesDatabaseManager.backingStoreLog.notice("macOS refused the request: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public), \(error.localizedDescription, privacy: .private)")
                    itemImport.requests.refused(database.storeIdentity)
                    // Repeated late: a request can fail because it arrived and ended this instance.
                    try? await Task.sleep(for: itemImport.retryDelay)
                    itemImport.requests.endCooling(database.storeIdentity)
                }
            }
        }
    }

    /// The user asks for what did not happen. Only while items are awaited, and not while an earlier request can still be carried out, see ``ImportRequests/claim(_:isAutomatic:)``. A new process may send also what an earlier one had accepted.
    public func offerItemsAgain(completionHandler: (@Sendable ((any Error)?) -> Void)?) {
        offerItemsAgain(beforeClaim: nil, completionHandler: completionHandler)
    }

    func offerItemsAgain(beforeClaim: (@Sendable () async -> Void)?, completionHandler: (@Sendable ((any Error)?) -> Void)?) {
        Task {
            guard let database = usableDatabase else {
                completionHandler?(NSError(.databaseUnavailable))
                return
            }
            let backingStore = database.recordedBackingStore
            guard database.isAwaitingImport else {
                completionHandler?(nil)
                return
            }
            await beforeClaim?()
            guard itemImport.requests.claim(database.storeIdentity, isAutomatic: false) else {
                completionHandler?(nil)
                return
            }
            var previous: StoreIdentityRecord.RemoteChanges?
            do {
                previous = try database.awaitImport(onlyIfAwaited: true)
                // The import can have ended since the check above.
                guard previous != nil else {
                    itemImport.requests.release(database.storeIdentity)
                    completionHandler?(nil)
                    return
                }
                FilesDatabaseManager.backingStoreLog.notice("Asking macOS to offer all items again, on the user's wish.")
                try await itemImport.request()
                FilesDatabaseManager.backingStoreLog.notice("macOS accepted the request.")
                config.acceptedImportRequest = acceptedImportRequest(of: database, backingStore: backingStore)
                itemImport.requests.answered(database.storeIdentity)
                completionHandler?(nil)
            } catch {
                logger.error("macOS does not offer the items again.", [.error: error])
                FilesDatabaseManager.backingStoreLog.notice("macOS refused the request: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public), \(error.localizedDescription, privacy: .private)")
                // Also an import which is pending must be as it was, so that its end counts.
                if let previous {
                    database.restoreRemoteChanges(previous, backingStore: backingStore)
                }
                itemImport.requests.refused(database.storeIdentity)
                itemImport.requests.endCooling(database.storeIdentity)
                completionHandler?(error is NSFileProviderError ? error : NSError(.databaseUnavailable))
            }
        }
    }

    private func acceptedImportRequest(of database: FilesDatabaseManager, backingStore: Data?) -> Data {
        Data(database.storeIdentity.utf8) + (backingStore ?? Data())
    }

    ///
    /// macOS repeats this until the completion handler is called, also in another process.
    ///
    /// It does not say which import finished. While the backing store a request brings is not recorded, the end can be that of an earlier import: it is answered and ends nothing, so that a canceled upload is never released by it.
    ///
    public func importDidFinish(completionHandler: @escaping () -> Void) {
        nonisolated(unsafe) let completionHandler = completionHandler
        logger.info("macOS offered all items.")
        Task {
            /// The backing store when this arrived during a request, which decides whose end it is.
            var heldFor: Data??
            while isActive {
                if (try? await awaitAccount()) != nil, let dbManager {
                    if itemImport.requests.isRunning(dbManager.storeIdentity) {
                        heldFor = heldFor ?? .some(dbManager.recordedBackingStore)
                    } else {
                        let state = dbManager.remoteChanges
                        FilesDatabaseManager.backingStoreLog.notice("macOS says the import finished, items \(state.map { "\($0)" } ?? "unknown", privacy: .public).")
                        if state == .replaced {
                            return completionHandler()
                        }
                        if let heldFor, heldFor != dbManager.recordedBackingStore {
                            return completionHandler()
                        }
                        await keepCancelledUploadsMacOSStillHas(in: dbManager)
                        if dbManager.finishImport() {
                            itemImport.requests.importEnded(dbManager.storeIdentity)
                            config.mayHaveLostCancelledDeletions = false
                            // Only a search from now on compares everything macOS has.
                            signalEnumerator { _ in }
                            Task { await self.requestEditsLeftWaiting() }
                            return completionHandler()
                        }
                    }
                }
                try? await Task.sleep(for: itemImport.retryDelay)
            }
        }
    }

    /// An import gives every item another identifier. What macOS still has under the old one was not imported, so its cancellation must stay.
    private func keepCancelledUploadsMacOSStillHas(in database: FilesDatabaseManager) async {
        for identifier in (try? database.cancelledUploadsBeforeImport()) ?? [] {
            do {
                _ = try await locateItem(.init(identifier))
            } catch NSFileProviderError.noSuchItem {
                continue
            } catch {}
            do {
                try database.keepCancelledUpload(identifier)
            } catch {
                logger.error("Could not keep a cancelled upload.", [.item: identifier, .error: error])
            }
        }
    }
}
