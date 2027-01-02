// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

@MainActor struct LaunchWindowsTests {
    @Test(arguments: [false, true], [false, true])
    func withoutAnAccountTheLaunchOpensAddAccount(showsMenuBar: Bool, isLoginLaunch: Bool) {
        let windows = LaunchWindows.atLaunch(hasAccounts: false, showsMenuBar: showsMenuBar, isLoginLaunch: isLoginLaunch, isWaiting: false)

        #expect(windows == [.addAccount])
    }

    @Test(arguments: [false, true])
    func withTheIconALaunchOpensNothing(isLoginLaunch: Bool) {
        #expect(LaunchWindows.atLaunch(hasAccounts: true, showsMenuBar: true, isLoginLaunch: isLoginLaunch, isWaiting: true) == [])
    }

    @Test func withoutTheIconALaunchByHandOpensSettings() {
        #expect(LaunchWindows.atLaunch(hasAccounts: true, showsMenuBar: false, isLoginLaunch: false, isWaiting: false) == [.settings])
        #expect(LaunchWindows.atLaunch(hasAccounts: true, showsMenuBar: false, isLoginLaunch: false, isWaiting: true) == [.settings, .syncStatus])
    }

    @Test func withoutTheIconALoginOpensNothing() {
        #expect(LaunchWindows.atLaunch(hasAccounts: true, showsMenuBar: false, isLoginLaunch: true, isWaiting: true) == [])
    }

    @Test func openingTheRunningAppWithoutTheIconShowsAWindow() {
        let reopen = { (hasAccounts: Bool, isWaiting: Bool) in
            LaunchWindows.atReopen(hasVisibleWindows: false, hasAccounts: hasAccounts, showsMenuBar: false, isWaiting: isWaiting)
        }

        #expect(reopen(true, false) == [.settings])
        #expect(reopen(true, true) == [.settings, .syncStatus])
        #expect(reopen(false, false) == [.addAccount])
    }

    @Test(arguments: [(true, false), (false, true), (true, true)])
    func openingTheRunningAppOpensNothingWithAWindowOrTheIcon(hasVisibleWindows: Bool, showsMenuBar: Bool) {
        let windows = LaunchWindows.atReopen(
            hasVisibleWindows: hasVisibleWindows, hasAccounts: true, showsMenuBar: showsMenuBar, isWaiting: true
        )

        #expect(windows == [])
    }

    @Test func theIconIsShownUntilItWasTurnedOff() throws {
        let suite = "LaunchWindowsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(LaunchWindows.showsMenuBar(in: defaults))

        defaults.set(false, forKey: LaunchWindows.menuBarKey)

        #expect(!LaunchWindows.showsMenuBar(in: defaults))
    }

    // MARK: - Opening without a view

    private final class Events {
        var all: [String] = []
    }

    private let events = Events()

    private func opener() -> WindowOpener {
        WindowOpener(openSettingsByMenu: { [events] in events.all.append("menu") })
    }

    private var actions: WindowOpener.Actions {
        WindowOpener.Actions(
            openWindow: { [events] in events.all.append("\($0)") }, openSettings: { [events] in events.all.append("settings") }
        )
    }

    @Test func opensWithTheActionsOfTheScenes() {
        let opener = opener()
        opener.capture(actions)

        opener.open(.removalResult)
        opener.open(.settings)

        #expect(events.all == ["removalResult", "settings"])
    }

    @Test func whatIsAskedBeforeTheActionsOpensOnceTheyCome() {
        let opener = opener()

        opener.open(.addAccount)
        #expect(events.all == ["menu"])

        opener.capture(actions)
        opener.capture(actions)

        #expect(events.all == ["menu", "addAccount"])
    }

    @Test func removalResultsOpenAWindowOnceEach() {
        var shown = ShownResults()
        let first = UUID()

        let due = [[], [first], [first], [first, UUID()]].map { shown.isDue($0) }

        #expect(due == [false, true, false, true])
    }

    @Test func settingsAskedByTheMenuIsNotOpenedAgain() {
        let opener = opener()

        opener.open(.settings)
        opener.capture(actions)

        #expect(events.all == ["menu"])
    }
}
