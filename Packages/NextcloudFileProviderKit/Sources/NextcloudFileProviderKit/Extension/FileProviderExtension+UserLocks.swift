//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudCapabilitiesKit
import NextcloudKit

extension FileProviderExtension {
    /// Keep the record of what the server can do, each time that is read from it.
    func followServerFeatures() {
        guard let account = ncAccount, let dbManager = usableDatabase else { return }

        let note: @Sendable (Capabilities) -> Void = { [weak self, weak dbManager] capabilities in
            if dbManager?.noteServerFeatures(capabilities) == true {
                self?.notifyChange()
            }
        }

        Task { [remote] in
            await RetrievedCapabilitiesActor.shared.whenRead(forAccount: account.ncKitAccount, note)
            // Capabilities read before now are not read again for a while.
            if let capabilities = await remote.currentCapabilities(account: account).capabilities {
                note(capabilities)
            }
        }
    }

    /// "Lock File" and "Unlock File" in Finder.
    func performLockAction(
        locking: Bool, onItemsWithIdentifiers identifiers: [NSFileProviderItemIdentifier],
        completionHandler: @Sendable @escaping ((any Error)?) -> Void
    ) -> Progress {
        guard !blockSync else {
            completionHandler(CommandRefusal.unreachable)
            return Progress()
        }

        guard let account = ncAccount else {
            completionHandler(unavailableError)
            return Progress()
        }

        guard let dbManager = usableDatabase,
              let identifier = identifiers.first,
              let item = dbManager.itemMetadataForRemoteAction(identifier), !item.directory
        else {
            completionHandler(ErrorPolicy.error(for: .menuCommand))
            return Progress()
        }

        Task {
            await dbManager.lockRequestTurns.begin(item.ocId)
            defer { dbManager.lockRequestTurns.end(item.ocId) }
            completionHandler(await setUserLock(locking, on: item.ocId, account: account, dbManager: dbManager))
        }

        return Progress()
    }

    /// The menu can be older than the server's state, so the lock is read first. A lock of somebody else, or of a program, stays.
    private func setUserLock(_ locking: Bool, on ocId: String, account: Account, dbManager: FilesDatabaseManager) async -> (any Error)? {
        guard let document = dbManager.itemMetadataForRemoteAction(.init(ocId)) else {
            return ErrorPolicy.error(for: .menuCommand)
        }

        let path = document.remotePath()
        let listed: SendableItemMetadata

        switch await remote.uploadDestination(at: path, account: account, taskHandler: { _ in }) {
            case let .failure(error):
                return CommandRefusal.of(error)
            case let .success(destination):
                guard let found = destination?.metadata, found.ocId == ocId else {
                    return ErrorPolicy.error(for: .menuCommand)
                }
                listed = found
        }

        let isLocked = listed.lock && listed.lockTimeOut.map { $0 > Date() } ?? true

        do {
            // Whether there is nothing to ask of the server.
            if isLocked ? locking || !listed.isUserLocked(by: account.id) : !locking {
                try dbManager.replaceLock(of: ocId, with: listed)
                notifyChange()
                // Without a lock, or with the person's own, the file is as asked for.
                guard isLocked, !listed.isUserLocked(by: account.id) else { return nil }

                return listed.lockOwner == account.id ? CommandRefusal.lockedByApp : CommandRefusal.locked(by: listed.lockOwnerDisplayName)
            }

            if locking {
                dbManager.ownLocks.willLock(ocId, version: listed.etag)
            }

            let lock = try await remote.lockUnlockFile(
                serverUrlFileName: path, type: .user, shouldLock: locking, account: account, options: .init(), taskHandler: { _ in }
            )

            if !locking {
                try dbManager.clearLock(rawServerUrl: document.serverUrl, rawFileName: document.fileName)
            } else {
                let locked = try? await remote.uploadDestination(at: path, account: account, taskHandler: { _ in }).get()?.metadata
                if let lock {
                    try dbManager.applyLock(lock, rawServerUrl: document.serverUrl, rawFileName: document.fileName, lockedItem: locked)
                } else if let locked {
                    try dbManager.replaceLock(of: ocId, with: locked)
                }
            }
        } catch let error as NKError {
            // The server answers 412 to an unlock of a file without a lock.
            guard !locking, error.isPreconditionFailedError else {
                dbManager.ownLocks.forget(ocId)
                return CommandRefusal.of(error)
            }
            do {
                try dbManager.clearLock(rawServerUrl: document.serverUrl, rawFileName: document.fileName)
            } catch {
                return ErrorPolicy.error(for: .database)
            }
        } catch {
            return ErrorPolicy.error(for: .database)
        }

        notifyChange()
        return nil
    }
}
