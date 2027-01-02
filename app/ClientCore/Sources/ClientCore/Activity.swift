// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What one account has to show in Sync Activity.
public struct AccountActivity: Sendable {
    public let id: UUID
    public let name: String
    public var problems: [SyncProblem] = []
    public var excluded: [SyncProblem] = []
    public var questions: [Question] = []
    public var queue: [QueueItem] = []
    /// What the cut lists of the engine leave out.
    public var unlistedProblems = 0
    public var unlistedQuestions = 0
    public var unlistedWaiting = 0
    public var onlyHere: [OnlyHere] = []
    public var isServerAvailable = true
    /// See `AccountStatus.isWaitingForServer`.
    public var isWaitingForServer = false
    public var isPaused = false
    /// `.termsRequired` or `.unsupportedVersion`, while nothing is synced because of it.
    public var serverHold: ServerError?
    public var isPasswordUnsaved = false
    public var databaseProblem: DatabaseProblem?
    public var databaseLosses: DatabaseProblem.Losses?
    /// This build can update itself, which is what a database made by a newer version waits for.
    public var canCheckForUpdates = false
    /// macOS has not read the folder again.
    public var isAwaitingImport = false
    public var hasAskedMacOS = false
    public var recent: [RecentTransfer] = []

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

public enum ActivityAction: Hashable, Sendable {
    case answer(Question.Choice, revision: Int)
    case saveACopy, showInFinder, upload, cancel
    case showFolder(URL)
    case dismissPreserved(UUID)
    case answerDatabase(DatabaseProblem.Choice)
    case dismissLosses
    case askMacOSAgain
    case showNextQuestions
    case signIn
    case reviewTerms
    case checkForUpdates
    case reportProblem
}

public struct ActivityButton: Hashable, Sendable {
    public let title: String
    public let action: ActivityAction
    public var isEnabled = true
    /// To be asked before the action; nil if it can be done at once.
    public var confirmation: Confirmation?

    public struct Confirmation: Hashable, Sendable {
        public let title, message: String
    }
}

/// One row of Sync Activity.
public struct ActivityRow: Identifiable, Hashable, Sendable {
    public enum Section: CaseIterable, Sendable {
        case needsAttention, inProgress, waiting, recent, onlyOnThisMac, staysOnThisMac

        public var title: String {
            switch self {
                case .needsAttention: "Needs Attention"
                case .inProgress: "In Progress"
                case .waiting: "Waiting"
                case .recent: "Recent"
                case .onlyOnThisMac: "Only on This Mac"
                case .staysOnThisMac: "Not Synced on Purpose"
            }
        }
    }

    /// The order within Needs Attention.
    public enum Urgency: CaseIterable, Sendable {
        /// Waits for an answer.
        case question
        case problem
        /// Only informs.
        case notice
    }

    public let id: String
    public let section: Section
    public var urgency = Urgency.problem
    /// Nil if it belongs to no account that still exists.
    public var account: UUID?
    public let name: String
    /// Relative to the account's folder; nil if there is nothing to show in Finder.
    public var path: String?
    public var itemIdentifier: String?
    public var detail: String
    public var note: String?
    public var buttons: [ActivityButton] = []
    /// Nil if it cannot be canceled.
    public var cancel: ActivityAction?
    public var isQuota = false
    /// How much of a running transfer is done, from 0 to 1.
    public var fraction: Double?
    /// The number by which the server's web pages know the file.
    public var browserFileID: String?

