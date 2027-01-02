// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import OSLog
import SwiftUI

@main
enum Main {
    static func main() {
        #if DEBUG
            Snapshots.runIfRequested(arguments: CommandLine.arguments)
            if let command = DebugCommand(arguments: CommandLine.arguments) {
                command.runAndExit()
            }
        #endif
        ClientApp.main()
    }
}

struct ClientApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            LiveStatusPanel(
                model: delegate.model, activity: delegate.activity, report: delegate.report, request: delegate.request,
                selection: delegate.selection
            )
        } label: {
            MenuBarLabel(model: delegate.model, removal: delegate.removal, request: delegate.request)
        }
        .menuBarExtraStyle(.window)

        Window("Sync Status", id: "sync-status") {
            LiveSyncStatus(model: delegate.model, activity: delegate.activity, report: delegate.report, request: delegate.request).showsInDock()
        }
        .commands {
            CommandGroup(after: .help) { ReportCommand(model: delegate.report) }
        }
        .defaultSize(width: 520, height: 380)
        .keyboardShortcut("0")
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Add Account", id: "add-account") {
            AddAccountWindow(model: delegate.model, flow: delegate.addAccount, request: delegate.request).showsInDock()
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Report a Problem", id: "report") {
            ReportWindow(model: delegate.report).showsInDock()
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Window("Account Removal", id: "removal-result") {
            LiveRemovalResult(removal: delegate.removal).showsInDock()
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView(
                model: delegate.model, removal: delegate.removal, selection: delegate.selection, request: delegate.request
            ).showsInDock()
        }
    }
}

private struct MenuBarLabel: View {
    let model: AppModel
    let removal: AccountRemoval
    let request: AddAccountRequest
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let state = model.state
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? ""
        Image(systemName: StatusText.symbol(state))
            .accessibilityLabel("\(name): \(StatusText.title(state))")
            // The app delegate starts the model, after it knows that no other copy is running.
            .task(id: model.isLoaded) {
                guard model.isLoaded, model.sessions.isEmpty, request.number == 0 else { return }
                request.ask()
                openWindow(id: "add-account")
            }
            // Here because the label is there also when every window is closed.
            .task(id: removal.results.map(\.id)) {
                guard !removal.results.isEmpty else { return }
                openWindow(id: "removal-result")
                // Opened by Bruma itself, perhaps while the user types elsewhere.
                NSApp.unhideWithoutActivation()
            }
    }
}

private struct LiveRemovalResult: View {
    let removal: AccountRemoval
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        RemovalResultView(results: removal.results) { button, result in
            if button == .showInFinder, let location = result.location {
                NSWorkspace.shared.activateFileViewerSelecting([location])
            }
            removal.answer(result, with: button)
            if removal.results.isEmpty { dismissWindow(id: "removal-result") }
        }
    }
}

private struct LiveStatusPanel: View {
    let model: AppModel
    let activity: ActivityModel
    let report: ReportModel
    let request: AddAccountRequest
    let selection: SettingsSelection
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var panel: NSWindow?

    var body: some View {
        StatusPanel(content: StatusContent(model, work: activity.databaseProgress), actions: actions) {
            LiveSyncActivity(model: model, activity: activity, report: report, request: request, leavePanel: { leavePanel() })
        }
        .background(WindowReader(window: $panel))
    }

    private func leavePanel() {
        panel?.orderOut(nil)
    }

    private func show(_ open: () -> Void) {
        AppPresence.live.show(leaving: { leavePanel() }, open)
    }

    private var actions: PanelActions {
        PanelActions(
            showInFinder: { id in Task { await session(id)?.showInFinder() } },
            openInBrowser: { session($0)?.openInBrowser() },
            signIn: {
                open(signingIn: model.sessions.first { SyncState.of($0.status) == .signInRequired }?.id)
            },
            addAccount: { open(signingIn: nil) },
            openSystemSettings: { SystemSettings.openFileProviders() },
            openFinder: {
                let session = model.sessions.first { SyncState.of($0.status) == .folderOff }
                Task { await session?.showInFinder() }
            },
            askMacOSAgain: {
                for session in model.sessions where session.status.isAwaitingImport {
                    // A failure leaves the state as it is, and the button with it.
                    Task { try? await session.askMacOSAgain() }
                }
            },
            openSyncStatus: {
                show { openWindow(id: "sync-status") }
            },
            togglePause: { model.setPaused(!model.isPaused) },
            openSettings: { account in
                if let account {
                    selection.account = account
                    selection.pane = .accounts
                }
                show { openSettings() }
            },
            reportProblem: {
                report.ask(about: nil)
                show { openWindow(id: "report") }
            },
            about: {
                leavePanel()
                AppPresence.live.activate()
                NSApplication.shared.orderFrontStandardAboutPanel()
            },
            quit: { NSApplication.shared.terminate(nil) }
        )
    }

    private func session(_ id: UUID) -> AccountSession? { model.sessions.first { $0.id == id } }

