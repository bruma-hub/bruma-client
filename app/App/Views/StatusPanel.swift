// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI

struct PanelActions {
    var showInFinder: (UUID) -> Void = { _ in }
    var openInBrowser: (UUID) -> Void = { _ in }
    var signIn: () -> Void = {}
    var addAccount: () -> Void = {}
    var openSystemSettings: () -> Void = {}
    var openFinder: () -> Void = {}
    var askMacOSAgain: () -> Void = {}
    var openSyncStatus: () -> Void = {}
    var togglePause: () -> Void = {}
    /// With the account to show, if one was asked for.
    var openSettings: (UUID?) -> Void = { _ in }
    var reportProblem: () -> Void = {}
    var about: () -> Void = {}
    /// Nil where the app cannot update itself, and then no command says so.
    var checkForUpdates: (() -> Void)?
    var quit: () -> Void = {}
}

/// The panel of the menu bar icon: a summary, and Sync Activity.
struct StatusPanel<Activity: View>: View {
    let content: StatusContent
    let actions: PanelActions
    @State var showsActivity = false
    @ViewBuilder let activity: () -> Activity

    var body: some View {
        Group {
            if showsActivity { activityPage } else { summary }
        }
        .frame(width: 320)
        .onDisappear { showsActivity = false }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !content.accounts.isEmpty {
                ForEach(content.accounts) { accountRow($0) }
                Divider()
            }
            if StatusText.destination(content.state) == .nothing {
                StatusSummary(content: content)
            } else {
                statusButton
            }
            if let progress = content.progress, progress.totalBytes > 0 {
                ProgressView(value: Double(min(progress.completedBytes, progress.totalBytes)), total: Double(progress.totalBytes))
                    .accessibilityLabel("Sync progress")
            }
            // Also without an account while files of a removed one need attention, when the row opens the list.
            if content.accounts.isEmpty, content.canAddAccount, content.state == .noAccount || content.state == .needsAttention {
                Button("Add Account…", action: actions.addAccount).buttonStyle(.bordered)
            }
            // A folder that was never turned on is turned on in Finder.
            if StatusText.destination(content.state) == .systemSettings {
                Button("Open Finder", action: actions.openFinder).buttonStyle(.bordered)
            }
            if content.awaitsImport {
                Button("Ask macOS Again", action: actions.askMacOSAgain).buttonStyle(.bordered)
                    .disabled(!content.canAskMacOS)
                if let failure = content.askMacOSFailure {
                    Text(failure).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if content.hasAskedMacOS {
                    Text("macOS was asked.").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Spacer()
                Button("Settings…", systemImage: "gearshape") { actions.openSettings(nil) }
                    .labelStyle(.iconOnly)
                    .help("Settings…")
                Menu("More", systemImage: "ellipsis.circle") { menu }
                    .labelStyle(.iconOnly)
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("More")
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.primary)
        .padding()
    }

    private var statusButton: some View {
        Button(action: openStatus) {
            HStack {
                StatusSummary(content: content)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .accessibilityHint(hint)
    }

    private func accountRow(_ account: StatusContent.Account) -> some View {
        HStack {
            VStack(alignment: .leading) {
                HStack {
                    if content.accounts.count > 1 { mark(account.needsAttention) }
                    Text(account.name).font(.headline)
                }
                HStack {
                    // The mark's space, so that the server starts where the name does.
                    if content.accounts.count > 1 { mark(false) }
                    Text(account.server).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .help("\(account.name) — \(account.server)")
            Spacer()
            Button("Open in Finder", systemImage: "folder") { actions.showInFinder(account.id) }
                .help("Open in Finder")
                .accessibilityLabel("Open \(account.name) on \(account.server) in Finder")
                .disabled(!account.hasFolder)
            Button("Open in Browser", systemImage: "globe") { actions.openInBrowser(account.id) }
                .help("Open in Browser")
                .accessibilityLabel("Open \(account.name) on \(account.server) in Browser")
        }
        .labelStyle(.iconOnly)
    }

    /// Takes its space also where it does not show, so that all names start at the same place.
    private func mark(_ isShown: Bool) -> some View {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            .opacity(isShown ? 1 : 0)
            .accessibilityLabel("Needs attention")
            .accessibilityHidden(!isShown)
    }

    @ViewBuilder private var menu: some View {
        if content.accounts.count == 1, let account = content.accounts.first {
            commands(for: account)
            Divider()
        } else if !content.accounts.isEmpty {
            ForEach(content.accounts) { account in
                Menu("\(account.name) — \(account.server)") {
                    commands(for: account)
                    Button("Account Settings…") { actions.openSettings(account.id) }
                }
            }
            Divider()
        }
        Button("Open Sync Status Window", action: actions.openSyncStatus)
        if !content.accounts.isEmpty {
            Button(content.isPaused ? "Resume Syncing" : "Pause Syncing", action: actions.togglePause)
        }
        Button("Report a Problem…", action: actions.reportProblem)
        Divider()
        Button("About \(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "")", action: actions.about)
        if let checkForUpdates = actions.checkForUpdates {
            Button("Check for Updates…", action: checkForUpdates)
        }
        Button("Settings…") { actions.openSettings(nil) }
            .keyboardShortcut(",")
        Button("Quit \(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "")", action: actions.quit)
            .keyboardShortcut("q")
    }

    @ViewBuilder private func commands(for account: StatusContent.Account) -> some View {
        Button("Open in Finder") { actions.showInFinder(account.id) }
            .disabled(!account.hasFolder)
        Button("Open in Browser") { actions.openInBrowser(account.id) }
    }

    private var activityPage: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Back", systemImage: "chevron.left") { showsActivity = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.cancelAction)
                Text("Sync Activity").font(.headline)
                Spacer()
            }
            .padding()
            Divider()
            activity().scrollContentBackground(.hidden)
        }
        .frame(height: 420)
    }

    private var hint: String {
        switch StatusText.destination(content.state) {
            case .activity: "Shows sync activity"
            case .systemSettings: "Opens System Settings"
            case .signIn: "Opens sign-in"
            case .addAccount: "Adds an account"
            case .nothing: ""
        }
    }

    private func openStatus() {
        switch StatusText.destination(content.state) {
            case .activity: showsActivity = true
            case .systemSettings: actions.openSystemSettings()
            case .signIn: actions.signIn()
            case .addAccount: actions.addAccount()
            case .nothing: break
        }
    }
}
