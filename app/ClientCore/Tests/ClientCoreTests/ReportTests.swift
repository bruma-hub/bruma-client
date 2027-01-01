// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Testing

struct ReportTests {
    private static let password = "Kp4Xq-9mTz2-Ab7cD-eF8gH-jK3Lm"
    // In the past, because a log file written before the time in question is not read.
    private static let date = Date(timeIntervalSince1970: 1_600_000_000)

    private let account = Account(
        server: URL(string: "https://cloud.example.com")!, loginName: "ana", userID: "ana", displayName: "Ana Ruiz"
    )

    /// A name, a password and a token in every source a report has.
    private func input(includesNames: Bool, logs: URL? = nil) -> ReportInput {
        let secret = "\(Self.password) token=s3cr3tvalue"
        var reported = ReportAccount(account: account)
        reported.logsDirectory = logs
        reported.problems = [
            SyncProblem(path: "Clients/Payroll.xlsx", name: "Payroll.xlsx", failure: .unconfirmedUpload, itemIdentifier: "ocid1"),
            SyncProblem(path: "Clients/Other.txt", name: "Other.txt", reason: "Umbrella said \(secret)"),
        ]
        reported.excluded = [SyncProblem(path: "Clients/Umbrella.app", name: "Umbrella.app", reason: "Umbrella \(secret)")]
        reported.facts = EngineFacts(
            failures: [.init(itemIdentifier: "ocid1", operation: "create", error: "upload not confirmed", name: "Payroll.xlsx", path: "Clients/Payroll.xlsx", date: Self.date)],
            total: 1, serverVersion: "31.0.4"
        )
        let copy = Question.Copy(id: "ocid3", name: "Merger (conflicted).doc", path: "Deals/Merger (conflicted).doc", digest: "abc")
        reported.questions = [Question(id: "ocid2", situation: .changedOnBothSides(copy), name: "Merger.doc", path: "Deals/Merger.doc", revision: 1, date: Self.date)]
        reported.queue = [QueueItem(id: "ocid4", name: "Salary.pdf", path: "HR/Salary.pdf", state: .waiting(since: Self.date), kind: .upload)]
        reported.onlyHere = [OnlyHere(id: "ocid5", name: "Draft.md", path: "HR/Draft.md", revision: 1, date: Self.date)]
        reported.databaseProblem = DatabaseProblem(kind: .cannotOpen(reason: "/Users/bob/Payroll \(secret)"))

        var input = ReportInput(date: Self.date)
        input.text = "Payroll.xlsx of Ana Ruiz. \(secret)"
        input.includesNames = includesNames
        input.accounts = [reported]
        input.credentials = [ReportCredential(logins: ["ana"], password: Self.password, server: "cloud.example.com")]
        input.appProblems = ["Payroll.xlsx could not be read. \(secret)"]
        input.preserved = [PreservedFiles(accountName: "Ana Ruiz", server: "cloud.example.com", location: URL(filePath: "/Users/bob/Payroll"), lostItems: ["Umbrella"], message: "Merger \(secret)")]
        input.appLog = [AppLogEntry(date: Self.date, level: "error", category: "AppModel", format: "Could not read: %{public}s", message: "Could not read: Payroll.xlsx \(secret)")]
        input.subject = ActivityRow(
            id: "x", section: .needsAttention, account: account.id, name: "Payroll.xlsx", path: "Clients/Payroll.xlsx",
            itemIdentifier: "ocid1", detail: "Payroll.xlsx \(secret)"
        )
        return input
    }

    /// Lines in the shapes the extension writes, with made-up names and secrets.
    private static func engineLines(at date: Date) -> String {
        let stamp = ReportLogs.stamp(date)
        let secret = "\(password) token=s3cr3tvalue"
        let server = #"https:\/\/cloud.example.com\/remote.php\/dav\/files\/ana"#
        let database = #"\/Users\/bob\/Library\/Group Containers\/X.app\/File Provider Domains\/D1\/D1.sqlite"#
        return [
            #""category":"Enumerator","constant":true,"date":"\#(stamp)","details":{"account":"D1","error":{"errorCode":-1004,"errorDescription":"Payroll \#(secret)","underlyingError":"Umbrella \#(secret)"},"url":"\#(server)\/Clients\/Payroll.xlsx?token=s3cr3tvalue"},"level":"error","message":"Read of URL did fail.""#,
            #""category":"Item","constant":true,"date":"\#(stamp)","details":{"error":{"code":512,"domain":"NSCocoaErrorDomain","localizedDescription":"“Merger.doc” of Ana Ruiz \#(secret)"},"item":"00000001ocabc","name":"Merger.doc"},"level":"error","message":"Could not match an offered item with the server's.""#,
            #""category":"Item","constant":true,"date":"\#(stamp)","details":{"error":"The file “Salary.pdf” doesn’t exist. \#(secret)","name":"Salary.pdf"},"level":"error","message":"Could not restore item from trash.""#,
            #""category":"Keychain","constant":true,"date":"\#(stamp)","details":{"account":"ana","domain":"D1"},"level":"error","message":"Found password in keychain.""#,
            #""category":"FileProviderExtension","date":"\#(stamp)","details":{"url":"\#(database)","lock":{"owner":"Ana Ruiz","token":"opaquelocktoken:s3cr3tvalue"}},"level":"fault","message":"Draft.md of Ana Ruiz at https:\/\/cloud.example.com \#(secret)""#,
        ].map { "{\($0)}\n" }.joined()
    }

