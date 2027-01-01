//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC

extension FilesDatabaseManager {
    ///
    /// Refuse a database which is missing or was written by a newer build. Both stay as they are until the user answers.
    ///
    /// - Returns: Whether there is a database file with contents.
    ///
    static func requireUsable(_ location: URL, realmLocation: URL, defaults: FileProviderDomainDefaults, isCustomDirectory: Bool) throws -> Bool {
        let attributes: [FileAttributeKey: Any]?

        do {
            attributes = try FileManager.default.attributesOfItem(atPath: location.path)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            attributes = nil
        } catch {
            // Not to be seen is not to be missing.
            throw OpenError.openFailed(location, underlying: error)
        }

        let hasFile = (attributes?[.size] as? Int ?? 0) > 0

        // Without a recorded place it was in the default one.
        let wasHere = defaults.databasePath.map { $0 == location.path } ?? !isCustomDirectory

        if !hasFile, !FileManager.default.fileExists(atPath: realmLocation.path), defaults.latestSeenDatabaseVersion != nil, wasHere {
            throw OpenError.unusable(DatabaseFault(kind: .missing, losses: nil, reason: nil))
        }

        if hasFile {
            let seen = max(defaults.latestSeenDatabaseVersion ?? 0, StoreVersionGuard.recordedVersion(at: location) ?? 0)

            if case .downgrade = StoreVersionGuard.decide(seen: seen) {
                throw OpenError.unusable(DatabaseFault(kind: .newerVersion, losses: nil, reason: nil))
            }
        }

        return hasFile
    }

    /// Repair a damaged database if that loses nothing, and otherwise say what it would lose.
    static func repairWithoutLoss(at location: URL, logger: FileProviderLogger) throws {
        do {
            let losses = try DatabaseRepair.salvage(location)

            guard losses.isEmpty else {
                try DatabaseRepair.discardWorkFiles(of: location)
                logger.fault("The metadata database is damaged. Waiting for the user before repairing it.", [.url: location.path])
                throw OpenError.unusable(DatabaseFault(kind: .damaged, losses: DatabaseLosses(losses), reason: nil))
            }

            try DatabaseRepair.install(at: location)
            logger.info("Repaired the metadata database without losing a row. The old file is kept.", [.url: location.path])
        } catch let error as OpenError {
            throw error
        } catch {
            // Keeps the new file if it was being installed; the next open ends that.
            try? DatabaseRepair.discardWorkFiles(of: location)
            logger.fault("Could not repair the metadata database.", [.url: location.path, .error: error])
            throw OpenError.openFailed(location, underlying: error)
        }
    }

    /// Carry out what the user answered about a database which cannot be used. It must not be open.
    ///
    /// - Parameter announced: What the user was told a repair loses. If it would lose more now, nothing is replaced and the new fault is thrown.
    /// - Throws: ``OpenError/problemGone`` if there is nothing to rebuild anymore.
    ///
    static func resolve(_ choice: DatabaseFaultChoice, announced: DatabaseRepair.Losses? = nil, databaseDirectory: URL?, fileProviderDomainIdentifier: NSFileProviderDomainIdentifier, log: any FileProviderLogging, defaults: UserDefaults = .standard) throws -> DatabaseRepair.Losses {
        let logger = FileProviderLogger(category: "FilesDatabaseManager", log: log)

        guard let location = MetadataDatabase.databaseLocation(in: databaseDirectory, for: fileProviderDomainIdentifier) else {
            throw OpenError.noDatabaseDirectory
        }

        var domainDefaults = FileProviderDomainDefaults(identifier: fileProviderDomainIdentifier, log: log, defaults: defaults)

        switch choice {
            case .repair:
                try DatabaseRepair.finishInstalling(at: location)
                let losses = try DatabaseRepair.salvage(location)

                if let announced, losses.exceeds(announced) {
                    try DatabaseRepair.discardWorkFiles(of: location)
                    throw OpenError.unusable(DatabaseFault(kind: .damaged, losses: DatabaseLosses(losses), reason: nil))
                }

                // Before the file is replaced, so that no end of the process can lose the report.
                let unseen = domainDefaults.unseenDatabaseLosses
                if !losses.isEmpty {
                    domainDefaults.unseenDatabaseLosses = unseen.map(losses.adding) ?? losses
                }

                // The marks of canceled deletions are among these.
                if losses.failures != 0 {
                    domainDefaults.mayHaveLostCancelledDeletions = true
                }

                do {
                    try DatabaseRepair.install(at: location)
                } catch {
                    // An installation which began is finished later, and loses it then.
                    if !DatabaseRepair.isInstalling(location) {
                        domainDefaults.unseenDatabaseLosses = unseen
                    }
                    throw error
                }

                domainDefaults.damagedDatabasePath = nil
                logger.info("Repaired the metadata database as the user chose. The old file is kept.", [.url: location.path])
                return losses
            case .rebuild:
                let realmLocation = location.deletingPathExtension().appendingPathExtension("realm")

                // Only what is still missing or too new is taken away.
                do {
                    _ = try requireUsable(location, realmLocation: realmLocation, defaults: domainDefaults, isCustomDirectory: databaseDirectory != nil)
                    throw OpenError.problemGone
                } catch OpenError.unusable {}

                domainDefaults.mayHaveLostCancelledDeletions = true
                try DatabaseRepair.setAside(location)
                domainDefaults.damagedDatabasePath = nil
                // A version makes the next file a replacement, and no place makes it not a missing one.
                domainDefaults.latestSeenDatabaseVersion = StoreVersion.current
                domainDefaults.databasePath = ""
                logger.info("Set the metadata database aside as the user chose.", [.url: location.path])
            case .tryAgain:
                break
            @unknown default:
                throw CocoaError(.featureUnsupported)
        }

        return DatabaseRepair.Losses()
    }
}