    /// In the order of the sections, and within one by urgency.
    ///
    /// - Parameter appProblems: What concerns the list of accounts or of preserved files.
    /// - Parameter isMissing: Whether nothing is at a folder of preserved files.
    public static func rows(
        of accounts: [AccountActivity], preserved: [PreservedFiles] = [], appProblems: [String] = [], now: Date = .now,
        isMissing: (URL) -> Bool = { _ in false }
    ) -> [ActivityRow] {
        var rows = appProblems.enumerated().map { index, problem in
            ActivityRow(id: "app-\(index)", section: .needsAttention, name: "Accounts", detail: problem)
        }
        for account in accounts {
            var own = ownRows(of: account)
            if accounts.count > 1 {
                for index in own.indices where own[index].name != account.name { own[index].detail += " — \(account.name)" }
            }
            rows += own
        }
        rows += recentRows(of: accounts, now: now)
        rows += preserved.map { files in
            // Equal names of different servers cannot be told apart by their names.
            let isShared = preserved.contains { $0.accountName == files.accountName && $0.server != files.server }
            let name = isShared ? files.server.map { "“\(files.accountName)” — \($0)" } : nil
            return row(for: files, account: name ?? "“\(files.accountName)”", isMissing: files.location.map(isMissing) == true)
        }
        return Section.allCases.flatMap { section in
            Urgency.allCases.flatMap { urgency in rows.filter { $0.section == section && $0.urgency == urgency } }
        }
    }

    /// One list for all accounts, the latest first.
    private static func recentRows(of accounts: [AccountActivity], now: Date) -> [ActivityRow] {
        let transfers = accounts.flatMap { account in account.recent.map { (account: account, transfer: $0) } }
        return transfers.sorted { $0.transfer.date > $1.transfer.date }.prefix(50).map { account, transfer in
            let isRepair = transfer.kind == .databaseRepaired
            let verb = switch transfer.kind {
                case .uploaded: "Uploaded"
                case .downloaded: "Downloaded"
                case .deleted: "Deleted"
                case .databaseRepaired: "Sync information repaired"
            }
            var row = item(
                "recent", account, section: .recent, name: isRepair ? account.name : transfer.name,
                path: transfer.kind == .deleted || isRepair ? nil : transfer.path, identifier: isRepair ? nil : transfer.id,
                detail: "\(verb) \(age(of: transfer.date, now: now))"
            )
            if transfer.kind == .deleted { row.browserFileID = nil }
            if accounts.count > 1, row.name != account.name { row.detail += " — \(account.name)" }
            return row
        }
    }