    private func logs() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ReportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = Self.engineLines(at: Self.date)
        for name in ["problems-2020-09-13.log", "2020-09-13_00-00-00 (1).jsonl"] {
            try lines.write(to: directory.appending(path: name), atomically: true, encoding: .utf8)
        }
        return directory
    }

    private func text(_ report: Report) -> String {
        report.files.map { "== \($0.name)\n" + String(decoding: $0.contents, as: UTF8.self) }.joined()
    }

    @Test(arguments: [false, true]) func noPasswordOrTokenIsInAReport(includesNames: Bool) throws {
        let directory = try logs()
        defer { try? FileManager.default.removeItem(at: directory) }
        let all = text(Report(input(includesNames: includesNames, logs: directory)))
        #expect(all.contains("Read of URL did fail."))
        #expect(!all.localizedCaseInsensitiveContains(Self.password))
        #expect(!all.contains("s3cr3tvalue"))
    }

    @Test func withoutTheCheckboxNoNameIsInAReport() throws {
        let directory = try logs()
        defer { try? FileManager.default.removeItem(at: directory) }
        let all = text(Report(input(includesNames: false, logs: directory)))
        #expect(all.contains("Read of URL did fail."))
        for name in ["Payroll", "Clients", "Umbrella", "Merger", "Deals", "Salary", "Draft", "Ana", "Ruiz", "example.com", "bob", "ocid"] {
            #expect(!all.localizedCaseInsensitiveContains(name), "\(name)")
        }
    }

    @Test func oneFileCanBeFollowedThroughTheReport() {
        let report = Report(input(includesNames: false))
        let file = { (name: String) in String(decoding: report.files.first { $0.name == name }?.contents ?? Data(), as: UTF8.self) }
        // The brought problem is registered first.
        #expect(file("Summary.txt").contains("name-1.xlsx"))
        #expect(file("Problems.txt").contains("name-2/name-1.xlsx"))
        #expect(file("What happened.txt").contains("name-1.xlsx of account-1."))
    }

    @Test func aReportSaysWhatHappenedToEachThing() {
        let all = text(Report(input(includesNames: true)))
        for part in [
            "Payroll.xlsx", "upload not confirmed", "31.0.4", "changed on both sides", "Salary.pdf", "Draft.md", "Umbrella.app",
            "Attempts: not counted", "Deals/Merger.doc", "cannot be opened", "https://cloud.example.com",
        ] {
            #expect(all.contains(part), "\(part)")
        }
    }

    @Test func withoutAnAccountTheReportSaysSo() {
        var input = ReportInput(date: Self.date)
        input.appProblems = ["The list of accounts could not be read. No folder was changed."]
        input.appLog = nil
        let all = text(Report(input))
        #expect(all.contains("No account is connected."))
        #expect(all.contains("The list of accounts could not be read."))
        #expect(all.contains("The app’s messages could not be read."))
    }

    @Test func anEngineThatDoesNotAnswerIsNamed() {
        var input = ReportInput(date: Self.date)
        var silent = ReportAccount(account: account)
        silent.databaseProblem = DatabaseProblem(kind: .damaged(.init(items: nil)))
        input.accounts = [silent]
        let all = text(Report(input))
        for part in [
            "account-1: the engine did not answer.", "account-1: the engine cannot use its database.",
            "account-1: the server version is not known.", "account-1: there are no log files.",
        ] {
            #expect(all.contains(part), "\(part)")
        }
    }

    @Test func theLogsAroundTheProblemAreInTheReport() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ReportTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func line(_ offset: TimeInterval, _ message: String) -> String {
            let stamp = ReportLogs.stamp(Self.date.addingTimeInterval(offset))
            return #"{"category":"Item","constant":true,"date":"\#(stamp)","details":{},"level":"error","message":"\#(message)"}"# + "\n"
        }
        try (line(-15 * 86400, "too old") + line(-2 * 86400, "two days ago"))
            .write(to: directory.appending(path: "problems-2026-12-29.log"), atomically: true, encoding: .utf8)
        try (line(-3600, "an hour before") + line(-60, "just before") + line(60, "just after") + line(3600, "an hour after"))
            .write(to: directory.appending(path: "2026-12-31_00-00-00 (1).jsonl"), atomically: true, encoding: .utf8)

        var input = input(includesNames: false, logs: directory)
        input.date = Self.date.addingTimeInterval(7200)
        let report = Report(input)
        let file = { (name: String) in String(decoding: report.files.first { $0.name == name }?.contents ?? Data(), as: UTF8.self) }

        let warnings = file("account-1 warnings and errors.jsonl")
        #expect(warnings.contains("two days ago") && !warnings.contains("too old"))
        let detailed = file("account-1 detailed log.jsonl")
        #expect(detailed.contains("just before") && detailed.contains("just after"))
        // There is room, so the rest of the log is there too.
        #expect(detailed.contains("an hour before") && detailed.contains("an hour after"))
    }

    private func detailedLog(lines offsets: [Int], limit: Int) throws -> (lines: [Int], around: Int, leftOut: Int, leftOutAround: Int) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ReportTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let text = offsets.map { offset in
            let stamp = ReportLogs.stamp(Self.date.addingTimeInterval(TimeInterval(offset)))
            return #"{"category":"Item","date":"\#(stamp)","details":{},"level":"info","message":"<\#(offset)>"}"# + "\n"
        }.joined()
        try text.write(to: directory.appending(path: "a.jsonl"), atomically: true, encoding: .utf8)
        let log = ReportLogs.detailed(
            in: directory, around: Self.date, from: Self.date.addingTimeInterval(-600), to: Self.date.addingTimeInterval(600), limit: limit
        )
        let found = log.lines.compactMap { line in Int(line.split(separator: "<")[1].split(separator: ">")[0]) }
        return (found, log.around, log.leftOut, log.leftOutAround)
    }

    @Test func theLinesAroundTheProblemComeFirst() throws {
        let busy = try detailedLog(lines: Array(-10 ... 10) + [5000, 6000], limit: 6)
        #expect(busy.lines == [-2, -1, 0, 1, 2, 3])
        #expect(busy.around == 21 && busy.leftOut == 17 && busy.leftOutAround == 15)

        let quiet = try detailedLog(lines: [-9000, -8000, -1, 1, 5000, 6000], limit: 4)
        #expect(quiet.lines == [-1, 1, 5000, 6000])
        #expect(quiet.leftOut == 2 && quiet.leftOutAround == 0)
    }

    @Test func onlyTheLastCountOfDroppedLinesIsInAReport() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ReportTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func marker(_ day: String, _ dropped: Int) -> String {
            #"{"category":"ProblemLog","constant":true,"date":"\#(day) 10:00:00.000","details":{},"dropped":\#(dropped),"level":"error","message":"m"}"# + "\n"
        }
        for (name, text) in [
            ("problems-2020-09-12.log", marker("2020.09.12", 5)),
            ("problems-2020-09-13.1.log", marker("2020.09.13", 357)), ("problems-2020-09-13.log", marker("2020.09.13", 476)),
        ] {
            try text.write(to: directory.appending(path: name), atomically: true, encoding: .utf8)
        }

        let lines = ReportLogs.warnings(in: directory, since: .distantPast).joined()

        #expect(lines.contains(#""dropped":476"#) && lines.contains(#""dropped":5,"#))
        #expect(!lines.contains(#""dropped":357"#))
    }

    @Test(arguments: [
        (SyncState.notSynced(1), "not synced, 1 item"), (.notSynced(2), "not synced, 2 items"), (.notSynced(nil), "not synced"),
        (.onlyOnThisMac(1), "1 file only on this Mac"), (.upToDate, "up to date"), (.signInRequired, "sign-in required"),
        (.waitingForMacOS, "waiting for macOS"), (.databaseProblem, "database problem"),
    ])
    func theStateOfAnAccountIsInPlainWords(state: SyncState, words: String) {
        var input = ReportInput(date: Self.date)
        var reported = ReportAccount(account: account)
        reported.state = state
        input.accounts = [reported]

        #expect(text(Report(input)).contains("  State: \(words)\n"))
    }

    @Test func noValueIsPrintedAsTheCodeWritesIt() {
        var input = ReportInput(date: Self.date)
        var reported = ReportAccount(account: account)
        reported.serverError = .unexpectedResponse(503)
        reported.engine = .failed
        reported.queue = [
            QueueItem(id: "1", name: "a", path: "a", state: .inProgress, kind: .deletion(toTrash: true)),
            QueueItem(id: "2", name: "b", path: "b", state: .inProgress, kind: .deletion(toTrash: false)),
        ]
        reported.problems = [SyncProblem(path: "c", name: "c", failure: .unconfirmedUpload, itemIdentifier: "3")]
        input.accounts = [reported]
        input.preserved = [PreservedFiles(accountName: "Ana Ruiz", server: nil, location: nil, notes: [.notChecked, .locationUnknown])]

        let all = text(Report(input))

        for words in [
            "Last answer of the server: unexpected response 503", "Engine activity: failed", "Queued: deletion to the Trash\n",
            "Queued: deletion\n", "Reason: upload not confirmed", "Note: links and empty folders were not checked",
            "Note: where the files are is not known",
        ] {
            #expect(all.contains(words), "\(words)")
        }
        for code in ["Optional(", "toTrash", "unexpectedResponse", "unconfirmedUpload", "notChecked", "interrupted"] {
            #expect(!all.contains(code), "\(code)")
        }
    }

    @Test func aServerErrorIsLoggedInPlainWords() {
        let error: any Error = ServerError.unexpectedResponse(503)

        #expect(error.localizedDescription == "unexpected response 503")
    }

    @Test func anEmptyAppLogSaysThatNothingWasLogged() {
        let file = { (input: ReportInput) in
            String(decoding: Report(input).files.first { $0.name == "App log.txt" }?.contents ?? Data(), as: UTF8.self)
        }
        var input = ReportInput(date: Self.date)

        #expect(file(input) == "Bruma has logged no messages since it started.\n")

        input.appLog = nil
        #expect(file(input) == "The app’s messages could not be read.\n")
    }

    @Test func aReportSaysThatLinesWereLeftOut() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ReportTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = String(repeating: Self.engineLines(at: Self.date), count: 500)
        try lines.write(to: directory.appending(path: "a.jsonl"), atomically: true, encoding: .utf8)
        var input = input(includesNames: false, logs: directory)
        input.date = Self.date.addingTimeInterval(60)

        let all = text(Report(input))

        #expect(all.contains("account-1: 500 lines of the detailed log were left out, 500 of them from around the problem."))
    }

    @Test func oneAccountHasOneNameThroughTheReport() {
        let other = Account(server: URL(string: "https://other.example.org")!, loginName: "ana", userID: "ana", displayName: "Ana Ruiz")
        let third = Account(server: URL(string: "https://cloud.example.com")!, loginName: "bo", userID: "bo", displayName: "Bo")
        var input = ReportInput(date: Self.date)
        input.accounts = [ReportAccount(account: account), ReportAccount(account: other), ReportAccount(account: third)]
        input.preserved = [
            PreservedFiles(accountName: "Ana Ruiz (cloud.example.com)", server: "cloud.example.com", location: nil),
            PreservedFiles(accountName: "Ana Ruiz", server: "gone.example.net", location: nil),
        ]

        let report = Report(input)
        let file = { (name: String) in String(decoding: report.files.first { $0.name == name }?.contents ?? Data(), as: UTF8.self) }

        let sections = file("Accounts.txt").components(separatedBy: "\naccount-")
        for (index, section) in sections.enumerated() {
            #expect(section.contains("User: account-\(index + 1)\n"), "\(section)")
        }
        #expect(sections.count == 3)
        #expect(file("Problems.txt").contains("Removed account account-1\n"))
        #expect(file("Problems.txt").contains("Removed account account-4\n"))
    }

    @Test func theZipHoldsExactlyTheShownBytes() throws {
        let report = Report(input(includesNames: false))
        let directory = FileManager.default.temporaryDirectory.appending(path: "ReportTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let zip = directory.appending(path: "report.zip")
        try report.zipped().write(to: zip)

        let unzip = Process()
        unzip.executableURL = URL(filePath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, directory.path]
        try unzip.run()
        unzip.waitUntilExit()

        let folder = directory.appending(path: Report.folderName)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == Set(report.files.map(\.name)))
        for file in report.files {
            #expect(try Data(contentsOf: folder.appending(path: file.name)) == file.contents, "\(file.name)")
        }
    }

    @Test func makingAReportCanBeStopped() throws {
        let directory = try logs()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = input(includesNames: false, logs: directory)
        var checks = 0
        _ = Report(input, checking: { checks += 1 })
        #expect(checks > 5)
        var left = checks / 2

        #expect(throws: CancellationError.self) {
            try Report(input) {
                left -= 1
                if left == 0 { throw CancellationError() }
            }
        }
        #expect(left == 0)
    }
}
