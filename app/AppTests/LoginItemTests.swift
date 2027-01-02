// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ServiceManagement
import Testing

@MainActor struct LoginItemTests {
    /// Never the login items of the Mac the tests run on.
    private final class FakeService: LoginService {
        var status = SMAppService.Status.notRegistered
        var afterRegistering = SMAppService.Status.enabled
        var failsToRegister = false
        private(set) var registrations = 0
        private(set) var removals = 0

        func register() throws {
            registrations += 1
            status = afterRegistering
            if failsToRegister { throw Refused() }
        }

        func unregister() throws {
            removals += 1
            status = .notRegistered
        }
    }

    private final class Settings {
        var opened = 0
    }

    private let service = FakeService()
    private let settings = Settings()

    private func item(isAvailable: Bool = true) -> LoginItem {
        LoginItem(service: service, isAvailable: isAvailable, openSystemSettings: { [settings] in settings.opened += 1 })
    }

    @Test func turningOnRegisters() {
        let item = item()

        item.set(true)

        #expect(service.registrations == 1)
        #expect(item.isOn)
        #expect(settings.opened == 0)
    }

    @Test func turningOffUnregisters() {
        service.status = .enabled
        let item = item()
        #expect(item.isOn)

        item.set(false)

        #expect(service.removals == 1)
        #expect(!item.isOn)
    }

    @Test func aFailedRegistrationLeavesTheSwitchOff() {
        service.afterRegistering = .notRegistered
        service.failsToRegister = true
        let item = item()

        item.set(true)

        #expect(service.registrations == 1)
        #expect(!item.isOn)
        #expect(settings.opened == 0)
    }

    @Test(arguments: [false, true])
    func awaitingApprovalStaysOffAndOpensLoginItems(failsToRegister: Bool) {
        service.afterRegistering = .requiresApproval
        service.failsToRegister = failsToRegister
        let item = item()

        item.set(true)

        #expect(!item.isOn)
        #expect(settings.opened == 1)
    }

    @Test func refreshFollowsWhatSystemSettingsChanged() {
        let item = item()
        #expect(!item.isOn)

        service.status = .enabled
        item.refresh()
        #expect(item.isOn)

        service.status = .requiresApproval
        item.refresh()
        #expect(!item.isOn)
    }

    @Test func anUnavailableOneRegistersNothing() {
        let item = item(isAvailable: false)

        item.set(true)
        item.set(false)

        #expect(service.registrations == 0)
        #expect(service.removals == 0)
        #expect(!item.isOn)
    }
}
