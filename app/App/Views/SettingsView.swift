// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI

/// The Settings window of the running app.
struct SettingsView: View {
    let model: AppModel
    let removal: AccountRemoval
    let selection: SettingsSelection
    let request: AddAccountRequest
    let login: LoginItem
    let report: ReportModel
    let updates: Updates
    @AppStorage(LaunchWindows.menuBarKey) private var showsMenuBar = true

    var body: some View {
        @Bindable var selection = selection
        TabView(selection: $selection.pane) {
            Tab("General", systemImage: "gearshape", value: SettingsPane.general) {
                @Bindable var model = model
                GeneralSettings(deletionWarning: $model.deletionWarning, login: login, showsMenuBar: $showsMenuBar, updates: updates)
            }
            Tab("Accounts", systemImage: "person.crop.circle", value: SettingsPane.accounts) {
                LiveAccountsSettings(model: model, removal: removal, selection: selection, request: request, report: report)
            }
            Tab("Advanced", systemImage: "wrench.and.screwdriver", value: SettingsPane.advanced) {
                AdvancedSettings(
                    patterns: model.ignoredPatterns,
                    addPattern: { model.addIgnoredPattern($0) },
                    removePattern: { model.removeIgnoredPattern($0) },
                    keepsChanges: Binding(get: { model.shownKeepsChangesOnWipe }, set: { model.chooseKeepsChangesOnWipe($0) }),
                    isListDamaged: model.isWipeListDamaged, report: report
                )
                .onAppear { model.readWipeSetting() }
            }
        }
    }
}

/// The pane Settings shows, and the account it was last asked to show.
@MainActor @Observable final class SettingsSelection {
    /// Restored at the next launch.
    var pane = SettingsPane.saved(in: .standard) {
        didSet { pane.save(in: .standard) }
    }
    var account: UUID?
}

private struct LiveAccountsSettings: View {
    let model: AppModel
    let removal: AccountRemoval
    let selection: SettingsSelection
    let request: AddAccountRequest
    let report: ReportModel
    @Environment(\.openWindow) private var openWindow
    @State private var window: NSWindow?

    var body: some View {
        @Bindable var selection = selection
        AccountsSettings(content: AccountsContent(model, removing: removal.removing, asking: removal.asking, rebuilding: removal.rebuilding), selection: $selection.account, actions: actions)
            .background(WindowReader(window: $window))
    }

    private var actions: AccountsActions {
        AccountsActions(
            add: {
                request.ask()
                AppPresence.live.show { openWindow(id: "add-account") }
            },
            reportProblem: {
                report.ask(about: nil)
                AppPresence.live.show { openWindow(id: "report") }
            },
            loadAvatar: { await session($0)?.loadAvatar() },
            remove: { id in
                guard let session = session(id) else { return }
                Task { [window] in await removal.remove(session, with: removalActions(on: window)) }
            },
            showInFinder: { id in Task { await session(id)?.showInFinder() } },
            rebuild: { id in
                guard let session = session(id) else { return }
                Task { [window] in await removal.rebuild(session, with: removalActions(on: window)) }
            },
            keepEverything: { id, keeps in Task { await session(id)?.setKeepsEverything(keeps) } },
            openInBrowser: { session($0)?.openInBrowser() },
            perform: { button, id in
                switch button {
                    case .signIn:
                        request.ask(toSignIn: id)
                        AppPresence.live.show { openWindow(id: "add-account") }
                    case .reviewTerms: session(id)?.openInBrowser()
                    case .openSystemSettings: SystemSettings.openFileProviders()
                    case .openFinder: Task { await session(id)?.showInFinder() }
                    // The question is a row under Needs Attention there.
                    case .showQuestion:
                        AppPresence.live.show { openWindow(id: "sync-status") }
                }
            }
        )
    }

    private func session(_ id: UUID) -> AccountSession? { model.sessions.first { $0.id == id } }

    private func removalActions(on window: NSWindow?) -> AccountRemoval.Actions {
        AccountRemoval.Actions(
            ask: { await ask($0, on: window) },
            openSystemSettings: { SystemSettings.openFileProviders() },
            openFinder: { await $0.showInFinder() }
        )
    }

    private func ask(_ prompt: RemovalPrompt, on window: NSWindow?) async -> RemovalPrompt.Button {
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        for button in prompt.buttons {
            let added = alert.addButton(withTitle: button.title)
            if button == .remove || button == .rebuild {
                added.hasDestructiveAction = true
                // Return must not answer a question that loses something.
                added.keyEquivalent = ""
            }
        }
        AppPresence.live.activate()
        // Without a window to ask on, nothing is removed.
        guard let window, window.isVisible else { return .cancel }
        let response = await alert.beginSheetModal(for: window)
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return prompt.buttons.indices.contains(index) ? prompt.buttons[index] : .cancel
    }
}

/// The window a view is in, for alerts that belong to it.
struct WindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context _: Context) -> NSView { Reader { window = $0 } }
    func updateNSView(_: NSView, context _: Context) {}

    private final class Reader: NSView {
        private let found: (NSWindow?) -> Void

        init(found: @escaping (NSWindow?) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder _: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = window
            // Not while SwiftUI is updating the view.
            Task { found(window) }
        }
    }
}
