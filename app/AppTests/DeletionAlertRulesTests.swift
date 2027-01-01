// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

/// The rules of the deletion alert, as `project.yml` declares them, over dictionaries which stand in for what macOS
/// gives a rule. That macOS reads them the same way takes a live check.
@Suite("Deletion alert rules")
struct DeletionAlertRulesTests {
    private struct Rule {
        let condition: String
        var title = ""
        var button = ""
    }

    private let rules: [Rule]

    init() throws {
        let project = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "project.yml")
        var rules: [Rule] = []
        var isTitle = false
        for line in try String(contentsOf: project, encoding: .utf8).split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("- ActivationRule: ") {
                // Without the quotes YAML needs.
                rules.append(Rule(condition: String(line.dropFirst("- ActivationRule: ".count).dropFirst().dropLast())))
            } else if line == "LocalizedTitle:" {
                isTitle = true
            } else if isTitle, line.hasPrefix("NSStringFormat: ") {
                rules[rules.count - 1].title = String(line.dropFirst("NSStringFormat: ".count).dropFirst().dropLast())
                isTitle = false
            } else if line.hasPrefix("LocalizedRecoveryOptions: { Continue: ") {
                rules[rules.count - 1].button = String(line.dropFirst("LocalizedRecoveryOptions: { Continue: ".count).prefix { $0 != "," })
            }
        }
        self.rules = rules
    }

    /// The alerts for a selection, one per rule which an item of it matches. `below` has the file count of each folder
    /// and nil for each file. `limits` has the limit each item inherits, where they are not all the one of `warning`.
    private func alerts(_ action: String = "Delete", below: [Int?] = [nil], warning: DeletionWarning = .above100, limits: [Int?]? = nil) -> [String] {
        let limits = limits ?? Array(repeating: warning.rawValue, count: below.count)
        return rules.filter { rule in
            let predicate = NSPredicate(format: rule.condition)
            return zip(below, limits).contains { count, limit in
                var item: [String: Any] = ["inheritedUserInfo": limit.map { ["deletionThreshold.inherited": $0] } ?? [:]]
                item["userInfo"] = count.map { ["fileCount": $0] } ?? [:]
                return predicate.evaluate(with: ["action": action, "sourceItemsCount": below.count, "sourceItem": item])
            }
        }.map(\.title)
    }

    private func files(_ count: Int) -> [Int?] { Array(repeating: nil, count: count) }

    @Test func aSelectionAboveTheLimitIsNotCounted() {
        #expect(alerts(below: files(100)) == [])
        #expect(alerts(below: files(101)) == ["Delete the selected items?"])
        #expect(alerts("Trash", below: files(101)) == ["Move the selected items to the Trash?"])
    }

    @Test func oneFolderWithMoreFilesThanTheLimitIsNamed() {
        #expect(alerts(below: [100]) == [])
        #expect(alerts(below: [101]) == ["Delete “%@”?"])
        #expect(alerts("Trash", below: [101]) == ["Move “%@” to the Trash?"])
    }

    @Test(arguments: [[101, nil, nil], [101, 101, nil]] as [[Int?]])
    func largeFoldersAmongFewItemsAskOnce(below: [Int?]) {
        #expect(alerts(below: below) == ["Delete the selected items?"])
        #expect(alerts("Trash", below: below) == ["Move the selected items to the Trash?"])
    }

    @Test func itemsWithDifferentLimitsAskOnce() {
        let limits: [Int?] = Array(repeating: 10, count: 20) + Array(repeating: 100, count: 5)

        #expect(alerts(below: files(25), limits: limits) == ["Delete the selected items?"])
    }

    @Test func anItemWithoutALimitIsComparedWith100() {
        #expect(alerts(below: files(100), limits: Array(repeating: nil, count: 100)) == [])
        #expect(alerts(below: files(101), limits: Array(repeating: nil, count: 101)) == ["Delete the selected items?"])
        #expect(alerts(below: [100], limits: [nil]) == [])
        #expect(alerts("Trash", below: [101], limits: [nil]) == ["Move “%@” to the Trash?"])
    }

    @Test func alwaysAsksAlsoForOneFileAndAnEmptyFolder() {
        #expect(alerts(warning: .always) == ["Delete “%@”?"])
        #expect(alerts(below: [0], warning: .always) == ["Delete “%@”?"])
        #expect(alerts(below: [nil, 1], warning: .always) == ["Delete the selected items?"])
    }

    @Test func neverDoesNotAsk() {
        #expect(alerts(below: files(1000) + [1_000_000], warning: .never) == [])
    }

    @Test(arguments: ["Move", "Rename", "MoveOut", "Copy", "ExcludeFromSync"])
    func otherActionsAreNotAsked(action: String) {
        #expect(alerts(action, below: files(101), warning: .always) == [])
    }

    @Test func onlyDeletingForGoodSaysDelete() {
        #expect(rules.count == 4)
        for rule in rules {
            let isTrash = rule.condition.hasPrefix("action == \"Trash\"")
            #expect(rule.button == (isTrash ? "Move to Trash" : "Delete"))
            #expect(rule.title.contains("Trash") == isTrash)
            #expect(rule.title.contains("Delete") != isTrash)
        }
    }
}
