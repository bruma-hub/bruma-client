// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Testing

struct IgnoredPatternsTests {
    private var patterns = IgnoredPatterns(builtIn: ["*.tmp", "].DS_Store"], added: [])

    @Test(arguments: [
        ("", IgnoredPatterns.Refusal.empty), ("  ", .empty),
        ("#a", .notAName), ("]a", .notAName), ("a/b", .notAName), ("a\nb", .notAName),
        ("*", .matchesEverything), ("*.*", .matchesEverything), ("?*", .matchesEverything), ("**", .matchesEverything),
        ("*.TMP", .duplicate), (".ds_store", .duplicate),
    ])
    mutating func refuses(pattern: String, because refusal: IgnoredPatterns.Refusal) {
        #expect(patterns.add(pattern) == refusal)
        #expect(patterns.added.isEmpty)
    }

    @Test mutating func addsATrimmedPatternOnce() {
        #expect(patterns.add("  *.log ") == nil)
        #expect(patterns.add("*.LOG") == .duplicate)

        #expect(patterns.added == ["*.log"])
        #expect(patterns.all == ["*.tmp", "].DS_Store", "*.log"])
    }

    @Test mutating func removingABuiltInPatternDoesNothing() {
        #expect(patterns.add("*.log") == nil)

        patterns.remove("*.tmp")
        #expect(patterns.all == ["*.tmp", "].DS_Store", "*.log"])

        patterns.remove("*.log")
        #expect(patterns.added.isEmpty)
    }

    @Test func aSavedAdditionWhichWouldBeRefusedIsLeftOut() {
        let saved = IgnoredPatterns(builtIn: ["*.tmp"], added: ["*", "*.log", "*.tmp", ""])

        #expect(saved.added == ["*.log"])
    }

    @Test func showsAPatternWithoutTheEnginesMark() {
        #expect(IgnoredPatterns.shown("].DS_Store") == ".DS_Store")
        #expect(IgnoredPatterns.shown("]Icon\r*") == "Icon\\r*")
    }
}