    private static func ownRows(of account: AccountActivity) -> [ActivityRow] {
        let asked = Set(account.questions.filter(\.isHeld).map(\.id))
        // Without its database the engine answers as if the server could not be reached.
        let problems = account.problems.without(account.questions)
            .filter { account.databaseProblem == nil || !$0.waitsForServer }
        // A problem of a queued item is said in the queue, except where only the user may be able to end it.
        let queued = Set(account.queue.map(\.id))
        let shown = problems.filter { problem in
            problem.isQuota || problem.isRefusedLogin || problem.waitsForUser || problem.itemIdentifier.map(queued.contains) != true
        }
        let full = Set(shown.compactMap(\.itemIdentifier))
        let cancellable = Set(account.queue.filter(\.canCancel).map(\.id))
        let problemsByItem = Dictionary(problems.compactMap { problem in problem.itemIdentifier.map { ($0, problem) } }) { first, _ in first }

        var rows: [ActivityRow] = []
        if let problem = account.databaseProblem {
            var row = row(for: problem, in: account)
            if problem.kind == .newerVersion, account.canCheckForUpdates {
                row.buttons.insert(ActivityButton(title: "Check for Updates…", action: .checkForUpdates), at: 0)
            }
            rows.append(row)
        }
        if let losses = account.databaseLosses {
            let lost = losses.phrases.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
            var row = ActivityRow(
                id: "losses-\(account.id)", section: .needsAttention, account: account.id, name: account.name,
                detail: "The repair lost \(lost). No file on this Mac was deleted."
            )
            row.urgency = .notice
            row.buttons = [ActivityButton(title: "Dismiss", action: .dismissLosses)]
            rows.append(row)
        }
        switch account.serverHold {
            case .termsRequired:
                var row = ActivityRow(
                    id: "hold-\(account.id)", section: .needsAttention, account: account.id, name: account.name,
                    detail: "Your server has new terms of service. Syncing waits until you accept them in the browser."
                )
                row.buttons = [ActivityButton(title: "Review Terms…", action: .reviewTerms)]
                rows.append(row)
            case let .unsupportedVersion(version):
                rows.append(ActivityRow(
                    id: "hold-\(account.id)", section: .needsAttention, account: account.id, name: account.name,
                    detail: "Your server runs Nextcloud \(version), which Bruma does not support. Syncing waits until it runs Nextcloud \(ServerVersion.oldestSupported) or later."
                ))
            default: break
        }
        if account.isPasswordUnsaved {
            rows.append(ActivityRow(
                id: "password-\(account.id)", section: .needsAttention, account: account.id, name: account.name,
                detail: "The password could not be saved for the next start. Bruma keeps trying."
            ))
        }
        rows += account.questions.map { row(for: $0, in: account) }
        if account.unlistedQuestions > 0 {
            let more = account.unlistedQuestions == 1 ? "question is" : "questions are"
            var row = ActivityRow(
                id: "more-questions-\(account.id)", section: .needsAttention, account: account.id, name: account.name,
                detail: "\(account.unlistedQuestions.grouped) more \(more) not listed here."
            )
            row.urgency = .question
            row.buttons = [ActivityButton(title: "Show Next", action: .showNextQuestions)]
            rows.append(row)
        }
        rows += shown.map { problem in
            // As the overall state, which does not count it then.
            let isHeld = account.isPaused && problem.isHeldByPause
            let waits = isHeld || account.isWaitingForServer && problem.waitsForServer && !problem.isQuota
            var row = item(
                "problem", account, section: waits ? .waiting : .needsAttention, name: problem.name,
                path: problem.isReading ? nil : problem.path, identifier: problem.itemIdentifier, detail: isHeld ? "Syncing is paused" : problem.reason,
                // Several folders that cannot be read have the same name.
                key: problem.id
            )
            row.isQuota = problem.isQuota
            if problem.isRefusedLogin { row.buttons.insert(ActivityButton(title: "Sign In Again…", action: .signIn), at: 0) }
            if problem.itemIdentifier.map(cancellable.contains) == true { row.cancel = .cancel }
            return row
        }
        if account.unlistedProblems > 0 {
            let more = account.unlistedProblems == 1 ? "item that is not synced is" : "items that are not synced are"
            rows.append(ActivityRow(
                id: "more-problems-\(account.id)", section: .needsAttention, account: account.id, name: account.name,
                detail: "\(account.unlistedProblems.grouped) more \(more) not listed here."
            ))
        }
        var queueRows = Set<String>()
        rows += account.queue.filter { !asked.contains($0.id) && !full.contains($0.id) }.compactMap { queueItem -> ActivityRow? in
            let isDeletion = if case .deletion = queueItem.kind { true } else { false }
            let problem = problemsByItem[queueItem.id]
            var row = item(
                "queue-\(queueItem.kind)", account,
                section: queueItem.state == .inProgress ? .inProgress : .waiting, name: queueItem.name,
                path: isDeletion ? nil : queueItem.path, identifier: queueItem.id,
                // That it waits for the server is what the row's own text says best.
                detail: problem.flatMap { $0.waitsForServer ? nil : $0.reason } ?? detail(of: queueItem, isPaused: account.isPaused)
            )
            if queueItem.state == .inProgress { row.fraction = queueItem.transferred?.fraction }
            if isDeletion { row.browserFileID = nil }
            if queueItem.canCancel { row.cancel = .cancel }
            // A call that runs and one that waits can be listed for the same thing; the running one comes first.
            return queueRows.insert(row.id).inserted ? row : nil
        }
        if account.unlistedWaiting > 0 {
            let more = account.unlistedWaiting == 1 ? "item is" : "items are"
            rows.append(ActivityRow(
                id: "more-waiting-\(account.id)", section: .waiting, account: account.id, name: account.name,
                detail: "\(account.unlistedWaiting.grouped) more \(more) waiting than this section lists."
            ))
        }
        if account.isAwaitingImport, account.databaseProblem == nil {
            var row = ActivityRow(
                id: "import-\(account.id)", section: .waiting, account: account.id, name: account.name, detail: "macOS has not read this folder again."
            )
            if account.hasAskedMacOS { row.note = "macOS was asked." }
            // Another press would send nothing while macOS works on the request.
            row.buttons = [ActivityButton(title: "Ask macOS Again", action: .askMacOSAgain, isEnabled: !account.hasAskedMacOS)]
            rows.append(row)
        }
        rows += account.onlyHere.map { file in
            var row = item(
                "here", account, section: .onlyOnThisMac, name: file.name, path: file.path, identifier: file.id,
                detail: "Only on this Mac"
            )
            row.buttons.insert(ActivityButton(title: "Upload", action: .upload), at: 0)
            return row
        }
        rows += account.excluded.map {
            item("excluded", account, section: .staysOnThisMac, name: $0.name, path: $0.path, identifier: nil, detail: $0.reason)
        }
        return rows
    }

