// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI

/// The state of all accounts as the panel and the Sync Status window show it.
struct StatusContent {
    struct Account: Identifiable {
        let id: UUID
        let name, server: String
        let needsAttention: Bool
        var hasFolder = true
    }

    let accounts: [Account]
    let state: SyncState
    let detail: String?
    let progress: TransferProgress?
    /// When the latest transfer of any account ended, if the detail line says it.
    var lastChange: Date?
    /// Said beside any state: a more urgent one must not hide the button.
    var awaitsImport = false
    var hasAskedMacOS = false
    var askMacOSFailure: String?
    var canAskMacOS = true
    var canCheckForChanges = true
    var canAddAccount = true
    /// What the user chose, also before every engine answered.
    var isPaused = false
}

extension StatusContent {
    /// - Parameter work: What is being done about a database, which replaces the question in the detail line.
    @MainActor init(_ model: AppModel, work: String? = nil) {
        let state = model.state
        let context = StatusText.Context(
            state, accounts: model.sessions.map { ($0.status, $0.account.serverLabel, model.listName(of: $0)) }
        )
        accounts = model.sessions.map { session in
            Account(
                id: session.id, name: model.dialogName(of: session), server: session.account.serverLabel,
                needsAttention: session.needsAttention, hasFolder: !session.isFolderMissing
            )
        }
        self.state = state
        // No transfer is shown as running while paused, also not one that is just ending.
        let transfers = model.sessions.contains { $0.status.isPaused } ? nil : model.transfers
        detail = (state == .databaseProblem ? work : nil) ?? model.startupProblem ?? StatusText.detail(state, progress: transfers, context: context)
        progress = StatusText.showsTransfers(state) ? transfers : nil
        if state == .upToDate {
            lastChange = model.sessions.flatMap(\.recentTransfers).latestChange
        }
        canAddAccount = model.canAddAccount
        isPaused = model.isPaused
        let waiting = model.sessions.filter { $0.status.isAwaitingImport && $0.databaseProblem == nil }
        awaitsImport = !waiting.isEmpty
        hasAskedMacOS = waiting.contains(where: \.hasAskedMacOS)
        askMacOSFailure = waiting.lazy.compactMap(\.askMacOSFailure).first
        canAskMacOS = waiting.contains { !$0.hasAskedMacOS }
        canCheckForChanges = model.canCheckForChanges
    }
}

struct StatusSummary: View {
    let content: StatusContent

    var body: some View {
        HStack {
            Image(systemName: StatusText.rowSymbol(content.state))
                .font(.title2)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(StatusText.title(content.state)).font(.headline)
                if let detail = content.detail {
                    line(detail)
                } else if let lastChange = content.lastChange {
                    // The age grows while nothing else changes.
                    TimelineView(.everyMinute) { timeline in
                        line(lastChangeText(lastChange, now: timeline.date))
                    }
                }
            }
            // A button, as around this in the panel, centers wrapped lines.
            .multilineTextAlignment(.leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func line(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func lastChangeText(_ date: Date, now: Date) -> String {
        var context = StatusText.Context()
        context.lastChange = date
        return StatusText.detail(.upToDate, progress: nil, context: context, now: now) ?? ""
    }

    private var color: Color {
        switch StatusText.tint(content.state) {
            case .secondary: .secondary
            case .accent: .accentColor
            case .green: .green
            case .yellow: .yellow
        }
    }
}
