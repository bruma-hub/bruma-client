//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

public class IgnoredFilesMatcher {
    private let logger: FileProviderLogger
    private let regexes: [NSRegularExpression]
    private let ownRegexes: [NSRegularExpression]

    /// The app repeats each pattern the user added in a line with this mark, which matches nothing by itself.
    private static let ownMark = "#own:"

    private static func patternToRegex(_ pattern: String, wildcardsMatchSlash: Bool) -> String {
        var trimmed = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return "a^" }
        if trimmed.hasPrefix("]") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return "a^" }

        var regex = ""
        var i = trimmed.startIndex

        let hasSlash = trimmed.contains("/")

        while i < trimmed.endIndex {
            let c = trimmed[i]
            switch c {
                case "*":
                    let next = trimmed.index(after: i)
                    if next < trimmed.endIndex, trimmed[next] == "*" {
                        regex.append(wildcardsMatchSlash ? ".*" : ".*")
                        i = trimmed.index(after: next)
                    } else {
                        regex.append(wildcardsMatchSlash ? ".*" : "[^/]*")
                        i = next
                    }
                case "?":
                    regex.append(wildcardsMatchSlash ? "." : "[^/]")
                    i = trimmed.index(after: i)
                case ".", "[", "]", "(", ")", "{", "}", "+", "^", "$", "|", "\\":
                    regex.append("\\\(c)")
                    i = trimmed.index(after: i)
                default:
                    regex.append(c)
                    i = trimmed.index(after: i)
            }
        }

        return hasSlash ? "^\(regex)$" : "(^|/)" + regex + "$"
    }

    public init(ignoreList: [String], wildcardsMatchSlash: Bool = false, log: any FileProviderLogging) {
        logger = FileProviderLogger(category: "IgnoredFilesMatcher", log: log)
        // Only the number: a pattern the user added can name a file.
        logger.debug("Initializing with \(ignoreList.count) ignore patterns.")

        func compiled(_ patterns: [String]) -> [NSRegularExpression] {
            patterns
                // A file name can arrive with its accents apart, and a typed pattern has them composed.
                .map { Self.patternToRegex($0.precomposedStringWithCanonicalMapping, wildcardsMatchSlash: wildcardsMatchSlash) }
                .compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
        }
        regexes = compiled(ignoreList)
        ownRegexes = compiled(ignoreList.filter { $0.hasPrefix(Self.ownMark) }.map { String($0.dropFirst(Self.ownMark.count)) })
    }

    func isExcluded(_ relativePath: String) -> Bool {
        matches(relativePath, regexes)
    }

    /// Whether a pattern the user added names it.
    func isOwn(_ relativePath: String) -> Bool {
        matches(relativePath, ownRegexes)
    }

    private func matches(_ relativePath: String, _ regexes: [NSRegularExpression]) -> Bool {
        let relativePath = relativePath.precomposedStringWithCanonicalMapping
        for regex in regexes {
            let range = NSRange(location: 0, length: relativePath.utf16.count)
            if regex.firstMatch(in: relativePath, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }
}