    private static func item(
        _ kind: String, _ account: AccountActivity, section: Section, name: String, path: String?, identifier: String?,
        detail: String, key: String? = nil
    ) -> ActivityRow {
        var row = ActivityRow(
            id: "\(kind)-\(account.id)-\(key ?? identifier ?? path ?? name)", section: section, account: account.id, name: name,
            path: path, itemIdentifier: identifier, detail: detail
        )
        if path != nil { row.buttons = [ActivityButton(title: "Show in Finder", action: .showInFinder)] }
        row.browserFileID = browserFileID(of: identifier)
        return row
    }

    /// The server makes an item's identifier from its file ID, padded to eight digits, and the instance ID.
    private static func browserFileID(of identifier: String?) -> String? {
        guard let identifier else { return nil }
        let digits = identifier.prefix { $0.isASCII && $0.isNumber }
        let instance = identifier.dropFirst(digits.count)
        guard digits.count >= 8, let number = Int(digits), instance.first?.isLetter == true,
              instance.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return String(number)
    }

    private static func row(for question: Question, in account: AccountActivity) -> ActivityRow {
        // An item can have a held change besides a question about its versions. Not the revision: a message has to
        // stay with its row when the question is asked anew.
        let kind = question.isHeld ? "held" : "versions"
        var row = ActivityRow(
            id: "question-\(account.id)-\(question.id)-\(kind)-\(question.copy?.id ?? "")", section: .needsAttention,
            account: account.id, name: question.name, path: question.path, itemIdentifier: question.id,
            detail: question.text
        )
        row.urgency = .question
        row.browserFileID = browserFileID(of: question.id)
        row.buttons = question.choices.map { choice in
            let action: ActivityAction = switch choice {
                case .saveACopy: .saveACopy
                case .showInFinder: .showInFinder
                default: .answer(choice, revision: question.revision)
            }
            var button = ActivityButton(title: title(of: choice), action: action)
            if choice == .keepMine, !account.isServerAvailable {
                button.isEnabled = false
                row.note = "Keep Mine needs the server."
            }
            return button
        }
        let trashing = question.choices.filter { $0 == .discard || $0 == .keepServers }
        let notes = [row.note].compactMap(\.self) + trashing.map { "\(title(of: $0)) moves your version to the Trash." }
        if !notes.isEmpty { row.note = notes.joined(separator: " ") }
        if !question.choices.contains(.showInFinder) {
            row.buttons.append(ActivityButton(title: "Show in Finder", action: .showInFinder))
        }
        return row
    }

    private static func row(for problem: DatabaseProblem, in account: AccountActivity) -> ActivityRow {
        var row = ActivityRow(
            id: "database-\(account.id)", section: .needsAttention, account: account.id, name: account.name,
            detail: problem.text(account: account.name), note: problem.summary
        )
        row.urgency = .question
        row.buttons = problem.choices.map { choice in
            var button = ActivityButton(title: title(of: choice), action: .answerDatabase(choice))
            let loses = switch (choice, problem.kind) {
                case let (.repair, .damaged(losses)): !losses.isEmpty
                case (.rebuild, _): true
                default: false
            }
            if loses {
                button.confirmation = .init(
                    title: "\(button.title) the sync information for “\(account.name)”?", message: problem.consequence
                )
            }
            return button
        }
        return row
    }

    private static func title(of choice: DatabaseProblem.Choice) -> String {
        switch choice {
            case .repair: "Repair"
            case .rebuild: "Rebuild"
            case .tryAgain: "Try Again"
            case .notNow: "Not Now"
        }
    }

