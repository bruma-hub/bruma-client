// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ClientCore
import Observation

/// What Sync Activity shows, and what its buttons do.
@MainActor @Observable final class ActivityModel {
    private struct Lists {
        var questions: [Question] = []
        var queue: [QueueItem] = []
        var onlyHere: [OnlyHere] = []
    }

    /// The rows with a button at work.
    private(set) var busy: Set<String> = []
    private(set) var messages: [String: String] = [:]
    /// The database answers being carried out, by row.
    private var databaseWork: [String: String] = [:]
    var databaseProgress: String? { databaseWork.values.first }
    private var lists: [UUID: Lists] = [:]
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let updates: () -> Updates?

    /// - Parameter updates: Asked when needed, because the updater itself waits for what is being answered here.
    init(model: AppModel, updates: @escaping () -> Updates? = { nil }) {
        self.model = model
        self.updates = updates
    }

    var rows: [ActivityRow] {
        let accounts = model.sessions.map { session in
            var account = AccountActivity(id: session.id, name: model.listName(of: session))
            let status = session.status
            account.problems = status.problems
            account.excluded = session.excludedItems
            account.questions = lists[session.id]?.questions ?? []
            account.queue = lists[session.id]?.queue ?? []
            account.unlistedProblems = status.isTotalUnknown ? 0 : status.unlistedProblems
            account.unlistedQuestions = session.unlistedQuestions
            account.unlistedWaiting = session.unlistedWaiting
            account.onlyHere = lists[session.id]?.onlyHere ?? []
            account.isServerAvailable = session.isConnected && status.serverError == nil
            account.isWaitingForServer = status.isWaitingForServer
            account.isPaused = status.isPaused
            account.serverHold = status.serverError?.holdReason == nil ? nil : status.serverError
            account.isPasswordUnsaved = session.isPasswordUnsaved
            account.databaseProblem = session.databaseProblem
            account.databaseLosses = session.databaseLosses
            account.canCheckForUpdates = updates()?.isAvailable == true
            account.isAwaitingImport = status.isAwaitingImport
            account.hasAskedMacOS = session.hasAskedMacOS
            account.recent = session.recentTransfers
            return account
        }
        return ActivityRow.rows(
            of: accounts, preserved: model.preservedFiles,
            appProblems: [model.startupProblem, model.preservedFilesProblem].compactMap(\.self),
            isMissing: PreservedFiles.isMissing
        )
    }

    /// Reads the lists until cancelled, because the engine does not announce every change of the queue.
    func follow() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func refresh() async {
        for session in model.sessions {
            let actions = session.pendingActions
            // Without a connection nothing is known to wait; the problems are still listed.
            let fetched = Lists(
                questions: (try? await actions.questions()) ?? [], queue: (try? await actions.items()) ?? [],
                onlyHere: (try? await actions.onlyHere()) ?? []
            )
            await session.readRecentTransfers()
            if Task.isCancelled { return }
            lists[session.id] = fetched
        }
        // A message goes with its row, so that it does not come back with a later one.
        let listed = Set(rows.map(\.id))
        messages = messages.filter { listed.contains($0.key) }
    }

    /// - Parameter leavePanel: Called before an alert or a save panel, which needs the keyboard.
    func perform(_ action: ActivityAction, on row: ActivityRow, leavePanel: @escaping @MainActor () -> Void = {}) {
        // No answer, so the row is not marked as at work, which would hold the update back.
        if action == .checkForUpdates {
            leavePanel()
            updates()?.check()
            return
        }
        // What was confirmed has to be what is answered.
        let asked = model.sessions.first { $0.id == row.account }?.databaseProblem
        // Here and not in the task, where a modal alert would hold up everything else on the main actor.
        if !busy.contains(row.id), let confirmation = row.buttons.first(where: { $0.action == action })?.confirmation,
           !confirm(confirmation, button: row.buttons.first { $0.action == action }?.title ?? "", leavePanel: leavePanel) {
            return
        }
        guard busy.insert(row.id).inserted else { return }
        messages[row.id] = nil
        if case let .answerDatabase(choice) = action, let progress = ActionMessage.progress(for: choice) {
            databaseWork[row.id] = progress
            messages[row.id] = progress
        }
        Task {
            do {
                let message = try await run(action, on: row, asked: asked, leavePanel: leavePanel)
                messages[row.id] = message
            } catch is CancellationError {
            } catch {
                messages[row.id] = ActionMessage.text(for: error)
            }
            databaseWork[row.id] = nil
            await refresh()
            busy.remove(row.id)
        }
    }

