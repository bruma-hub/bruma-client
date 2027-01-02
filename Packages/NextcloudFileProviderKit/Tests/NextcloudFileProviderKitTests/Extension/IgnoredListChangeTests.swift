//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@testable import NextcloudFileProviderKit
import os
import Testing

extension DatabaseTestSuites {
    @Suite("A changed ignore list from the app")
    struct IgnoredListChangeTests {
        /// How often the excluded items were asked for when `former` was replaced with `patterns`.
        private func requests(replacing former: [String], with patterns: [String]) -> Int {
            let fixture = UnknownItemFixture()
            defer { fixture.provider.invalidate() }
            fixture.provider.setIgnoredFiles(patterns: former)
            let requests = OSAllocatedUnfairLock(initialState: 0)
            fixture.provider.requestExcludedItems = { requests.withLock { $0 += 1 } }

            fixture.provider.setIgnoredFiles(patterns: patterns)

            return requests.withLock { $0 }
        }

        @Test func removingAPatternAsksForTheExcludedItemsAgain() {
            #expect(requests(replacing: ["*.tmp", "*.log"], with: ["*.tmp"]) == 1)
        }

        @Test func addingOneAsksNothing() {
            #expect(requests(replacing: ["*.tmp"], with: ["*.tmp", "*.log"]) == 0)
        }

        @Test func theSameListAsksNothing() {
            #expect(requests(replacing: ["*.tmp"], with: ["*.tmp"]) == 0)
        }
    }
}
