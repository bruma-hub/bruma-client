// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import OSLog
import ServiceManagement
import SwiftUI

struct AddAccountActions {
    var submit: () -> Void = {}
    var openBrowserAgain: () -> Void = {}
    var openFinder: () -> Void = {}
    var showInFinder: () -> Void = {}
    var cancel: () -> Void = {}
    var done: () -> Void = {}
}

struct AddAccountView: View {
    enum Step { case server, browser, turnOnFolder, finished }

    let step: Step
    @Binding var address: String
    var message: String?
    var isServerFixed = false
    var canOpenBrowser = true
    var isThrottled = false
    /// Nil where the question is not asked.
    var opensAtLogin: Binding<Bool>?
    var canOpenAtLogin = true
    var actions = AddAccountActions()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch step {
                case .server: serverStep
                case .browser: browserStep
                case .turnOnFolder: folderStep
                case .finished: finishedStep
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    @ViewBuilder private var serverStep: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Server address").accessibilityHidden(true)
            TextField("Server address", text: $address, prompt: Text("cloud.example.com"))
                .labelsHidden()
                .disabled(isServerFixed)
            if let message {
                Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Text("You’ll sign in with your web browser.").font(.callout).foregroundStyle(.secondary)
        }
        HStack {
            Spacer()
            Button("Cancel", role: .cancel, action: actions.cancel).keyboardShortcut(.cancelAction)
            Button("Continue", action: actions.submit).keyboardShortcut(.defaultAction).disabled(address.isEmpty)
        }
    }

    @ViewBuilder private var browserStep: some View {
        HStack {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text("Finish signing in in your browser.")
        }
        if isThrottled {
            Text("The server is limiting attempts. Bruma will try again.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Spacer()
            Button("Cancel", role: .cancel, action: actions.cancel).keyboardShortcut(.cancelAction)
            Button("Open Browser Again", action: actions.openBrowserAgain).disabled(!canOpenBrowser)
        }
    }

    @ViewBuilder private var folderStep: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Turn on the folder in Finder").font(.headline)
            Text("Select \(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "") under Locations, then click Enable.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Spacer()
            Button("Open Finder", action: actions.openFinder).keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var finishedStep: some View {
        Label("Your files are in Finder.", systemImage: "checkmark.circle.fill").font(.headline).symbolRenderingMode(.multicolor)
        if let opensAtLogin {
            Toggle("Open at login", isOn: opensAtLogin).disabled(!canOpenAtLogin)
        }
        HStack {
            Spacer()
            Button("Show in Finder", action: actions.showInFinder)
            Button("Done", action: actions.done).keyboardShortcut(.defaultAction)
        }
    }
}

/// What the Add Account window was last asked to do.
@MainActor @Observable final class AddAccountRequest {
    private(set) var number = 0
    /// Nil to add an account.
    private(set) var signingIn: UUID?

    func ask(toSignIn account: UUID? = nil) {
        signingIn = account
        number += 1
    }

    /// The window can be opened again without being asked, from the Window menu.
    func forget() {
        signingIn = nil
    }
}

/// The Add Account window of the running app.
struct AddAccountWindow: View {
    let model: AppModel
    let flow: AddAccountModel
    let request: AddAccountRequest
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var preparedRequest: Int?
    @State private var preparedSignIn: UUID?
    @State private var opensAtLogin = Self.canOpenAtLogin

    // A Debug build would register the path it was built at, and a test copy would start with the Mac.
    #if DEBUG
        private static let canOpenAtLogin = false
    #else
        private static let canOpenAtLogin = true
    #endif

    var body: some View {
        @Bindable var flow = flow
        AddAccountView(
            step: step, address: $flow.address, message: flow.message, isServerFixed: flow.isServerFixed,
            canOpenBrowser: flow.canOpenBrowser, isThrottled: flow.isThrottled, opensAtLogin: asksAboutLogin ? $opensAtLogin : nil,
            canOpenAtLogin: Self.canOpenAtLogin, actions: AddAccountActions(
                submit: { flow.submit() }, openBrowserAgain: { flow.openBrowserAgain() },
                openFinder: { showInFinder() },
                showInFinder: {
                    showInFinder()
                    close()
                },
                cancel: { close() }, done: { close() }
            )
        )
        // Over the title of the scene, which also names its command in the Window menu.
        .navigationTitle(StatusText.addAccountTitle(isSigningIn: request.signingIn != nil))
        .onAppear { prepare() }
        .onChange(of: request.number) { prepare() }
        // The person has just set up what notifications are about.
        .onChange(of: step) {
            if step == .finished, request.signingIn == nil { Task { await model.requestNotificationPermission() } }
        }
        .onDisappear {
            registerAtLogin()
            flow.cancel()
            preparedRequest = nil
            request.forget()
        }
    }

    private var session: AccountSession? {
        guard case let .added(id) = flow.phase else { return nil }
        return model.sessions.first { $0.id == id }
    }

    /// Reads the session now: closing the window resets the steps it is found by.
    private func showInFinder() {
        let session = session
        Task { await session?.showInFinder() }
    }

    private var step: AddAccountView.Step {
        switch flow.phase {
            case .address: .server
            case .browser: .browser
            // Only a new account's first folder may have to be turned on by the user.
            case .added: session?.isFolderEnabled == true ? .finished : .turnOnFolder
        }
    }

    private var asksAboutLogin: Bool { request.signingIn == nil && model.sessions.count == 1 }

    private func prepare() {
        guard preparedRequest != request.number else { return }
        // Asking again for what already waits for the browser must not end the wait.
        let isWaitedFor = preparedRequest != nil && flow.phase == .browser && preparedSignIn == request.signingIn
        preparedRequest = request.number
        preparedSignIn = request.signingIn
        if isWaitedFor { return }
        if let session = model.sessions.first(where: { $0.id == request.signingIn }) {
            flow.prepare(server: session.account.server) { [model] result in
                try await model.signInAgain(session, with: result)
                return session.id
            }
        } else {
            flow.prepare(server: nil) { [model] result in try await model.addAccount(from: result).id }
        }
    }

    /// However the window is closed after the account was added, the box the user saw counts.
    private func registerAtLogin() {
        if step == .finished, Self.canOpenAtLogin, asksAboutLogin, opensAtLogin {
            do {
                try SMAppService.mainApp.register()
            } catch {
                Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "AddAccount")
                    .error("Could not register to open at login: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func close() {
        dismissWindow(id: "add-account")
    }
}