    private func confirm(_ confirmation: ActivityButton.Confirmation, button: String, leavePanel: @MainActor () -> Void) -> Bool {
        let alert = NSAlert()
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message
        let proceed = alert.addButton(withTitle: button)
        proceed.hasDestructiveAction = true
        // Return must not answer a question that loses something.
        proceed.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel")
        leavePanel()
        AppPresence.live.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Returns what there is to say afterwards.
    private func run(_ action: ActivityAction, on row: ActivityRow, asked: DatabaseProblem?, leavePanel: @MainActor () -> Void) async throws -> String? {
        switch action {
            case let .dismissPreserved(id):
                try model.dismissPreservedFiles(id)
                return nil
            case let .showFolder(folder):
                NSWorkspace.shared.activateFileViewerSelecting([folder])
                return nil
            default:
                break
        }
        guard let session = model.sessions.first(where: { $0.id == row.account }) else { return nil }
        if action == .showInFinder { return await show(row, of: session) }
        if case let .answerDatabase(choice) = action {
            guard session.databaseProblem == asked else { return ActionMessage.text(for: AnswerResult.changed) }
            return try await ActionMessage.text(for: session.answerDatabaseProblem(with: choice), choice: choice)
        }
        if action == .dismissLosses {
            await session.dismissDatabaseLosses()
            return nil
        }
        if action == .showNextQuestions {
            try await session.pendingActions.showNextQuestions()
            session.engineFailuresChanged()
            return nil
        }
        if action == .askMacOSAgain {
            try await session.askMacOSAgain()
            return nil
        }
        guard let item = row.itemIdentifier else { return nil }
        switch action {
            case .saveACopy:
                try await saveACopy(of: item, named: row.name, in: session, leavePanel: leavePanel)
                return nil
            case let .answer(choice, revision):
                let result = try await session.pendingActions.answerQuestion(of: item, revision: revision, with: choice)
                return ActionMessage.text(for: result)
            case .upload:
                return try await ActionMessage.text(for: session.pendingActions.upload(item))
            case .cancel:
                let deletions: [QueueItem.Kind] = [.deletion(toTrash: false), .deletion(toTrash: true)]
                let isDeletion = lists[session.id]?.queue.contains { $0.id == item && deletions.contains($0.kind) } == true
                return try await ActionMessage.text(for: session.pendingActions.cancel(item), deletion: isDeletion)
            case .showInFinder, .showFolder, .dismissPreserved, .answerDatabase, .dismissLosses, .askMacOSAgain, .showNextQuestions, .signIn, .reviewTerms, .checkForUpdates, .reportProblem:
                return nil
        }
    }

    private func show(_ row: ActivityRow, of session: AccountSession) async -> String? {
        if let item = row.itemIdentifier, let files = try? await model.itemFiles(of: session),
           let location = try? await files.locate(item) {
            reveal(location, within: location)
            return nil
        }
        guard let path = row.path, let root = await session.location() else { return "macOS did not say where this item is. Try again in a moment." }
        reveal(path.isEmpty ? root : root.appending(path: path), within: root)
        return nil
    }

    private func reveal(_ location: URL, within scope: URL) {
        let isAccessing = scope.startAccessingSecurityScopedResource()
        defer { if isAccessing { scope.stopAccessingSecurityScopedResource() } }
        NSWorkspace.shared.activateFileViewerSelecting([location])
    }

    private func saveACopy(of item: String, named name: String, in session: AccountSession, leavePanel: @MainActor () -> Void) async throws {
        let files = try await model.itemFiles(of: session)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        leavePanel()
        AppPresence.live.activate()
        guard await panel.begin() == .OK, let destination = panel.url else { return }
        try await files.copy(item, to: destination)
    }
}

// The other errors of these types get the general text.
extension PendingActionsController.Failure: LocalizedError {
    var errorDescription: String? {
        switch self {
            case .notConnected: "Not connected yet. Try again in a moment."
            case .stillRunning: "It is still running. Try again in a moment."
            case .notCancellable: "This can no longer be canceled."
        }
    }
}

extension ItemFiles.Failure: LocalizedError {
    var errorDescription: String? { "The file changed in the meantime. Nothing was done." }
}