    private func open(signingIn account: UUID?) {
        request.ask(toSignIn: account)
        show { openWindow(id: "add-account") }
    }
}

enum SystemSettings {
    /// The pane with Login Items & Extensions, where folders of File Provider apps are turned on and off.
    @MainActor static func openFileProviders() {
        guard let settings = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else { return }
        NSWorkspace.shared.open(settings)
    }

    @MainActor static func openNotifications() {
        guard let settings = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(settings)
    }
}

private struct LiveSyncStatus: View {
    let model: AppModel
    let activity: ActivityModel
    let report: ReportModel
    let request: AddAccountRequest

    var body: some View {
        SyncStatusView(content: StatusContent(model, work: activity.databaseProgress), checkForChanges: { Task { await model.checkForChanges() } }) {
            LiveSyncActivity(model: model, activity: activity, report: report, request: request)
        }
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel(services: .live())
    let request = AddAccountRequest()
    lazy var activity = ActivityModel(model: model)
    lazy var report = ReportModel(model: model, sources: .live())
    lazy var removal = AccountRemoval(model: model)
    let selection = SettingsSelection()
    lazy var addAccount = AddAccountModel(
        flow: LoginFlow(http: URLSessionHTTPClient(userAgent: EngineConnection.userAgent)),
        open: { NSWorkspace.shared.open($0) }
    )
    private var lock: InstanceLock?
    private var shareResponses: ShareResponses?

    func applicationDidFinishLaunching(_: Notification) {
        do {
            // Not LSMultipleInstancesProhibited: it also stops other users of this Mac. The lock is in the user's own container.
            guard let lock = try InstanceLock.forApp() else {
                NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                    .first { $0 != .current }?.activate()
                NSApplication.shared.terminate(nil)
                return
            }
            self.lock = lock
        } catch {
            // Not a reason to stay closed: the list is also checked before each save.
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "ClientApp")
                .error("Could not lock the account list: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        // Before launching ends, so that a click on a notification that started the app arrives.
        shareResponses = ShareResponses { [model] target in await model.show(target) }
        #if DEBUG
            DebugRequests.answer(with: model)
        #endif
        Task { await model.start() }
    }
}

extension InstanceLock {
    static func forApp() throws -> InstanceLock? {
        try InstanceLock(fileURL: .applicationSupportDirectory.appending(path: "Instance.lock"))
    }
}

extension ReportSources {
    static func live() -> ReportSources {
        let group = Bundle.main.object(forInfoDictionaryKey: "ClientAppGroup") as? String ?? ""
        let domains = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appending(path: "File Provider Domains")
        let info = Bundle.main.infoDictionary
        return ReportSources(
            // The names are fixed in the engine.
            logsDirectory: { domains?.appending(path: "\($0.uuidString)/Logs") }, appLog: { await AppLog.entries() },
            appVersion: "\(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
    }
}

extension AccountServices {
    @MainActor static func live() -> AccountServices {
        guard let identifier = Bundle.main.bundleIdentifier,
              let group = Bundle.main.object(forInfoDictionaryKey: "ClientAppGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { preconditionFailure("The app is built without its identifier or its app group") }
        let userAgent = EngineConnection.userAgent
        let http = URLSessionHTTPClient(userAgent: userAgent)

        return AccountServices(
            store: AccountStore(fileURL: .applicationSupportDirectory.appending(path: "Accounts.json")),
            preservedFiles: PreservedFilesStore(fileURL: .applicationSupportDirectory.appending(path: "PreservedFiles.json")),
            accountsToRevoke: AccountStore(fileURL: .applicationSupportDirectory.appending(path: "AccountsToRevoke.json")),
            passwords: KeychainPasswordStore(service: identifier),
            // The name is fixed in the engine.
            folders: DomainService(
                supportDirectory: container.appending(path: "File Provider Domains"),
                removalsDirectory: container.appending(path: "Removals")
            ),
            ignoredPatterns: EngineConnection.bundledIgnorePatterns,
            server: { ServerAPI(server: $0, loginName: $1, password: $2, http: http) },
            engine: { EngineConnection(domain: $0, receiver: EngineReceiver(events: $1)) },
            savedDeletionWarning: {
                (UserDefaults.standard.object(forKey: "deletionWarning") as? Int).flatMap(DeletionWarning.init) ?? .standard
            },
            saveDeletionWarning: { UserDefaults.standard.set($0.rawValue, forKey: "deletionWarning") },
            wipes: WipeStore(fileURL: .applicationSupportDirectory.appending(path: "Wipes.json")),
            openPushSocket: { url throws(ServerError) in
                URLSessionPushSocket(url: url, userAgent: userAgent)
            },
            systemSleep: { SystemSleep.changes() },
            seenShares: SeenShares(fileURL: .applicationSupportDirectory.appending(path: "SeenShares.json")),
            notifier: SystemShareNotifier(),
            savedIsPaused: { UserDefaults.standard.bool(forKey: "syncPaused") },
            saveIsPaused: { UserDefaults.standard.set($0, forKey: "syncPaused") }
        )
    }
}
