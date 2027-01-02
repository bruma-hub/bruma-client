// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import OSLog
import ServiceManagement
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

    /// Removing the icon from the menu bar turns the switch in General off.
    @AppStorage(LaunchWindows.menuBarKey) private var showsMenuBar = true

    var body: some Scene {
        MenuBarExtra(isInserted: $showsMenuBar) {
            LiveStatusPanel(
                model: delegate.model, activity: delegate.activity, report: delegate.report, request: delegate.request,
                selection: delegate.selection, updates: delegate.updates
            )
        } label: {
            MenuBarLabel(model: delegate.model).capturesWindowActions(delegate.opener)
        }
        .menuBarExtraStyle(.window)

        Window("Sync Status", id: "sync-status") {
            LiveSyncStatus(model: delegate.model, activity: delegate.activity, report: delegate.report, request: delegate.request).showsInDock()
        }
        .commands { AppCommands(report: delegate.report, opener: delegate.opener, updates: delegate.updates) }
        .defaultSize(width: 520, height: 380)
        .keyboardShortcut("0")
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Add Account", id: "add-account") {
            AddAccountWindow(model: delegate.model, flow: delegate.addAccount, request: delegate.request, login: delegate.login).showsInDock()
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

        Window(RemovalResultView.windowTitle, id: "removal-result") {
            LiveRemovalResult(removal: delegate.removal).showsInDock()
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView(
                model: delegate.model, removal: delegate.removal, selection: delegate.selection, request: delegate.request, login: delegate.login,
                report: delegate.report, updates: delegate.updates
            ).showsInDock().capturesWindowActions(delegate.opener)
        }
    }
}

private struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        let state = model.state
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? ""
        Image(systemName: StatusText.symbol(state))
            .accessibilityLabel("\(name): \(StatusText.title(state))")
    }
}

/// The commands of the menu bar. SwiftUI builds them also while no window is open, which gives the opener its actions.
private struct AppCommands: Commands {
    let report: ReportModel
    let opener: WindowOpener
    let updates: Updates
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        // Later, because this is during an update of the scenes.
        let _ = Task { [opener, actions = WindowOpener.Actions(openWindow, openSettings)] in opener.capture(actions) }
        CommandGroup(after: .appInfo) {
            if updates.isAvailable {
                Button("Check for Updates…") { updates.check() }
            }
        }
        CommandGroup(replacing: .help) { ReportCommand(model: report) }
    }
}

private struct CapturesWindowActions: ViewModifier {
    let opener: WindowOpener
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear { opener.capture(WindowOpener.Actions(openWindow, openSettings)) }
    }
}

private extension View {
    func capturesWindowActions(_ opener: WindowOpener) -> some View { modifier(CapturesWindowActions(opener: opener)) }
}

private extension WindowOpener.Actions {
    @MainActor init(_ openWindow: OpenWindowAction, _ openSettings: OpenSettingsAction) {
        self.init(
            openWindow: { window in
                switch window {
                    case .addAccount: openWindow(id: "add-account")
                    case .syncStatus: openWindow(id: "sync-status")
                    case .removalResult: openWindow(id: "removal-result")
                    case .settings: openSettings()
                }
            },
            openSettings: { openSettings() }
        )
    }
}

extension WindowOpener {
    static func live() -> WindowOpener {
        WindowOpener {
            // The Settings command of the app menu.
            guard let menu = NSApp.mainMenu?.items.first?.submenu else { return }
            menu.update()
            if let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) { menu.performActionForItem(at: index) }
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
        }
        // Also when macOS answers after all, which takes the message back.
        .onChange(of: removal.results.isEmpty) { _, isEmpty in
            if isEmpty { dismissWindow(id: "removal-result") }
        }
    }
}

private struct LiveStatusPanel: View {
    let model: AppModel
    let activity: ActivityModel
    let report: ReportModel
    let request: AddAccountRequest
    let selection: SettingsSelection
    let updates: Updates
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
            checkForUpdates: updates.isAvailable ? {
                leavePanel()
                updates.check()
            } : nil,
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
    lazy var activity: ActivityModel = ActivityModel(model: model, updates: { [weak self] in self?.updates })
    lazy var relaunchGate: RelaunchGate = RelaunchGate.live(model: model, removal: removal, activity: activity)
    lazy var updates: Updates = Updates.live(gate: relaunchGate)
    lazy var report = ReportModel(model: model, sources: .live())
    lazy var removal = AccountRemoval(model: model)
    let selection = SettingsSelection()
    let login = LoginItem.live()
    let opener = WindowOpener.live()
    lazy var addAccount = AddAccountModel(
        flow: LoginFlow(http: URLSessionHTTPClient(userAgent: EngineConnection.userAgent)),
        open: { NSWorkspace.shared.open($0) }
    )
    private var lock: InstanceLock?
    private var shareResponses: ShareResponses?

