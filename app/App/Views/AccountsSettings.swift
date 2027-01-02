// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI

/// The accounts as the Accounts pane shows them.
struct AccountsContent {
    struct Account: Identifiable {
        let id: UUID
        let name, server: String
        let state: SyncState
        var detail: String?
        var needsAttention = false
        /// Nil without a picture of the user.
        var avatar: Data?
        var canLoadAvatar = false
        /// Nil before the server said it.
        var storage: Storage?
        var canRebuild = false
        /// Said while macOS has not finished changing the folder.
        var unfinished: String?
        /// What the checkbox shows; nil while it is not known.
        var keepsEverything: Bool?
        var isKeepingEverything = false
        var keepFailure: String?
        /// Nil if nothing is kept downloaded, or not known.
        var kept: String?
    }

    var accounts: [Account] = []
    /// Why the accounts are not known.
    var problem: String?
    var isLoaded = true
    var removing: UUID?
    var asking: UUID?
    var rebuilding: UUID?
}

extension AccountsContent {
    @MainActor init(_ model: AppModel, removing: UUID?, asking: UUID? = nil, rebuilding: UUID? = nil) {
        accounts = model.sessions.map { session in
            let state = session.state
            var context = StatusText.Context(
                state, accounts: [(session.status, session.account.serverLabel, model.listName(of: session))]
            )
            // The row below says how the kept files stand.
            context.downloadsNote = nil
            context.checkingNote = nil
            return Account(
                id: session.id, name: model.listName(of: session), server: session.account.serverLabel, state: state,
                // The server is already named above the status.
                detail: state == .signInRequired ? nil : StatusText.detail(state, progress: session.transfers, context: context),
                needsAttention: session.needsAttention, avatar: session.avatar, canLoadAvatar: session.canLoadAvatar, storage: session.storage, canRebuild: session.folderState == .on && !session.isAnsweringDatabase,
                unfinished: model.unfinishedFolders[session.id].map { RemovalPrompt.notFinished($0.change).message },
                keepsEverything: session.folderState == .on ? session.requestedKeepsEverything ?? session.keepsEverything : nil,
                isKeepingEverything: session.requestedKeepsEverything != nil, keepFailure: session.keepEverythingFailure,
                kept: session.status.claimedKept.map(StatusText.kept)
            )
        }
        problem = model.startupProblem
        isLoaded = model.isLoaded
        func isWaitedFor(_ id: UUID) -> Bool { model.unfinishedFolders[id] == nil }
        self.removing = removing.flatMap { isWaitedFor($0) ? $0 : nil }
        self.asking = asking
        self.rebuilding = rebuilding.flatMap { isWaitedFor($0) ? $0 : nil }
    }
}

struct AccountsActions {
    var add: () -> Void = {}
    var reportProblem: () -> Void = {}
    var loadAvatar: (UUID) async -> Void = { _ in }
    var remove: (UUID) -> Void = { _ in }
    var showInFinder: (UUID) -> Void = { _ in }
    var rebuild: (UUID) -> Void = { _ in }
    var keepEverything: (UUID, Bool) -> Void = { _, _ in }
    var openInBrowser: (UUID) -> Void = { _ in }
    var perform: (AccountButton, UUID) -> Void = { _, _ in }
}

/// A list of accounts with add and remove buttons, and the selected account beside it.
struct AccountsSettings: View {
    let content: AccountsContent
    @Binding var selection: UUID?
    var actions = AccountsActions()

