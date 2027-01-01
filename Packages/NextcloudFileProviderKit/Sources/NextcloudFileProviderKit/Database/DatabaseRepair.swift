//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
import NextcloudFileProviderXPC

///
/// Replaces a database which cannot be used, always after copying the old files beside it. Those copies stay until the app deletes the support directory of the account.
///
enum DatabaseRepair {
    /// Rows which cannot be read, `-1` if there is no telling.
    struct Losses: Equatable, Sendable {
        var items = 0
        var exclusions = 0
        var uploads = 0
        var failures = 0

        var isEmpty: Bool { self == Losses() }

        private var counts: [Int] { [items, exclusions, uploads, failures] }

        /// Whether something is lost here which was not announced.
        func exceeds(_ announced: Losses) -> Bool {
            zip(counts, announced.counts).contains { now, then in then >= 0 && (now < 0 || now > then) }
        }

        /// The sum with what an earlier repair lost and the app has not shown yet.
        func adding(_ earlier: Losses) -> Losses {
            func sum(_ a: Int, _ b: Int) -> Int { a < 0 || b < 0 ? -1 : a + b }
            return Losses(items: sum(items, earlier.items), exclusions: sum(exclusions, earlier.exclusions), uploads: sum(uploads, earlier.uploads), failures: sum(failures, earlier.failures))
        }

        fileprivate mutating func add(_ lost: Int?, of table: String) {
            let path: WritableKeyPath<Losses, Int>
            switch table {
                case ItemMetadataRecord.databaseTableName: path = \.items
                case ExcludedFromSyncItemRecord.databaseTableName: path = \.exclusions
                case RemoteFileChunkRecord.databaseTableName, PendingChunkUploadCleanupRecord.databaseTableName,
                     PendingCreateUploadRecord.databaseTableName, UnsentEditRecord.databaseTableName: path = \.uploads
                case OpenFailureRecord.databaseTableName, PendingDecisionRecord.databaseTableName, VersionQuestionRecord.databaseTableName: path = \.failures
                // Delivery lists and the identity of the file are made anew.
                default: return
            }
            guard lost != 0 else { return }
            self[keyPath: path] = lost.map { self[keyPath: path] < 0 ? -1 : self[keyPath: path] + $0 } ?? -1
        }
    }

    /// The new file does not pass SQLite's integrity check.
    struct VerificationFailed: Error {}

    /// Between the file name and the date of an old file which is kept.
    static let keptInfix = ".kept-"
    private static let repairedSuffix = ".repaired"
    private static let sourceSuffix = ".repair-source"
    private static let replacingSuffix = ".replacing"

    private static let complaintLimit = 100000
    private static let failedReadLimit = 20000
    private static let unindexedRowMargin: Int64 = 10000

    private static let deliveryTables = [ChangeDeliverySessionRecord.databaseTableName, ChangeDeliveryItemRecord.databaseTableName]

    // MARK: - Reading what is left

