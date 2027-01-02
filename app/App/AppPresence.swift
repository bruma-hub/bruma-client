// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

/// The app has a Dock icon and a menu bar only while one of its windows is open, and takes the keyboard only for a click.
@MainActor final class AppPresence {
    private let setDockIcon: (Bool) -> Void
    private let takeKeyboard: () -> Void
    private var openWindows = 0

    init(setDockIcon: @escaping (Bool) -> Void, takeKeyboard: @escaping () -> Void) {
        self.setDockIcon = setDockIcon
        self.takeKeyboard = takeKeyboard
    }

    /// For a window the user asked for with a click.
    ///
    /// - Parameter leavePanel: Closes the status panel, if the click was in it.
    func show(leaving leavePanel: () -> Void = {}, _ open: () -> Void) {
        // Over a full-screen app the hidden panel otherwise stays the window that gets the keys.
        leavePanel()
        // The icon first: an app which changes to have one after it asked to be active can stay behind the others.
        setDockIcon(true)
        open()
        takeKeyboard()
    }

    /// For an alert or a panel the user asked for, which brings no window of its own.
    func activate() {
        takeKeyboard()
    }

    func windowAppeared() {
        openWindows += 1
        setDockIcon(true)
    }

    func windowDisappeared() {
        openWindows -= 1
        if openWindows == 0 { setDockIcon(false) }
    }
}