    var body: some View {
        Group {
            if !content.accounts.isEmpty {
                HStack(alignment: .top, spacing: 0) {
                    list
                    Divider()
                    if let account = selected { details(of: account) }
                }
            } else if let problem = content.problem {
                ContentUnavailableView {
                    Label("Accounts Not Available", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Report a Problem…", action: actions.reportProblem)
                }
            } else if !content.isLoaded {
                ProgressView("Connecting…")
            } else {
                ContentUnavailableView {
                    Label("No Account", systemImage: "person.crop.circle")
                } actions: {
                    Button("Add Account…", action: actions.add)
                }
            }
        }
        .frame(width: 620, height: 400)
    }

    private var isChangingAnAccount: Bool {
        content.removing != nil || content.asking != nil || content.rebuilding != nil
    }

    private func isChanging(_ account: AccountsContent.Account) -> Bool {
        [content.removing, content.asking, content.rebuilding].contains(account.id)
    }

    /// The first account if the one asked for is not there.
    private var selected: AccountsContent.Account? {
        content.accounts.first { $0.id == selection } ?? content.accounts.first
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(content.accounts, selection: Binding(get: { selected?.id }, set: { selection = $0 })) { account in
                HStack {
                    Text(account.name).lineLimit(1)
                    Spacer()
                    if account.needsAttention {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                            .accessibilityLabel("Needs attention")
                    }
                }
                .help("\(account.name) — \(account.server)")
                .accessibilityElement(children: .combine)
            }
            Divider()
            HStack {
                Button(action: actions.add) { Image(systemName: "plus").frame(width: 20, height: 20) }
                    .help("Add Account")
                    .accessibilityLabel("Add Account")
                Button {
                    if let selected { actions.remove(selected.id) }
                } label: {
                    Image(systemName: "minus").frame(width: 20, height: 20)
                }
                .help("Remove Account")
                .accessibilityLabel("Remove Account")
                .disabled(isChangingAnAccount || selected?.unfinished != nil)
            }
            .buttonStyle(.borderless)
            .padding(6)
        }
        .frame(width: 200)
    }

    private func details(of account: AccountsContent.Account) -> some View {
        Form {
            Section {
                HStack {
                    picture(of: account)
                    VStack(alignment: .leading) {
                        Text(account.name).font(.headline)
                        Text(account.server).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                .task(id: "\(account.id) \(account.canLoadAvatar)") { await actions.loadAvatar(account.id) }
            }
            Section {
                if isChanging(account) {
                    LabeledContent("Status") {
                        HStack {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text(content.asking == account.id ? "Asking your server…" : content.rebuilding == account.id ? "Rebuilding…" : "Removing…")
                        }
                    }
                } else if let unfinished = account.unfinished {
                    Text(unfinished).fixedSize(horizontal: false, vertical: true)
                } else {
                    status(of: account)
                }
            }
            Section {
                HStack {
                    Button("Show in Finder") { actions.showInFinder(account.id) }
                        .disabled(account.state == .folderMissing)
                    Button("Open in Browser") { actions.openInBrowser(account.id) }
                }
                .disabled(isChanging(account))
            }
            Section {
                LabeledContent("If files look missing or stuck") {
                    Button("Rebuild Finder Folder…") { actions.rebuild(account.id) }
                        .disabled(!account.canRebuild || account.unfinished != nil || isChangingAnAccount)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func picture(of account: AccountsContent.Account) -> some View {
        Group {
            if let picture = account.avatar.flatMap(NSImage.init(data:)) {
                Image(nsImage: picture).resizable().scaledToFill()
            } else {
                Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(.circle)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func status(of account: AccountsContent.Account) -> some View {
        LabeledContent("Status") {
            VStack(alignment: .trailing) {
                Label(StatusText.title(account.state), systemImage: StatusText.rowSymbol(account.state))
                if let detail = account.detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if let storage = account.storage {
            LabeledContent("Storage") {
                VStack(alignment: .trailing) {
                    if let fraction = storage.fraction {
                        Gauge(value: min(fraction, 1)) { Text("Storage") }
                            .gaugeStyle(.accessoryLinearCapacity)
                            .labelsHidden()
                            .accessibilityValue(storage.text)
                    }
                    Text(storage.text).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        LabeledContent {
            HStack {
                if account.isKeepingEverything { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Toggle("Keep everything downloaded", isOn: Binding(
                    get: { account.keepsEverything == true }, set: { actions.keepEverything(account.id, $0) }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(account.keepsEverything == nil || isChangingAnAccount)
            }
        } label: {
            Text("Keep everything downloaded")
            if let failure = account.keepFailure { Text(failure) }
        }
        if let kept = account.kept {
            LabeledContent("Kept Downloaded", value: kept)
        }
        let buttons = AccountButton.offered(in: account.state)
        if !buttons.isEmpty {
            HStack {
                Spacer()
                ForEach(buttons, id: \.self) { button in
                    Button(button.title) { actions.perform(button, account.id) }
                }
            }
        }
    }
}