    /// Write every row which can be read into a new file beside the database, which is only read.
    static func salvage(_ url: URL) throws -> Losses {
        let source = url.path + sourceSuffix
        let repaired = url.path + repairedSuffix
        // A new file which is only half written must not be taken for one to install.
        try remove(url.path + replacingSuffix, suffixes: [""])
        try discardWorkFiles(of: url)
        defer {
            for path in [source, source + "-wal", source + "-shm"] {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        for suffix in ["", "-wal"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            try FileManager.default.copyItem(atPath: url.path + suffix, toPath: source + suffix)
        }

        let reader = try? DatabaseQueue(path: source, configuration: MetadataDatabase.configuration(label: "DatabaseRepair"))
        defer { try? reader?.close() }
        let applied = reader.flatMap { try? $0.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations") } } ?? []

        let target = try DatabaseQueue(path: repaired)
        let migrator = DatabaseSchema.migrator
        // Rows are copied into the schema they have, and migrated like any others.
        if let latest = migrator.migrations.last(where: applied.contains) {
            try migrator.migrate(target, upTo: latest)
        } else {
            try migrator.migrate(target)
        }

        var losses = Losses()
        var lostKeptFolders = false
        try target.write { db in
            for table in DatabaseSchema.tableNames where try db.tableExists(table) {
                let (rows, readLosses) = contents(of: table, in: reader, file: URL(fileURLWithPath: source))
                var lost = readLosses
                // Copying the items records their pins again, without the state the saved records have.
                if table == FilesDatabaseManager.unlistedKeptFolderTable {
                    try db.execute(sql: "DELETE FROM \"\(table)\"")
                }
                for row in rows {
                    do {
                        try insert(row, into: table, in: db)
                    } catch let error as DatabaseError where error.resultCode.primaryResultCode == .SQLITE_CONSTRAINT {
                        lost = lost.map { $0 + 1 }
                    }
                }
                losses.add(lost, of: table)
                if table == FilesDatabaseManager.unlistedKeptFolderTable, lost != 0 {
                    lostKeptFolders = true
                }
            }
            if !losses.isEmpty {
                // Without an identity the next open mints one, and has macOS offer all items again.
                for table in deliveryTables + [StoreIdentityRecord.databaseTableName] where try db.tableExists(table) {
                    try db.execute(sql: "DELETE FROM \"\(table)\"")
                }
            }
        }
        try migrator.migrate(target)
        let report = try target.write { db in
            // Which folders were not listed to the end is lost with these records, so every pinned one is listed again.
            if lostKeptFolders {
                try db.execute(sql: "INSERT OR IGNORE INTO unlistedKeptFolder (ocId) SELECT ocId FROM itemMetadata WHERE keepDownloaded AND directory AND NOT deleted")
            }
            try db.execute(sql: "PRAGMA user_version = \(StoreVersion.current)")
            return try String.fetchAll(db, sql: "PRAGMA integrity_check")
        }
        try target.close()
        guard report == ["ok"] else { throw VerificationFailed() }
        return losses
    }

    /// The readable rows of a table, and how many others it has, `nil` if there is no telling.
    private static func contents(of table: String, in reader: DatabaseQueue?, file: URL) -> (rows: [Row], lost: Int?) {
        guard let reader else { return ([], nil) }
        return reader.inDatabase { db in
            var rows = [Int64: Row]()
            var others = [Row]()
            let hasRowID = table != ChangeDeliveryItemRecord.databaseTableName
            let select = hasRowID ? "SELECT rowid AS salvageRowID, * FROM \"\(table)\" NOT INDEXED" : "SELECT * FROM \"\(table)\""

            func fetch(_ clause: String, _ arguments: StatementArguments = StatementArguments()) -> Bool {
                do {
                    let cursor = try Row.fetchCursor(db, sql: "\(select) \(clause)", arguments: arguments)
                    while let row = try cursor.next() {
                        if hasRowID {
                            rows[row["salvageRowID"]] = row.copy()
                        } else {
                            others.append(row.copy())
                        }
                    }
                    return true
                } catch {
                    return false
                }
            }

            let isComplete = fetch("")
            guard hasRowID else { return (others, isComplete && isTreeSound(of: table, db, file: file) ? 0 : nil) }

            // An index is a second record of which rows there are.
            let indexes = (try? String.fetchAll(db, sql: "SELECT name FROM pragma_index_list(?) WHERE partial = 0", arguments: [table])) ?? []
            func largest(_ expression: String) -> Int64? {
                indexes.compactMap { try? Int64.fetchOne(db, sql: "SELECT \(expression) FROM \"\(table)\" INDEXED BY \"\($0)\"") }.max()
            }

            if !isComplete {
                // Halve around the pages which cannot be read.
                let upper = max(rows.keys.max() ?? 0, largest("MAX(rowid)") ?? 0) + unindexedRowMargin
                var ranges: [(Int64, Int64)] = [(1, upper)]
                var failedReads = 0
                while failedReads < failedReadLimit, let (low, high) = ranges.popLast() {
                    if fetch("WHERE rowid BETWEEN ? AND ?", [low, high]) { continue }
                    failedReads += 1
                    guard low < high else { continue }
                    let middle = low + (high - low) / 2
                    ranges.append((middle + 1, high))
                    ranges.append((low, middle))
                }
            }

            let found = rows.sorted { $0.key < $1.key }.map(\.value)
            // Not `COUNT(*)`, which SQLite answers from an index of its own choice.
            guard let expected = largest("COUNT(rowid)").map(Int.init) else {
                return (found, isComplete && isTreeSound(of: table, db, file: file) ? 0 : nil)
            }
            if expected > found.count { return (found, expected - found.count) }
            return (found, isComplete || expected == found.count ? 0 : nil)
        }
    }

    ///
    /// Whether SQLite's own check finds nothing wrong with the tree of a table. Only asked when no index says how many rows there are, because a damaged page can read without an error and lack rows.
    ///
    /// Every complaint which is not clearly about something else counts against it.
    ///
    private static func isTreeSound(of table: String, _ db: Database, file: URL) -> Bool {
        guard let root = try? Int.fetchOne(db, sql: "SELECT rootpage FROM sqlite_schema WHERE type = 'table' AND name = ?", arguments: [table]),
              let pageSize = try? Int.fetchOne(db, sql: "PRAGMA page_size"),
              let bytes = try? Data(contentsOf: file, options: .mappedIfSafe)
        else {
            return false
        }

        var complaints = [String]()

        do {
            let cursor = try String.fetchCursor(db, sql: "PRAGMA integrity_check(\(complaintLimit))")

            while let lines = try cursor.next() {
                complaints += lines.split(separator: "\n").map(String.init)
            }
        } catch {
            // It reports the trees before the damage stops it.
        }

        guard !complaints.isEmpty, complaints.count < complaintLimit else {
            return false
        }

        return complaints.allSatisfy { complaint in
            if complaint == "ok" || complaint.hasPrefix("*** in database") || complaint.contains(" in index ") || complaint.contains(" from index ") {
                return true
            }

            let words = complaint.split(separator: " ")

            if words.count > 2, words[0] == "Tree", let tree = Int(words[1]) {
                return tree != root
            }

            // A page nothing leads to, which must not be one of a table.
            if complaint.hasSuffix(": never used"), words.count > 1, let page = Int(words[1].dropLast()), page > 1, page * pageSize <= bytes.count {
                return ![0x05, 0x0D].contains(bytes[bytes.startIndex + (page - 1) * pageSize])
            }

            return false
        }
    }

    private static func insert(_ row: Row, into table: String, in db: Database) throws {
        let columns = try Set(db.columns(in: table).map(\.name))
        let names = row.columnNames.filter(columns.contains)
        let values = names.map { name -> (any DatabaseValueConvertible)? in row[name] as DatabaseValue }
        let list = names.map { "\"\($0)\"" }.joined(separator: ", ")
        let marks = Array(repeating: "?", count: names.count).joined(separator: ", ")
        try db.execute(sql: "INSERT INTO \"\(table)\" (\(list)) VALUES (\(marks))", arguments: StatementArguments(values))
    }

    // MARK: - Replacing

    /// Copy the database and its journal beside them.
    static func keepCopy(of url: URL) throws {
        let stamp = ISO8601DateFormatter().string(from: Date()) + "-" + UUID().uuidString.prefix(8)
        let kept = url.path + keptInfix + stamp
        for suffix in ["", "-wal"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            try FileManager.default.copyItem(atPath: url.path + suffix, toPath: kept + suffix)
        }
    }

    /// Put the file ``salvage(_:)`` wrote in the place of the database.
    static func install(at url: URL) throws {
        try keepCopy(of: url)
        try Data().write(to: URL(fileURLWithPath: url.path + replacingSuffix))
        try finishInstalling(at: url)
    }

    /// Also for a process which ended in the middle of it: the old journal must never meet the new file.
    static func finishInstalling(at url: URL) throws {
        let marker = url.path + replacingSuffix
        guard FileManager.default.fileExists(atPath: marker) else { return }
        let repaired = url.path + repairedSuffix
        if FileManager.default.fileExists(atPath: repaired) {
            try remove(url.path, suffixes: ["-wal", "-shm"])
            guard rename(repaired, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        try FileManager.default.removeItem(atPath: marker)
    }

    /// Keep a copy of the database and take it away, so that the next open starts an empty one.
    static func setAside(_ url: URL) throws {
        try keepCopy(of: url)
        // The journal first: a new file must never meet the journal of the old one.
        try remove(url.path, suffixes: ["-wal", "-shm", "-journal", ""])
    }

    /// Whether ``finishInstalling(at:)`` has something left to do.
    static func isInstalling(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path + replacingSuffix)
    }

    /// Keeps the new file of an installation which did not end.
    static func discardWorkFiles(of url: URL) throws {
        guard !isInstalling(url) else { return }
        for work in [url.path + repairedSuffix, url.path + sourceSuffix] {
            try remove(work, suffixes: ["", "-wal", "-shm", "-journal"])
        }
    }

    private static func remove(_ path: String, suffixes: [String]) throws {
        for suffix in suffixes where FileManager.default.fileExists(atPath: path + suffix) {
            try FileManager.default.removeItem(atPath: path + suffix)
        }
    }
}

extension DatabaseRepair.Losses {
    init(_ losses: DatabaseLosses) {
        self.init(items: losses.items, exclusions: losses.exclusionMarks, uploads: losses.unfinishedUploads, failures: losses.failures)
    }
}

extension DatabaseLosses {
    convenience init(_ losses: DatabaseRepair.Losses) {
        self.init(items: losses.items, exclusionMarks: losses.exclusions, unfinishedUploads: losses.uploads, failures: losses.failures)
    }
}

extension DatabaseFault {
    static func of(_ error: any Error) -> DatabaseFault {
        var cause = error
        switch error {
            case let FilesDatabaseManager.OpenError.unusable(fault): return fault
            case let FilesDatabaseManager.OpenError.openFailed(_, underlying): cause = underlying
            default: break
        }
        let reason = (cause as? DatabaseError).flatMap(\.message) ?? cause.localizedDescription
        return DatabaseFault(kind: .cannotOpen, losses: nil, reason: reason)
    }

    static func accepts(_ choice: DatabaseFaultChoice, for kind: DatabaseFaultKind) -> Bool {
        switch kind {
            case .damaged: choice == .repair
            case .newerVersion, .missing: choice == .rebuild
            case .cannotOpen: choice == .tryAgain
            @unknown default: false
        }
    }
}
