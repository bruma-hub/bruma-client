// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What the engine of one account says for a report.
public struct EngineFacts: Equatable, Sendable {
    public struct Failure: Equatable, Sendable {
        public let itemIdentifier, operation, error, name: String
        public let path: String?
        /// The last time.
        public let date: Date

        public init(itemIdentifier: String, operation: String, error: String, name: String, path: String?, date: Date) {
            self.itemIdentifier = itemIdentifier
            self.operation = operation
            self.error = error
            self.name = name
            self.path = path
            self.date = date
        }
    }

    /// Nil if the engine cannot list them.
    public let failures: [Failure]?
    public let total: Int
    /// The items beyond the cut list whose changes all wait for the server.
    public var unlistedWaitingForServer = 0
    public let serverVersion: String?

    public init(failures: [Failure]?, total: Int, serverVersion: String?) {
        self.failures = failures
        self.total = total
        self.serverVersion = serverVersion
    }

    /// Without what a pause holds back, which is no failure.
    public func withoutFailures(_ error: String) -> EngineFacts {
        guard let failures else { return self }
        let kept = failures.filter { $0.error != error }
        return EngineFacts(failures: kept, total: total - (failures.count - kept.count) - unlistedWaitingForServer, serverVersion: serverVersion)
    }
}

public struct ReportAccount: Sendable {
    public let account: Account
    public var state = SyncState.connecting
    public var isFolderEnabled = true
    public var hasFolder = true
    public var isConnected = false
    public var needsSignIn = false
    public var serverError: ServerError?
    public var engine = EngineActivity.unknown
    public var isPasswordUnsaved = false
    public var isAwaitingImport = false
    public var databaseProblem: DatabaseProblem?
    public var databaseLosses: DatabaseProblem.Losses?
    /// Nil if the engine did not answer, as for the three lists below.
    public var facts: EngineFacts?
    public var questions: [Question]?
    public var queue: [QueueItem]?
    public var onlyHere: [OnlyHere]?
    /// What the app lists as not synced.
    public var problems: [SyncProblem] = []
    public var excluded: [SyncProblem] = []
    public var logsDirectory: URL?

    public init(account: Account) {
        self.account = account
    }
}

/// A message the app logged since it started.
public struct AppLogEntry: Sendable {
    public let date: Date
    public let level, category: String
    /// The text of the source code, without the values in it.
    public let format, message: String

    public init(date: Date, level: String, category: String, format: String, message: String) {
        self.date = date
        self.level = level
        self.category = category
        self.format = format
        self.message = message
    }
}

public struct ReportInput: Sendable {
    public var date: Date
    /// What the user wrote.
    public var text = ""
    public var includesNames = false
    public var appVersion = ""
    public var systemVersion = ""
    public var accounts: [ReportAccount] = []
    public var appProblems: [String] = []
    public var preserved: [PreservedFiles] = []
    /// Nil if it cannot be read.
    public var appLog: [AppLogEntry]? = []
    /// The problem the report was started from.
    public var subject: ActivityRow?
    public var credentials: [ReportCredential] = []
    public var hasUnreadPasswords = false

    public init(date: Date) {
        self.date = date
    }
}

/// A problem report: a folder of text files. What is shown and what is saved are these bytes.
public struct Report: Equatable, Identifiable, Sendable {
    public struct File: Equatable, Identifiable, Sendable {
        public let name: String
        public let contents: Data
        public var id: String { name }
    }

    public var id: [Data] { files.map(\.contents) }

    public static let folderName = "Bruma Report"
    private static let detailedLines = 2000
    private static let keptDays = 14.0

    public let files: [File]

    public static func suggestedName(on date: Date) -> String {
        "\(folderName) \(ReportLogs.stamp(date).prefix(10).replacing(".", with: "-")).zip"
    }

    public init(_ input: ReportInput) {
        self.init(input, checking: {})
    }

    /// `checking` is called between the steps; what it throws stops the work.
    public init(_ input: ReportInput, checking: () throws -> Void) rethrows {
        var writer = Writer(input)
        try checking()
        let problems = writer.problems()
        try checking()
        let accounts = writer.accounts()
        let logs = try writer.logs(checking: checking)
        try checking()
        let appLog = writer.appLog()
        let summary = writer.summary()
        // Last, when all names are known.
        let text = writer.cleaner.userText(input.text)
        files = try ([
            ("Summary.txt", summary), ("What happened.txt", text), ("Accounts.txt", accounts), ("Problems.txt", problems),
            ("App log.txt", appLog),
        ] + logs).map { name, contents in
            try checking()
            return File(name: name, contents: Data(writer.cleaner.secretsRemoved(contents).utf8))
        }
    }