    private static func row(for files: PreservedFiles, account: String, isMissing: Bool) -> ActivityRow {
        let missing = isMissing ? files.location.map { "Not found at “\($0.path(percentEncoded: false))”." } : nil
        // Nil where there is nothing to open.
        let shown = isMissing ? nil : files.location
        if files.isWipeOrder, let message = files.message {
            var row = ActivityRow(
                id: "preserved-\(files.id)", section: .needsAttention, name: "\(account) removed by your server",
                detail: message
            )
            row.urgency = .notice
            row.note = missing
            if let folder = shown { row.buttons.append(ActivityButton(title: "Show in Finder", action: .showFolder(folder))) }
            row.buttons.append(ActivityButton(title: "Dismiss", action: .dismissPreserved(files.id)))
            return row
        }
        if let message = files.message {
            return ActivityRow(
                id: "preserved-\(files.id)", section: .needsAttention, name: "Removing \(account)",
                detail: message, buttons: [ActivityButton(title: "Dismiss", action: .dismissPreserved(files.id))]
            )
        }
        let subject = files.holdsNoFiles ? "Links and empty folders are" : "They are"
        let location = missing ?? files.location.map { "\(subject) in “\($0.path(percentEncoded: false))”." }
        var row = ActivityRow(
            id: "preserved-\(files.id)", section: .needsAttention,
            name: "\(files.holdsNoFiles ? "Links and folders" : "Files") kept from \(account)",
            detail: [location, files.problem].compactMap(\.self).joined(separator: " ")
        )
        row.urgency = .notice
        if let folder = shown {
            row.note = PreservedFiles.hiddenFilesNote
            row.buttons.append(ActivityButton(title: "Show in Finder", action: .showFolder(folder)))
        }
        row.buttons.append(ActivityButton(title: "Dismiss", action: .dismissPreserved(files.id)))
        return row
    }

    public static func title(of choice: Question.Choice) -> String {
        switch choice {
            case .tryAgain: "Try Again"
            case .saveACopy: "Save a Copy…"
            case .showInFinder: "Show in Finder"
            case .cancel: "Cancel"
            case .keepBoth: "Keep Both"
            case .keepMine: "Keep Mine"
            case .keepServers: "Keep the Server’s"
            case .keep: "Keep"
            case .deleteAnyway: "Delete Anyway"
            case .uploadAgain: "Upload Again"
            case .discard: "Discard"
        }
    }

    private static func detail(of item: QueueItem, isPaused: Bool) -> String {
        if item.state == .inProgress {
            let bytes = item.transferred.flatMap { $0.total > 0 ? " — \($0.text)" : nil } ?? ""
            return switch item.kind {
                case .download: "Downloading" + bytes
                case .upload: "Uploading" + bytes
                case .deletion: "Deleting"
                case .change: "Saving changes"
            }
        }
        let outcome = switch item.kind {
            case .download: "Will download"
            case .upload: "Will upload"
            case .deletion: "Will be deleted"
            case .change: item.isNewFolder ? "Will be created" : "Will be renamed or moved"
        }
        return isPaused ? "Syncing is paused. \(outcome) when it resumes." : "\(outcome) when the server is available."
    }
}

/// A section cut to its first rows, and the row that shows the rest or hides it again.
public struct ShortList: Sendable {
    public struct Toggle: Sendable {
        public let title, accessibilityLabel: String
    }

    private static let limit = 3

    public let rows: [ActivityRow]
    /// Nil if nothing is cut.
    public let toggle: Toggle?

    public init(_ rows: [ActivityRow], showsAll: Bool) {
        let hidden = rows.count - Self.limit
        guard hidden > 0, let section = rows.first?.section.title else {
            self.rows = rows
            toggle = nil
            return
        }
        self.rows = showsAll ? rows : Array(rows.prefix(Self.limit))
        let title = showsAll ? "Show Less" : "Show All (\(rows.count.grouped))"
        toggle = Toggle(title: title, accessibilityLabel: showsAll ? "\(title) of \(section)" : "\(title), \(hidden.grouped) hidden in \(section)")
    }
}
