// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation

enum LaunchWindow: Equatable {
    case addAccount, settings, syncStatus, removalResult
}

/// What opens by itself. Without its menu bar icon the app has nothing else to be reached by.
enum LaunchWindows {
    static let menuBarKey = "showsMenuBarIcon"

    static func showsMenuBar(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: menuBarKey) as? Bool ?? true
    }

    /// - Parameter isWaiting: Something waits for the person.
    static func atLaunch(hasAccounts: Bool, showsMenuBar: Bool, isLoginLaunch: Bool, isWaiting: Bool) -> [LaunchWindow] {
        if !hasAccounts { return [.addAccount] }
        return showsMenuBar || isLoginLaunch ? [] : opened(isWaiting: isWaiting)
    }

    /// When the app is opened while it runs.
    static func atReopen(hasVisibleWindows: Bool, hasAccounts: Bool, showsMenuBar: Bool, isWaiting: Bool) -> [LaunchWindow] {
        if hasVisibleWindows || showsMenuBar { return [] }
        return hasAccounts ? opened(isWaiting: isWaiting) : [.addAccount]
    }

    /// The last is in front. Settings does not show what waits.
    private static func opened(isWaiting: Bool) -> [LaunchWindow] {
        isWaiting ? [.settings, .syncStatus] : [.settings]
    }
}

/// The window of removal results opens when there is a new one, not again for those it showed.
struct ShownResults {
    private var last: [UUID] = []

    mutating func isDue(_ results: [UUID]) -> Bool {
        defer { last = results }
        return !results.isEmpty && results != last
    }
}

/// Opens windows for what has no view of its own, also while the app has no window and no menu bar icon.
@MainActor final class WindowOpener {
    struct Actions {
        let openWindow: @MainActor (LaunchWindow) -> Void
        let openSettings: @MainActor () -> Void
    }

    private let openSettingsByMenu: () -> Void
    private var actions: Actions?
    private var waiting: [LaunchWindow] = []

    init(openSettingsByMenu: @escaping () -> Void) {
        self.openSettingsByMenu = openSettingsByMenu
    }

    /// From any part of the scenes that SwiftUI gives the actions to.
    func capture(_ actions: Actions) {
        self.actions = actions
        let due = waiting
        waiting = []
        due.forEach(open)
    }

    func open(_ window: LaunchWindow) {
        guard let actions else {
            // The Settings window can be opened without them, and brings them.
            if window != .settings, !waiting.contains(window) { waiting.append(window) }
            openSettingsByMenu()
            return
        }
        if window == .settings { actions.openSettings() } else { actions.openWindow(window) }
    }
}
