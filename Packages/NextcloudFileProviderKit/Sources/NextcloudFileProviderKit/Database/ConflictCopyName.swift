//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

/// Names for conflict copies.
enum ConflictCopyName {
    static func key(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Choose a name that fits the 255-byte filename limit and avoids both stored and listed sibling names.
    static func make(_ original: String, reserving occupied: Set<String>) -> String {
        var attempt = 1
        while occupied.contains(key(name(of: original, attempt: attempt))) { attempt += 1 }
        return name(of: original, attempt: attempt)
    }

    private static func name(of original: String, attempt: Int) -> String {
        let parts = original as NSString
        let fileExtension = parts.pathExtension
        let maximumNameBytes = 255
        let label = attempt == 1 ? " (conflicted copy)" : " (conflicted copy \(attempt))"
        var stem = parts.deletingPathExtension
        var suffix = fileExtension.isEmpty ? "" : ".\(fileExtension)"
        while stem.utf8.count + label.utf8.count + suffix.utf8.count > maximumNameBytes {
            if stem.isEmpty {
                suffix.removeLast()
            } else {
                stem.removeLast()
            }
        }
        return stem + label + (suffix == "." ? "" : suffix)
    }

    /// Whether ``make(_:reserving:)`` can have made a name for this file.
    static func isName(_ name: String, ofCopyOf original: String) -> Bool {
        // The last label, because the file can be a copy itself.
        guard let label = name.range(of: " (conflicted copy", options: .backwards) else { return false }
        let number = name[label.upperBound...].prefix { $0 != ")" }
        guard !number.isEmpty else { return name == self.name(of: original, attempt: 1) }
        return Int(number.dropFirst()).map { $0 > 1 && name == self.name(of: original, attempt: $0) } ?? false
    }
}
