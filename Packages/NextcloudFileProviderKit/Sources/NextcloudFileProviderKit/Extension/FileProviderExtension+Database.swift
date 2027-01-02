//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import os

///
/// What happens while the database of the domain cannot be used.
///
/// Without a database every request is refused before it reaches the server, and macOS keeps what changed on this Mac.
///
extension FileProviderExtension {
    /// The database, unless it was found damaged.
    var usableDatabase: FilesDatabaseManager? {
        dbManager.flatMap { $0.database.health.isDamaged ? nil : $0 }
    }

    /// Before a request can be turned away, because the offered contents can have been changed on this Mac.
    func forgetSyncedContents(ofOffered identifier: NSFileProviderItemIdentifier) {
        let databaseURL = dbManager?.databaseURL ?? MetadataDatabase.databaseLocation(in: databaseDirectory, for: domain.identifier)
        do {
            try FilesDatabaseManager.forgetSyncedContents(ofItem: identifier.rawValue, besideDatabaseAt: databaseURL)
        } catch {
            logger.error("Could not forget the contents this Mac had of an item.", [.item: identifier, .error: error])
        }
    }

    /// The answer to a request which cannot be served. Missing sync information is nothing to sign in for.
    var unavailableError: NSFileProviderError {
        let isDatabase = databaseFault.withLock { $0 != nil } || databaseChecks.withLock { $0 > 0 } || dbManager?.database.health.isDamaged == true
        return isDatabase ? ErrorPolicy.withoutDatabase : NSFileProviderError(.notAuthenticated)
    }

    /// Open the database, or keep why it cannot be used. Only one which cannot be opened is tried again without an answer.
    func openDatabase(for account: Account) throws -> FilesDatabaseManager {
        if let fault = databaseFault.withLock({ $0 }), fault.kind != .cannotOpen {
            throw FilesDatabaseManager.OpenError.unusable(fault)
        }

        // The check and a repair can take long.
        databaseChecks.withLock { $0 += 1 }
        defer { databaseChecks.withLock { $0 -= 1 } }

        do {
            let database = try FilesDatabaseManager(
                account: account,
                databaseDirectory: databaseDirectory,
                fileProviderDomainIdentifier: domain.identifier,
                log: log
            )
            setDatabaseFault(nil)
            // The hold can have come while there was no database.
            if serverHold == .terms { withdrawPermissionQuestions(in: database) }
            database.database.health.whenDamaged { [weak self, weak database] in
                // At once: the rest waits for what is being set up.
                self?.runningOperations.closeAll()
                Task { [weak self, weak database] in
                    await self?.onSetupChain { [weak self, weak database] in
                        if let database { self?.stopUsingDamaged(database) }
                    }
                }
            }
            return database
        } catch {
            setDatabaseFault(DatabaseFault.of(error))
            throw error
        }
    }

    private func setDatabaseFault(_ fault: DatabaseFault?) {
        let isNews = databaseFault.withLock { current in
            defer { current = fault }
            return current?.kind != fault?.kind || current?.reason != fault?.reason
        }

        if isNews {
            app?.reportOpenFailuresChanged(forDomainIdentifier: domain.identifier.rawValue)
        }
    }

    public func getDatabaseFault(completionHandler: (@Sendable (DatabaseFault?) -> Void)?) {
        waitForRestoration()
        completionHandler?(databaseFault.withLock { $0 })
    }

    private var domainDefaults: FileProviderDomainDefaults {
        FileProviderDomainDefaults(identifier: domain.identifier, log: log)
    }

    public func getDatabaseLosses(completionHandler: (@Sendable (DatabaseLosses?) -> Void)?) {
        completionHandler?(domainDefaults.unseenDatabaseLosses.map { DatabaseLosses($0) })
    }

    public func acknowledgeDatabaseLosses(_ losses: DatabaseLosses, completionHandler: (@Sendable () -> Void)?) {
        let shown = DatabaseRepair.Losses(losses)
        let domainDefaults = domainDefaults

        // A repair since then lost more, which is still to be shown.
        if domainDefaults.unseenDatabaseLosses == shown {
            domainDefaults.unseenDatabaseLosses = nil
        }

        completionHandler?()
    }

    public func answerDatabaseFault(
        _ kind: DatabaseFaultKind, choice: DatabaseFaultChoice, completionHandler: (@Sendable (DatabaseLosses?, (any Error)?) -> Void)?
    ) {
        Task {
            await onSetupChain { [weak self] in
                guard let self else {
                    completionHandler?(nil, NSError(.databaseUnavailable))
                    return
                }

                guard let fault = databaseFault.withLock({ $0 }), fault.kind == kind, DatabaseFault.accepts(choice, for: kind) else {
                    completionHandler?(nil, nil)
                    return
                }

                let losses: DatabaseRepair.Losses
                databaseChecks.withLock { $0 += 1 }
                defer { databaseChecks.withLock { $0 -= 1 } }

                do {
                    losses = try FilesDatabaseManager.resolve(choice, announced: fault.losses.map(DatabaseRepair.Losses.init), databaseDirectory: databaseDirectory, fileProviderDomainIdentifier: domain.identifier, log: log)
                } catch let FilesDatabaseManager.OpenError.unusable(changed) {
                    setDatabaseFault(changed)
                    completionHandler?(nil, nil)
                    return
                } catch FilesDatabaseManager.OpenError.problemGone {
                    setDatabaseFault(nil)
                    try? reopenDatabase()
                    completionHandler?(nil, nil)
                    return
                } catch {
                    logger.error("Could not carry out the answer about the database.", [.error: error])
                    completionHandler?(nil, NSError(.databaseUnavailable))
                    return
                }

                databaseFault.withLock { $0 = nil }

                do {
                    try reopenDatabase()
                } catch {
                    // The answer was carried out, so what it lost is told. The app asks again about what is wrong now.
                    logger.error("Could not use the database after the answer.", [.error: error])
                }

                completionHandler?(DatabaseLosses(losses), nil)
                // Also for an app which did not get this reply.
                app?.reportOpenFailuresChanged(forDomainIdentifier: domain.identifier.rawValue)
            }
        }
    }
}
