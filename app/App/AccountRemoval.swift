// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Observation
import OSLog

/// Removing an account as the user does it: what is asked before, and what is said after.
@MainActor @Observable final class AccountRemoval {
    struct Actions {
        var ask: @MainActor (RemovalPrompt) async -> RemovalPrompt.Button
        var openSystemSettings: @MainActor () -> Void
        var openFinder: @MainActor (AccountSession) async -> Void
    }

    /// What there is to say after a removal. It stays until the user has answered it.
    struct Result: Identifiable, Equatable {
        var id = UUID()
        let prompt: RemovalPrompt
        let location: URL?
        /// The account as the question named it.
        var account = ""
        /// The listed messages this one stands for.
        var records: [PreservedFiles.ID] = []
    }

    var results: [Result] {
        model.wipeNotices.map {
            Result(
                id: $0.id, prompt: .wipeNotice($0.message ?? "", location: $0.location), location: $0.location,
                account: "\($0.accountName) — \($0.server ?? "")", records: [$0.id]
            )
        } + removalResults
    }

    private var removalResults: [Result] = []

    /// The account being removed, after the user said so.
    private(set) var removing: Account.ID?
    /// The account whose server is being asked before the removal.
    var asking: Account.ID?
    /// The account whose folder is being rebuilt.
    var rebuilding: Account.ID?
    // Shared with the rebuild, so that only one of them works at a time.
    @ObservationIgnored var isAtWork = false
    @ObservationIgnored let model: AppModel

    init(model: AppModel) {
        self.model = model
    }

    func answer(_ result: Result, with button: RemovalPrompt.Button) {
        // Looking at the files is not dismissing the message.
        if button != .showInFinder {
            for id in result.records {
                do {
                    try model.dismissPreservedFiles(id)
                } catch {
                    Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "AccountRemoval")
                        .error("Could not dismiss a message: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                }
            }
        }
        removalResults.removeAll { $0.id == result.id }
    }

    func remove(_ session: AccountSession, with actions: Actions) async {
        guard !isAtWork else { return }
        isAtWork = true
        defer {
            isAtWork = false
            removing = nil
        }
        let id = session.id
        model.holdOrders(of: id)
        // After the removal, or after the user decided against it.
        defer { Task { [model] in await model.releaseOrders(of: id) } }
        asking = id
        let answer = await model.askAboutWipe(session)
        asking = nil
        if answer == .ordered {
            let keepsChanges = model.keepsChangesOnWipe
            _ = await actions.ask(.wipeAhead(
                name: model.dialogName(of: session), server: session.account.serverLabel, keepsChanges: keepsChanges
            ))
            await model.carryOutOrder(session, keepingChanges: keepsChanges)
            return
        }
        guard await confirms(session, with: actions, isServerSilent: answer == .silent) else { return }

        removing = session.id
        // Before the removal, while the accounts it could be taken for are all there.
        let server = session.account.serverLabel
        let listName = model.listName(of: session)
        let name = "\(model.dialogName(of: session)) — \(server)"
        do {
            guard let location = try await model.removeAccount(session, isServerAsked: true) else { return }
            let holdsNoFiles = model.removalRecords[session.id]?.holdsNoFiles == true
            tell(.preserved(in: location, holdsNoFiles: holdsNoFiles), account: name, location: location)
        } catch {
            let isRemoved = !model.sessions.contains { $0 === session }
            // Someone else removed it in the meantime.
            if isRemoved, error is CancellationError { return }
            let record = model.removalRecords[session.id]
            let location = record?.location
            var text = error is CancellationError
                ? "This account is being changed. Try again in a moment." : error.localizedDescription
            var records: [PreservedFiles.ID] = []
            let warning = model.passwordWarnings[session.id]
            if let warning { records.append(warning) }
            // The others are listed already, or say nothing that lasts.
            var isListed = error is CancellationError
            var isAboutPassword = false
            switch error as? AccountError {
                case .preservedIncompletely, .wipeNotSaved: isListed = true
                case .passwordNotRevoked: (isListed, isAboutPassword) = (true, true)
                default: break
            }
            if !isListed { records.append(model.note(text, accountName: listName, server: server)) }
            // An error about something else must not leave out what was lost.
            if let problem = record?.problem, !text.contains(problem) { text += " " + problem }
            if warning != nil, !isAboutPassword { text += " " + AccountError.passwordAdvice(server: server) }
            tell(
                .failed(
                    text, isRemoved: isRemoved, preserved: location, holdsNoFiles: record?.holdsNoFiles == true
                ),
                account: name, location: location, records: records
            )
        }
    }

    // Not a modal alert, which would hold up every other account, and can be hidden behind other apps.
    func tell(_ prompt: RemovalPrompt, account: String, location: URL?, records: [PreservedFiles.ID] = []) {
        removalResults.append(Result(prompt: prompt, location: location, account: account, records: records))
    }

    private func confirms(_ session: AccountSession, with actions: Actions, isServerSilent: Bool) async -> Bool {
        while true {
            await session.refreshFolder()
            let folder = session.folderState
            let answer = await actions.ask(.confirmation(
                name: model.dialogName(of: session), server: session.account.serverLabel, folder: folder,
                isServerSilent: isServerSilent
            ))
            if answer == .openSystemSettings { actions.openSystemSettings() }
            if answer == .openFinder { await actions.openFinder(session) }
            guard answer == .remove else { return false }
            await session.refreshFolder()
            // A folder that changed while the question was open needs another one, unless it was turned on.
            if session.folderState == folder || (folder == .off && session.folderState == .on) { return true }
        }
    }
}
