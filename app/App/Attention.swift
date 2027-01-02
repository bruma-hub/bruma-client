// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation

/// Something that waits for the person, as one notification says it.
struct Attention: Equatable {
    enum Action: Equatable {
        case show, signIn, none
    }

    /// Of the notification: a later one about the same replaces it.
    let identifier: String
    /// What it is about. It is said again only with one of these that is new, or was over in between.
    let keys: [String]
    let title: String
    /// What is too long for a title, which macOS cuts off.
    var body: String?
    let action: Action
    let account: UUID?
}

/// What is known of one account for its notifications.
struct AttentionAccount: Equatable {
    let id: UUID
    let name, server: String
    let status: AccountStatus
    let questions: [Question]
    let unlistedQuestions: Int
    /// Only then is what this does not have over.
    let isComplete: Bool
}

struct AttentionState: Equatable {
    var accounts: [AttentionAccount]
    /// The wipes the person has not dismissed.
    var wipes: [UUID]
    /// False until the accounts are read, so that nothing is taken to be over.
    var isLoaded: Bool

    var events: [Attention] {
        accounts.flatMap(\.events) + wipes.map { id in
            Attention(identifier: "wiped-\(id.uuidString)", keys: ["wiped/\(id.uuidString)"], title: "Account removed by your server", action: .none, account: nil)
        }
    }

    func isOver(_ key: String, current: Set<String>) -> Bool {
        let parts = key.split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count >= 2, let id = UUID(uuidString: parts[1]), !current.contains(key) else { return false }
        if parts[0] == "wiped" { return isLoaded }
        guard let account = accounts.first(where: { $0.id == id }) else { return isLoaded }
        // A cut list can leave it out.
        if parts[0] == "question", account.unlistedQuestions > 0 { return false }
        if parts[0] == "item", account.status.unlistedProblems > 0 { return false }
        return account.isComplete
    }
}

private extension AttentionAccount {
    var events: [Attention] {
        func event(_ scope: String, _ title: String, _ action: Attention.Action = .show, body: String? = nil, detail: String = "", keys: [String]? = nil) -> Attention {
            Attention(
                identifier: "\(ShareNotice.identifierPrefix(of: id))\(scope)\(detail)", keys: keys ?? ["\(scope)/\(id.uuidString)/\(detail)"],
                title: title, body: body, action: action, account: id
            )
        }
        var events: [Attention] = []
        if status.needsSignIn { events.append(event("signIn", "Sign in to \(server)", .signIn)) }
        if status.problems.contains(where: \.isQuota) { events.append(event("storage", "Server storage is full")) }
        // A temporary failure only waits, and an item with a question has a notification of its own.
        let asked = Set(questions.map(\.id))
        let failing = status.problems.filter { $0.waitsForUser && !$0.isQuota && !$0.isRefusedLogin && !$0.isReading && !asked.contains($0.id) }
        if !failing.isEmpty {
            let isCounted = status.unlistedProblems == 0 && !status.isTotalUnknown
            let title = !isCounted ? "Items couldn’t be synced" : failing.count == 1 ? "1 item couldn’t be synced" : "\(failing.count.grouped) items couldn’t be synced"
            events.append(event("item", title, keys: failing.map { "item/\(id.uuidString)/\($0.id)" }))
        }
        for question in questions {
            events.append(event("question", "“\(question.name)”", body: question.text, detail: "\(question.id)-\(question.isHeld ? "held" : "versions")"))
        }
        if let problem = status.databaseProblem { events.append(event("database", name, body: problem.text(account: name))) }
        return events
    }
}

/// Says each thing that waits once, also after a restart.
@MainActor final class AttentionAnnouncer {
    private let notifier: any ShareNotifying
    private let saved: () -> Set<String>
    private let save: (Set<String>) -> Void

    init(notifier: any ShareNotifying, saved: @escaping () -> Set<String>, save: @escaping (Set<String>) -> Void) {
        self.notifier = notifier
        self.saved = saved
        self.save = save
    }

    func announce(_ state: AttentionState) async {
        let events = state.events
        let current = Set(events.flatMap(\.keys))
        var told = saved().filter { !state.isOver($0, current: current) }
        save(told)
        for event in events where !told.isSuperset(of: event.keys) {
            // Not told is tried again with the next change.
            guard await notifier.notify(event) == .told else { continue }
            told.formUnion(event.keys)
            save(told)
        }
    }
}
