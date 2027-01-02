// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum SettingsPane: String, Sendable {
    case general, accounts, advanced

    private static let key = "settingsPane"

    public static func saved(in defaults: UserDefaults) -> SettingsPane {
        defaults.string(forKey: key).flatMap(SettingsPane.init) ?? .general
    }

    public func save(in defaults: UserDefaults) { defaults.set(rawValue, forKey: Self.key) }
}