    /// Copies of files an earlier run made to replace one, and did not delete because it ended in between.
    private static func deleteLeftoverCopies() {
        let items = (try? FileManager.default.contentsOfDirectory(at: .temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        for item in items where UUID(uuidString: item.lastPathComponent) != nil {
            try? FileManager.default.removeItem(at: item)
        }
    }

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
            Self.deleteLeftoverCopies()
        } catch {
            // Not a reason to stay closed: the list is also checked before each save.
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "ClientApp")
                .error("Could not lock the account list: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        // Before launching ends, so that a click on a notification that started the app arrives.
        shareResponses = ShareResponses(
            show: { [model] target in await model.show(target) }, showWaiting: { [weak self] in self?.show([.syncStatus]) },
            signIn: { [weak self] account in self?.signIn(account) }
        )
        #if DEBUG
            DebugRequests.answer(with: model)
        #endif
        updates.start()
        Task { await model.start() }
        let isLoginLaunch = Self.isLoginLaunch
        Task { await openAtLaunch(isLoginLaunch: isLoginLaunch) }
        Task { await openRemovalResults() }
        Task { await sayWhatWaits() }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows: Bool) -> Bool {
        let windows = LaunchWindows.atReopen(
            hasVisibleWindows: hasVisibleWindows, hasAccounts: hasAccounts,
            showsMenuBar: LaunchWindows.showsMenuBar(in: .standard), isWaiting: isWaiting
        )
        show(windows)
        return windows.isEmpty
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        guard relaunchGate.mustAskBeforeQuit else { return .terminateNow }
        Task { NSApp.reply(toApplicationShouldTerminate: await relaunchGate.mayQuit()) }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { false }

    private static var isLoginLaunch: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// While the accounts are not read, none is taken to be missing.
    private var hasAccounts: Bool { !model.isLoaded || !model.sessions.isEmpty }

    private var isWaiting: Bool { StatusText.tint(model.state) == .yellow }

    /// - Parameter isAskedFor: The person opened the app or a notification, so the window may take the keyboard.
    private func show(_ windows: [LaunchWindow], isAskedFor: Bool = true) {
        for window in windows {
            if window == .addAccount { request.ask() }
            if isAskedFor { AppPresence.live.show { opener.open(window) } } else { opener.open(window) }
        }
    }

    private func openAtLaunch(isLoginLaunch: Bool) async {
        func windows() -> [LaunchWindow] {
            LaunchWindows.atLaunch(
                hasAccounts: hasAccounts, showsMenuBar: LaunchWindows.showsMenuBar(in: .standard),
                isLoginLaunch: isLoginLaunch, isWaiting: isWaiting
            )
        }
        // The accounts can stay unread for long, and the app must be reachable meanwhile.
        for await isDecided in Observations({ [model] in model.isLoaded || model.startupProblem != nil }) where isDecided { break }
        if !model.isLoaded {
            show(windows(), isAskedFor: !isLoginLaunch)
            for await isLoaded in Observations({ [model] in model.isLoaded }) where isLoaded { break }
            if hasAccounts { return }
        }
        // Not if Add Account was asked for already.
        guard windows() != [.addAccount] || request.number == 0 else { return }
        show(windows(), isAskedFor: !isLoginLaunch)
    }

    private func openRemovalResults() async {
        var shown = ShownResults()
        // The same identifiers can be reported again, also after the window was closed.
        for await results in Observations({ [removal] in removal.results.map(\.id) }) where shown.isDue(results) {
            opener.open(.removalResult)
            // Opened by Bruma itself, perhaps while the user types elsewhere.
            NSApp.unhideWithoutActivation()
        }
    }

    private func sayWhatWaits() async {
        for await state in Observations({ [model] in model.attention }) {
            await model.announce(state)
        }
    }

    private func signIn(_ account: UUID) {
        request.ask(toSignIn: account)
        AppPresence.live.show { opener.open(.addAccount) }
    }
}

extension LoginItem {
    static func live() -> LoginItem {
        #if DEBUG
            let isAvailable = false
        #else
            let isAvailable = true
        #endif
        return LoginItem(service: SMAppService.mainApp, isAvailable: isAvailable, openSystemSettings: { SystemSettings.openFileProviders() })
    }
}

extension Updates {
    static func live(gate: RelaunchGate) -> Updates {
        #if DEBUG
            let isDebug = true
        #else
            let isDebug = false
        #endif
        let info = Bundle.main.infoDictionary
        return Updates(
            feed: info?["SUFeedURL"] as? String ?? "", publicKey: info?["SUPublicEDKey"] as? String ?? "", isDebug: isDebug,
            make: { SparkleUpdater(gate: gate) }
        )
    }
}

extension RelaunchGate {
    static func live(model: AppModel, removal: AccountRemoval, activity: ActivityModel) -> RelaunchGate {
        RelaunchGate(
            isAsking: {
                // An alert or a sheet, a removal or rebuild under way, its result, or an answer being carried out.
                NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
                    || removal.asking != nil || removal.removing != nil || removal.rebuilding != nil || !removal.results.isEmpty
                    || !activity.busy.isEmpty
            },
            uploads: {
                // A folder that is not turned on has no engine, and nothing of it is uploaded.
                let sessions = model.sessions.filter(\.status.isFolderEnabled)
                return await Uploads.read(sessions.map { session in { try await session.pendingActions.changes() } })
            },
            installsNow: { uploads, isQuitting in
                let alert = NSAlert()
                alert.messageText = uploads == .running ? "Files are still being uploaded." : "Bruma cannot tell whether files are being uploaded."
                let effect = "Installing the update now can interrupt an upload."
                if isQuitting {
                    alert.informativeText = "Quitting installs the update. \(effect)"
                    alert.addButton(withTitle: "Cancel")
                    alert.addButton(withTitle: "Quit and Update")
                } else {
                    let wait = uploads == .running ? "they are done" : "it knows that none is running"
                    alert.informativeText = "Bruma can restart and update when \(wait). \(effect)"
                    alert.addButton(withTitle: "Wait")
                    alert.addButton(withTitle: "Update Now")
                }
                AppPresence.live.activate()
                return alert.runModal() == .alertSecondButtonReturn
            },
            saysToAnswerFirst: {
                let alert = NSAlert()
                alert.messageText = "An update is waiting to be installed."
                alert.informativeText = "Quitting installs it. Answer the open question about your files first."
                AppPresence.live.activate()
                alert.runModal()
            }
        )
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
            savedAddedPatterns: { UserDefaults.standard.stringArray(forKey: "ignoredPatterns") ?? [] },
            saveAddedPatterns: { UserDefaults.standard.set($0, forKey: "ignoredPatterns") },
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
