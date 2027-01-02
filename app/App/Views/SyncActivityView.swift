// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI
import UniformTypeIdentifiers

struct SyncActivityList: View {
    let rows: [ActivityRow]
    /// Shown when there is nothing else to show.
    let state: SyncState
    var busy: Set<String> = []
    var messages: [String: String] = [:]
    var perform: (ActivityAction, ActivityRow) -> Void = { _, _ in }
    /// Tries what waits for room on the server.
    var retry: () -> Void = {}

    var body: some View {
        if rows.isEmpty {
            ContentUnavailableView(StatusText.title(state), systemImage: StatusText.rowSymbol(state))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Form {
                ForEach(ActivityRow.Section.allCases, id: \.self) { section($0) }
            }
            .formStyle(.grouped)
        }
    }

    @ViewBuilder private func section(_ section: ActivityRow.Section) -> some View {
        let own = rows.filter { $0.section == section }
        if !own.isEmpty {
            Section {
                ForEach(own) { row in
                    ActivityRowView(row: row, isBusy: busy.contains(row.id), message: messages[row.id]) { perform($0, row) }
                }
            } header: {
                HStack {
                    Text(section.title)
                    Spacer()
                    if own.contains(where: \.isQuota) { Button("Retry", action: retry).controlSize(.small) }
                }
            }
        }
    }
}

private struct ActivityRowView: View {
    let row: ActivityRow
    let isBusy: Bool
    let message: String?
    let perform: (ActivityAction) -> Void

    var body: some View {
        HStack(alignment: .top) {
            Image(nsImage: NSWorkspace.shared.icon(for: type))
                .resizable()
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading) {
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                    line(row.detail)
                    if let note = row.note { line(note) }
                    if let message { line(message) }
                }
                .accessibilityElement(children: .combine)
                // Elsewhere they are in the context menu only, so that long lists stay quiet.
                if row.section == .needsAttention || row.section == .onlyOnThisMac || row.buttons.map(\.action) == [.askMacOSAgain], !row.buttons.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack { buttons }
                        VStack(alignment: .leading) { buttons }
                    }
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
            Spacer(minLength: 0)
            if isBusy {
                ProgressView().controlSize(.small).accessibilityLabel("Working")
            } else if let cancel = row.cancel {
                Button("Cancel", systemImage: "xmark.circle") { perform(cancel) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Cancel")
                    .accessibilityLabel("Cancel \(row.name)")
            }
            if row.section == .needsAttention {
                Button("Report a Problem…", systemImage: "exclamationmark.bubble") { perform(.reportProblem) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Report a Problem…")
                    .accessibilityLabel("Report a problem with \(row.name)")
            }
        }
        .contextMenu {
            buttons.disabled(isBusy)
            if row.section == .needsAttention { Button("Report a Problem…") { perform(.reportProblem) } }
        }
    }

    private func line(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var buttons: some View {
        ForEach(row.buttons, id: \.self) { button in
            Button(button.title) { perform(button.action) }.disabled(!button.isEnabled)
                .accessibilityLabel("\(button.title), \(row.name)")
        }
    }

    private var type: UTType {
        // Rows about an account or the app, not about a file.
        if row.path == nil, row.itemIdentifier == nil { return .folder }
        return UTType(filenameExtension: (row.name as NSString).pathExtension) ?? .data
    }
}

/// The content of the Sync Status window.
struct SyncStatusView<Activity: View>: View {
    let content: StatusContent
    var checkForChanges: () -> Void = {}
    @ViewBuilder let activity: () -> Activity

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            StatusSummary(content: content).padding()
            Divider()
            activity()
        }
        .frame(minWidth: 400, minHeight: 300)
        .toolbar {
            Button("Check for Changes", systemImage: "arrow.clockwise", action: checkForChanges)
                .keyboardShortcut("r")
                .help("Check for Changes")
        }
    }
}

/// The list of the running app.
struct LiveSyncActivity: View {
    let model: AppModel
    let activity: ActivityModel
    let report: ReportModel
    let request: AddAccountRequest
    /// Set where the list is in the status panel.
    var leavePanel: () -> Void = {}
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        SyncActivityList(
            rows: activity.rows, state: model.state, busy: activity.busy, messages: activity.messages,
            perform: perform, retry: { Task { await model.checkForChanges() } }
        )
        .task { await activity.follow() }
    }

    private func perform(_ action: ActivityAction, on row: ActivityRow) {
        switch action {
            case .signIn:
                request.ask(toSignIn: row.account)
                AppPresence.live.show(leaving: leavePanel) { openWindow(id: "add-account") }
            case .reportProblem:
                report.ask(about: row)
                AppPresence.live.show(leaving: leavePanel) { openWindow(id: "report") }
            default:
                activity.perform(action, on: row, leavePanel: { leavePanel() })
        }
    }
}
