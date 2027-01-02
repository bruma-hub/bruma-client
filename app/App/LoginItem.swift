// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Observation
import OSLog
import ServiceManagement

/// The part of macOS that starts the app with the Mac; replaced in tests.
@MainActor protocol LoginService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginService {}

/// "Open at login", as macOS has it. The user can change it in System Settings too.
@MainActor @Observable final class LoginItem {
    /// A Debug build would register the path it was built at, and a test copy would start with the Mac.
    let isAvailable: Bool
    /// Whether the app will start at the next login. One that waits for approval will not.
    private(set) var isOn = false

    @ObservationIgnored private let service: any LoginService
    @ObservationIgnored private let openSystemSettings: () -> Void

    init(service: any LoginService, isAvailable: Bool, openSystemSettings: @escaping () -> Void) {
        self.service = service
        self.isAvailable = isAvailable
        self.openSystemSettings = openSystemSettings
        refresh()
    }

    func refresh() {
        isOn = service.status == .enabled
    }

    func set(_ on: Bool) {
        guard isAvailable else { return }
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "LoginItem")
                .error("Could not change opening at login: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
        }
        refresh()
        // Also after an error: macOS refuses to register what the user turned off there.
        if on, service.status == .requiresApproval { openSystemSettings() }
    }
}
