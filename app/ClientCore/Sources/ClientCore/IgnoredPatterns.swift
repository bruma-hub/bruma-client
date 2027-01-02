// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The names of files and folders that are not uploaded while new: the app's own list and what the person added.
public struct IgnoredPatterns: Equatable, Sendable {
    public enum Refusal: Sendable {
        case empty, duplicate, notAName, matchesEverything

        public var message: String {
            switch self {
                case .empty: "Enter a pattern."
                case .duplicate: "This pattern is already in the list."
                case .notAName: "A pattern is a name: it has no “/” and does not start with “#” or “]”."
                case .matchesEverything: "A pattern needs more than “*”, “?” and dots."
            }
        }
    }

    public let builtIn: [String]
    public private(set) var added: [String] = []
    public var all: [String] { builtIn + added }
    /// What the engine is told: the list, and the person's own once more, marked in lines that match nothing.
    public var sent: [String] { all + added.map { "#own:" + $0 } }

    /// A saved addition which would be refused now is left out.
    public init(builtIn: [String], added: [String]) {
        self.builtIn = builtIn
        for pattern in added { _ = add(pattern) }
    }

    public mutating func add(_ pattern: String) -> Refusal? {
        let pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if pattern.isEmpty { return .empty }
        // The engine takes "#" for a comment and drops a leading "]", and "/" would make the pattern a path.
        if pattern.hasPrefix("#") || pattern.hasPrefix("]") || pattern.contains("/")
            || pattern.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        {
            return .notAName
        }
        if pattern.allSatisfy({ "*?.".contains($0) }) { return .matchesEverything }
        // The engine does not tell upper from lower case.
        if all.contains(where: { Self.matched($0).caseInsensitiveCompare(pattern) == .orderedSame }) { return .duplicate }
        added.append(pattern)
        return nil
    }

    public mutating func remove(_ pattern: String) {
        added.removeAll { $0 == pattern }
    }

    /// As a list shows it: without the engine's mark, and with a control character written out.
    public static func shown(_ pattern: String) -> String {
        matched(pattern).replacingOccurrences(of: "\r", with: "\\r")
    }

    private static func matched(_ pattern: String) -> String {
        pattern.hasPrefix("]") ? String(pattern.dropFirst()) : pattern
    }
}
