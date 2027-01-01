//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import os

///
/// How far a write is synchronized to disk before it counts as done.
///
/// Local-only state such as pins, exclusion markers and upload bookkeeping cannot be rebuilt from the server, so writes default to ``full``. Bulk writes of server-derived rows opt into ``relaxed``, which only risks the last commits before a power loss, never corruption.
///
public enum WriteDurability: Sendable {
    /// `PRAGMA synchronous = FULL`: the commit is on disk when the write returns.
    case full
    /// `PRAGMA synchronous = NORMAL`: the commit survives a crash of the process, not necessarily a power loss.
    case relaxed

    var pragma: String {
        switch self {
            case .full: "PRAGMA synchronous = FULL"
            case .relaxed: "PRAGMA synchronous = NORMAL"
        }
    }
}

/// Whether SQLite found the file to be damaged. It never becomes healthy again.
final class DatabaseHealth: Sendable {
    private struct State {
        var isDamaged = false
        var handlers: [@Sendable () -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isDamaged: Bool { state.withLock { $0.isDamaged } }

    static func isDamage(_ error: any Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        return [ResultCode.SQLITE_CORRUPT, .SQLITE_NOTADB].contains(error.resultCode.primaryResultCode)
    }

    /// - Parameter handler: Called once, on the thread which found the damage, from inside a database access.
    func whenDamaged(_ handler: @escaping @Sendable () -> Void) {
        let isDamaged = state.withLock { state in
            if !state.isDamaged { state.handlers.append(handler) }
            return state.isDamaged
        }
        if isDamaged { handler() }
    }

    func note(_ error: any Error) {
        guard Self.isDamage(error) else { return }
        let handlers = state.withLock { state in
            defer { state = State(isDamaged: true) }
            return state.handlers
        }
        handlers.forEach { $0() }
    }
}

/// The database file of a domain: opens it, and runs the reads and writes.
struct MetadataDatabase: Sendable {
    /// Longest list bound into one `IN (...)` clause, well below SQLite's variable limit.
    static let inClauseChunkSize = 500

    /// The open database: a pool on the domain's file, or an in-memory queue when no directory is available.
    let writer: any DatabaseWriter

    /// Random identity of the open database file, minted on its first open. It is part of every sync anchor, so the anchors of a replaced file expire.
    let storeIdentity: String

    let logger: FileProviderLogger

    /// A damaged file is not written anymore.
    let health = DatabaseHealth()

    init(at url: URL, label: String, isReplacement: Bool, logger: FileProviderLogger) throws {
        self.logger = logger
        (writer, storeIdentity) = try Self.openDatabase(at: url, label: label, isReplacement: isReplacement, logger: logger)
    }

    // MARK: - Opening

    /// - Parameter customDirectory: Where the file is instead of the default directory.
    static func databaseLocation(in customDirectory: URL?, for domain: NSFileProviderDomainIdentifier) -> URL? {
        (customDirectory ?? FileManager.default.fileProviderDomainSupportDirectory(for: domain))?
            .appendingPathComponent(domain.rawValue)
            .appendingPathExtension(DatabaseSchema.fileExtension)
    }

    static func configuration(label: String) -> Configuration {
        var configuration = Configuration()
        configuration.label = "FilesDatabaseManager.\(label)"
        configuration.busyMode = .timeout(5)
        configuration.maximumReaderCount = 8
        return configuration
    }

    /// Open the file, check it and migrate its schema. A file which fails is left as it is.
    private static func openDatabase(at url: URL, label: String, isReplacement: Bool, logger: FileProviderLogger) throws -> (writer: any DatabaseWriter, storeIdentity: String) {
        do {
            let isChecked = try checkUntouched(url, label: label)
            let pool = try DatabasePool(path: url.path, configuration: configuration(label: label))

            do {
                if !isChecked {
                    try pool.read(requireIntegrity)
                }

                try DatabaseSchema.migrator.migrate(pool)
                let storeIdentity = try pool.write { db in
                    try db.execute(sql: "PRAGMA user_version = \(StoreVersion.current)")
                    return try StoreIdentityRecord.ensure(in: db, isReplacement: isReplacement)
                }
                return (pool, storeIdentity)
            } catch {
                try? pool.close()
                throw error
            }
        } catch {
            logger.fault("Could not open the metadata database.", [.url: url.path, .error: error])
            throw FilesDatabaseManager.OpenError.openFailed(url, underlying: error)
        }
    }

    /// Check the file on a connection which cannot write. Closing any other moves the journal into the file, which must not happen to a damaged one before the user answers.
    ///
    /// - Returns: `false` if it could not be checked this way, as a new database or one without its journal files.
    private static func checkUntouched(_ url: URL, label: String) throws -> Bool {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 0 else {
            return false
        }

        var configuration = configuration(label: label)
        configuration.readonly = true

        do {
            let queue = try DatabaseQueue(path: url.path, configuration: configuration)
            defer { try? queue.close() }
            try queue.read(requireIntegrity)
            return true
        } catch where DatabaseHealth.isDamage(error) {
            throw error
        } catch {
            return false
        }
    }

    private static func requireIntegrity(_ db: Database) throws {
        let report = try String.fetchAll(db, sql: "PRAGMA integrity_check")

        guard report == ["ok"] else {
            throw DatabaseError(resultCode: .SQLITE_CORRUPT, message: report.first)
        }
    }

    // MARK: - Access

    /// Run a read, noting damage it finds.
    func reading<T>(_ body: (Database) throws -> T) throws -> T {
        do {
            return try writer.read(body)
        } catch {
            health.note(error)
            throw error
        }
    }

    /// Run a read; a failure is logged with `failure` and yields `nil`.
    func read<T>(_ failure: LogText, _ details: [FileProviderLogDetailKey: (any Sendable)?] = [:], _ body: (Database) throws -> T) -> T? {
        do {
            return try reading(body)
        } catch {
            var details = details
            details[.error] = error
            logger.error(failure, details)
            return nil
        }
    }

    /// Run a write in one transaction with the given durability; a failure is logged with `failure` and yields `nil`.
    func write<T>(_ failure: LogText, _ details: [FileProviderLogDetailKey: (any Sendable)?] = [:], durability: WriteDurability = .full, _ body: (Database) throws -> T) -> T? {
        do {
            return try write(durability: durability, body)
        } catch {
            var details = details
            details[.error] = error
            logger.error(failure, details)
            return nil
        }
    }

    /// Run a write in one transaction with the given durability, rethrowing a failure.
    ///
    /// The synchronization level is a property of the connection and cannot change inside a transaction, so it is set on the writer right before the transaction opens.
    ///
    func write<T>(durability: WriteDurability, _ body: (Database) throws -> T) throws -> T {
        try writer.writeWithoutTransaction { db in
            try writeTransaction(in: db, durability: durability, body)
        }
    }

    func writeTransaction<T>(in db: Database, durability: WriteDurability, _ body: (Database) throws -> T) throws -> T {
        guard !health.isDamaged else { throw DatabaseError(resultCode: .SQLITE_CORRUPT) }

        do {
            try db.execute(sql: durability.pragma)

            var result: T?
            try db.inTransaction {
                result = try body(db)
                return .commit
            }

            return result!
        } catch {
            health.note(error)
            throw error
        }
    }

    /// Checkpoint the write-ahead log so the file is complete on disk before the process goes away.
    func checkpointForShutdown() {
        guard !health.isDamaged else { return }

        do {
            try writer.writeWithoutTransaction { db in
                try db.checkpoint(.passive)
            }
        } catch {
            logger.error("Could not checkpoint the metadata database.", [.error: error])
        }
    }
}