    /// The folder with the files, as a zip archive.
    public func zipped() throws -> Data {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "Report-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let folder = temporary.appending(path: Self.folderName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in files { try file.contents.write(to: folder.appending(path: file.name)) }

        var coordination: NSError?
        var result: Result<Data, any Error> = .failure(CocoaError(.fileReadUnknown))
        // Reading a folder for an upload is how the system makes a zip archive of it.
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordination) { archive in
            result = Result { try Data(contentsOf: archive) }
        }
        if let coordination { throw coordination }
        return try result.get()
    }

    private struct Writer {
        let input: ReportInput
        var cleaner: ReportCleaner
        private var missing: [String] = []

        init(_ input: ReportInput) {
            self.input = input
            cleaner = ReportCleaner(includesNames: input.includesNames, credentials: input.credentials)
            for account in input.accounts { cleaner.register(account.account) }
            for files in input.preserved { _ = cleaner.accountName(files.accountName, server: files.server) }
            for credential in input.credentials { cleaner.register(credential) }
            // First, so that the problem of the report has the first stand-in.
            if let subject = input.subject {
                _ = cleaner.name(subject.name)
                if let path = subject.path { _ = cleaner.path(path) }
            }
        }

        private func time(_ date: Date) -> String {
            date.formatted(.iso8601.year().month().day().dateSeparator(.dash).dateTimeSeparator(.space).time(includingFractionalSeconds: false).timeZone(separator: .colon))
        }

        private func yes(_ value: Bool) -> String { value ? "yes" : "no" }

        private mutating func label(_ reported: ReportAccount) -> String { cleaner.label(of: reported.account) }

        mutating func summary() -> String {
            var lines = [
                "Bruma problem report",
                "Created: \(time(input.date))",
                "Bruma: \(input.appVersion)",
                "Engine: built with Bruma \(input.appVersion)",
                "macOS: \(input.systemVersion)",
                "File names and server address: \(input.includesNames ? "included" : "replaced by stand-ins")",
            ]
            if let subject = input.subject {
                lines.append("About: \(cleaner.name(subject.name))")
                if let path = subject.path { lines.append("  Path: \(cleaner.path(path))") }
                if let item = subject.itemIdentifier { lines.append("  Item: \(cleaner.identifier(item))") }
                lines.append("  Shown as: \(cleaner.freeText(subject.detail))")
            }
            if input.accounts.isEmpty { missing.insert("No account is connected.", at: 0) }
            if input.hasUnreadPasswords {
                missing.append("Not every password could be read. Only what looks like a secret was removed for those.")
            }
            missing.append("Bruma’s messages go back only to its last start.")
            missing.append("Attempts are not counted, so only the last time of each failure is known.")
            lines += ["", "Missing:"] + missing.map { "- \($0)" }
            return lines.joined(separator: "\n") + "\n"
        }

        mutating func accounts() -> String {
            var lines = input.appProblems.map { "Bruma: \(cleaner.userText($0))" }
            for reported in input.accounts {
                let label = label(reported)
                lines += [
                    label,
                    "  Server: \(cleaner.server(of: reported.account))",
                    "  User: \(cleaner.user(of: reported.account))",
                    "  Server version: \(reported.facts?.serverVersion ?? "not known")",
                    "  State: \(describe(reported.state))",
                    "  Folder in Finder: \(!reported.hasFolder ? "missing" : reported.isFolderEnabled ? "on" : "off")",
                    "  Connected to the engine: \(yes(reported.isConnected))",
                    "  Sign-in required: \(yes(reported.needsSignIn))",
                    "  Last answer of the server: \(reported.serverError?.errorDescription ?? "no error")",
                    "  Engine activity: \(describe(reported.engine))",
                    "  Password not saved: \(yes(reported.isPasswordUnsaved))",
                    "  Waiting for macOS: \(yes(reported.isAwaitingImport))",
                ]
                if let problem = reported.databaseProblem {
                    lines.append("  Database: \(describe(problem))")
                    missing.append("\(label): the engine cannot use its database.")
                }
                if let losses = reported.databaseLosses {
                    lines.append("  Lost by a repair: \(losses.phrases.joined(separator: ", "))")
                }
                if let facts = reported.facts {
                    if facts.failures == nil { missing.append("\(label): the engine could not list its failures.") }
                } else {
                    missing.append("\(label): the engine did not answer.")
                }
                if reported.facts?.serverVersion == nil { missing.append("\(label): the server version is not known.") }
            }
            return lines.joined(separator: "\n") + "\n"
        }

        private func describe(_ state: SyncState) -> String {
            switch state {
                case .noAccount: "no account"
                case .folderOff: "folder turned off"
                case .folderMissing: "folder missing in Finder"
                case .signInRequired: "sign-in required"
                case .storageFull: "server storage full"
                case .databaseProblem: "database problem"
                case let .notSynced(items): items.map { "not synced, \($0) \($0 == 1 ? "item" : "items")" } ?? "not synced"
                case .paused: "syncing paused"
                case .offline: "offline"
                case .serverUnavailable: "server unavailable"
                case .serverThrottling: "server limiting attempts"
                case .termsRequired: "terms of service not accepted"
                case let .serverUnsupported(version): "unsupported server version \(version)"
                case .waitingForMacOS: "waiting for macOS"
                case .connecting: "connecting"
                case .syncing: "syncing"
                case .checkingDownloads: "checking kept downloads"
                case let .downloadsLeft(files): "\(files) kept \(files == 1 ? "file" : "files") to download"
                case let .onlyOnThisMac(files): "\(files) \(files == 1 ? "file" : "files") only on this Mac"
                case .needsAttention: "needs attention"
                case .upToDate: "up to date"
            }
        }

        private func describe(_ activity: EngineActivity) -> String {
            switch activity {
                case .unknown: "not known"
                case .idle: "idle"
                case .syncing: "syncing"
                case .failed: "failed"
            }
        }

        private func describe(_ kind: QueueItem.Kind) -> String {
            switch kind {
                case .download: "download"
                case .upload: "upload"
                case let .deletion(toTrash): toTrash ? "deletion to the Trash" : "deletion"
                case .change: "new folder, name or place"
            }
        }

        private func describe(_ note: PreservedFiles.Note) -> String {
            switch note {
                case .notChecked: "links and empty folders were not checked"
                case .locationUnknown: "where the files are is not known"
            }
        }

        private func describe(_ problem: DatabaseProblem) -> String {
            switch problem.kind {
                case let .damaged(losses): (["is damaged"] + losses.phrases).joined(separator: ", ")
                case .newerVersion: "was made by a newer version"
                case .missing: "is missing"
                case let .cannotOpen(reason): "cannot be opened: \(cleaner.freeText(reason))"
            }
        }

        mutating func problems() -> String {
            var lines: [String] = []
            for reported in input.accounts {
                lines.append(label(reported))
                for failure in reported.facts?.failures ?? [] {
                    lines += ["  Failure: \(failure.operation), \(failure.error)"] + item(failure.name, failure.path, failure.itemIdentifier)
                    lines += ["    Last attempt: \(time(failure.date))", "    Attempts: not counted"]
                }
                if let facts = reported.facts, let failures = facts.failures, facts.total > failures.count {
                    lines.append("  \(facts.total - failures.count) more failures were not listed by the engine.")
                }
                for question in reported.questions ?? [] {
                    lines += ["  Question: \(describe(question.situation))"] + item(question.name, question.path, question.id)
                    if let copy = question.copy { lines.append("    Copy: \(cleaner.path(copy.path)), \(copy.progress.rawValue)") }
                    lines.append("    Asked: \(time(question.date))")
                }
                for queued in reported.queue ?? [] {
                    lines += ["  Queued: \(describe(queued.kind))"] + item(queued.name, queued.path, queued.id)
                    switch queued.state {
                        case .inProgress: lines.append("    Running")
                        case let .waiting(since): lines.append("    Waiting since: \(time(since))")
                    }
                }
                for file in reported.onlyHere ?? [] {
                    lines += ["  Only on this Mac"] + item(file.name, file.path, file.id)
                    lines.append("    Upload canceled: \(time(file.date))")
                }
                for problem in reported.problems {
                    lines += ["  Not synced"] + item(problem.name, problem.path, problem.itemIdentifier)
                    lines.append("    Reason: \(reason(of: problem))")
                }
                for excluded in reported.excluded {
                    lines += ["  Not synced on purpose"] + item(excluded.name, excluded.path, excluded.itemIdentifier)
                    lines.append("    Reason: \(cleaner.freeText(excluded.reason))")
                }
            }
            for files in input.preserved {
                lines += ["Removed account \(cleaner.accountName(files.accountName, server: files.server))", "  Removed: \(time(files.date))"]
                if let location = files.location {
                    lines.append("  Files kept in: \(cleaner.freeText(location.path(percentEncoded: false)))")
                }
                lines += files.lostItems.map { "  Could not be kept: \(cleaner.path($0))" }
                lines += files.notes.map(describe).sorted().map { "  Note: \($0)" }
                if let message = files.message { lines.append("  Message: \(cleaner.freeText(message))") }
            }
            return lines.joined(separator: "\n") + "\n"
        }

        private mutating func item(_ name: String, _ path: String?, _ identifier: String?) -> [String] {
            var lines = ["    Name: \(cleaner.name(name))"]
            if let path, !path.isEmpty { lines.append("    Path: \(cleaner.path(path))") }
            if let identifier { lines.append("    Item: \(cleaner.identifier(identifier))") }
            return lines
        }

        /// Without names, only a reason which is one of the app's own sentences, by its code.
        private func reason(of problem: SyncProblem) -> String {
            if cleaner.includesNames { return cleaner.secretsRemoved(problem.reason) }
            let known = SyncFailure.allCases.first { failure in
                [failure.reason(for: problem.name), failure.reason(for: ""), failure.reasonForReading].contains(problem.reason)
            }
            return known.map(\.plainName) ?? ReportCleaner.leftOut
        }

        private func describe(_ situation: Question.Situation) -> String {
            switch situation {
                case .notPermitted: "not permitted"
                case .unconfirmedUpload: "unconfirmed upload"
                case .refused: "refused"
                case .changedOnBothSides: "changed on both sides"
                case .deletedHereChangedThere: "deleted here, changed on the server"
                case .deletedHereKeptBack: "deleted here, replacement ignored"
                case .folderHoldsUnsentChanges: "folder holds changes which were not uploaded"
                case .fileDeletedThere: "changed here, deleted on the server"
                case .folderDeletedThere: "changed here, folder deleted on the server"
            }
        }

        mutating func logs(checking: () throws -> Void) rethrows -> [(String, String)] {
            var result: [(String, String)] = []
            for reported in input.accounts {
                let label = label(reported)
                guard let directory = reported.logsDirectory, ReportLogs.hasFiles(in: directory) else {
                    missing.append("\(label): there are no log files.")
                    continue
                }
                let since = input.date.addingTimeInterval(-Report.keptDays * 86400)
                try checking()
                let warnings = ReportLogs.warnings(in: directory, since: since, isStopped: { Task.isCancelled })
                let time = time(of: input.subject, in: reported)
                let (from, to) = time.map { ($0.addingTimeInterval(-600), $0.addingTimeInterval(600)) }
                    ?? (input.date.addingTimeInterval(-1800), input.date)
                try checking()
                let log = ReportLogs.detailed(
                    in: directory, around: time ?? input.date, from: from, to: to, limit: Report.detailedLines,
                    isStopped: { Task.isCancelled }
                )
                if log.around == 0 {
                    missing.append("\(label): the detailed log has nothing from the time of the problem. Files older than a day are deleted when a new one starts.")
                }
                if log.leftOut > 0 {
                    let around = log.leftOutAround > 0 ? ", \(log.leftOutAround) of them from around the problem" : ""
                    missing.append("\(label): \(log.leftOut) lines of the detailed log were left out\(around).")
                }
                let detailed = log.lines
                for (name, lines) in [("warnings and errors", warnings), ("detailed log", detailed)] {
                    var cleaned = ""
                    for (index, line) in lines.enumerated() {
                        if index.isMultiple(of: 256) { try checking() }
                        if let line = cleaner.logLine(line) { cleaned += line + "\n" }
                    }
                    result.append(("\(label) \(name).jsonl", cleaned))
                }
            }
            return result
        }

        /// When the problem of the report happened, as far as the account knows.
        private func time(of subject: ActivityRow?, in reported: ReportAccount) -> Date? {
            guard let item = subject?.itemIdentifier, subject?.account == reported.account.id else { return nil }
            if let failure = reported.facts?.failures?.filter({ $0.itemIdentifier == item }).map(\.date).max() { return failure }
            if let question = reported.questions?.first(where: { $0.id == item }) { return question.date }
            if let queued = reported.queue?.first(where: { $0.id == item }), case let .waiting(since) = queued.state { return since }
            return reported.onlyHere?.first { $0.id == item }?.date
        }

        mutating func appLog() -> String {
            guard let entries = input.appLog else {
                let unread = "Bruma’s messages could not be read."
                missing.append(unread)
                return unread + "\n"
            }
            if entries.isEmpty { return "Bruma has logged no messages since it started.\n" }
            return entries.map { entry in
                let message = cleaner.includesNames ? cleaner.secretsRemoved(entry.message) : entry.format
                // No colon after the category, which can read as the name of a secret.
                return "\(time(entry.date)) \(entry.level) \(entry.category) - \(message)\n"
            }.joined()
        }
    }
}
