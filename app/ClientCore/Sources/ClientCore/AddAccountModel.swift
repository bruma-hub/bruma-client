// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Observation

/// The steps of the Add Account window up to the account: the address, then the sign-in in the browser.
@MainActor @Observable public final class AddAccountModel {
    public enum Phase: Equatable, Sendable {
        case address, browser
        case added(UUID)
    }

    public var address = ""
    public private(set) var phase = Phase.address
    /// Why the last attempt ended, to be shown under the address.
    public private(set) var message: String?
    /// The server limits attempts while the sign-in is waited for, which goes on.
    public private(set) var isThrottled = false
    public var isServerFixed: Bool { fixedServer != nil }
    public var canOpenBrowser: Bool { loginURL != nil }

    // The server gives up a sign-in after this long, and then answers as if it were still waiting.
    nonisolated static let deadline = Duration.seconds(1200)

    @ObservationIgnored private let flow: LoginFlow
    @ObservationIgnored private let open: (URL) -> Void
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var finish: (@MainActor (LoginResult) async throws -> UUID)?
    @ObservationIgnored private var attempt: Task<Void, Never>?
    @ObservationIgnored private var run = 0
    private var loginURL: URL?
    private var fixedServer: URL?

    public init(
        flow: LoginFlow, open: @escaping (URL) -> Void,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.flow = flow
        self.open = open
        self.sleep = sleep
    }

    /// - Parameters:
    ///   - server: The one of the account that signs in again; nil for a new account.
    ///   - finish: Adds or updates the account and returns its identifier.
    public func prepare(server: URL?, finish: @escaping @MainActor (LoginResult) async throws -> UUID) {
        cancel()
        fixedServer = server
        address = server?.absoluteString ?? ""
        self.finish = finish
    }

    public func submit() {
        guard phase == .address, let finish else { return }
        message = nil
        let server: URL
        do {
            // A stored address is not read as a typed one, which may be a page address.
            server = try fixedServer ?? ServerAddress.parse(address)
        } catch {
            message = Self.text(for: error)
            return
        }
        phase = .browser
        run += 1
        let run = run
        attempt = Task {
            do {
                let result = try await signIn(to: server, in: run)
                // Also when cancelled, because only the account logic revokes the new password.
                let id = try await finish(result)
                if run == self.run { end(.added(id)) }
            } catch {
                // Cancelled by the user, it is another run by now.
                guard run == self.run else { return }
                end(.address, message: Self.text(for: error))
            }
        }
    }

    public func openBrowserAgain() {
        if let loginURL { open(loginURL) }
    }

    /// Stops waiting for the browser. What was added stays.
    public func cancel() {
        run += 1
        attempt?.cancel()
        end(.address)
    }

    private func end(_ phase: Phase, message: String? = nil) {
        attempt = nil
        loginURL = nil
        isThrottled = false
        self.phase = phase
        self.message = message
    }

    private struct TimedOut: LocalizedError {
        var errorDescription: String? { "The sign-in took too long. Start it again." }
    }

    private func signIn(to server: URL, in run: Int) async throws -> LoginResult {
        try await flow.requireSupportedVersion(of: server)
        let session = try await flow.start(server: server)
        try Task.checkCancellation()
        guard run == self.run else { throw CancellationError() }
        guard ["http", "https"].contains(session.loginURL.scheme?.lowercased()) else { throw ServerError.insecureRedirect }
        loginURL = session.loginURL
        open(session.loginURL)

        let throttled: @Sendable (Bool) async -> Void = { [weak self] in await self?.setThrottled($0, in: run) }
        let poll = Task { [flow] in try await flow.waitForSignIn(session, throttled: throttled) }
        let timer = Task { [sleep] in
            try await sleep(Self.deadline)
            poll.cancel()
        }
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler { try await poll.value } onCancel: { poll.cancel() }
        } catch is CancellationError where !Task.isCancelled {
            if isThrottled { throw ServerError.throttled(retryAfter: nil) }
            throw TimedOut()
        }
    }

    private func setThrottled(_ value: Bool, in run: Int) {
        if run == self.run { isThrottled = value }
    }

    private static func text(for error: any Error) -> String {
        switch error {
            case ServerAddressError.invalid: "This is not a server address."
            case ServerAddressError.notSecure: "Use an address that begins with https://."
            case ServerError.unreachable: "The server could not be reached. Check the address and your connection."
            case ServerError.unavailable: "The server is not available right now. Try again later."
            case ServerError.unauthorized: "The server refused the sign-in. Try again."
            case ServerError.throttled: "The server is limiting sign-in attempts. Wait a few minutes, then try again."
            case ServerError.unexpectedResponse: "This does not look like a Nextcloud server. Check the address."
            case ServerError.insecureRedirect: "The server sent the sign-in to an address that is not secure."
            case ServerError.termsRequired: "Accept the new terms of service in your browser, then try again."
            case let ServerError.unsupportedVersion(version):
                "This server runs Nextcloud \(version). Bruma needs Nextcloud \(ServerVersion.oldestSupported) or later."
            default: ActionMessage.text(for: error)
        }
    }
}
