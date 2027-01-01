// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

extension AppPresence {
    static let live = AppPresence(
        setDockIcon: { NSApp.setActivationPolicy($0 ? .regular : .accessory) },
        // `activate()` only asks, and macOS can leave a full-screen app of another in front.
        takeKeyboard: { NSApp.activate(ignoringOtherApps: true) }
    )
}

private struct DockPresence: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { AppPresence.live.windowAppeared() }
            .onDisappear { AppPresence.live.windowDisappeared() }
    }
}

extension View {
    func showsInDock() -> some View { modifier(DockPresence()) }
}
