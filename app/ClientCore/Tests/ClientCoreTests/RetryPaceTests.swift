// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Testing

struct RetryPaceTests {
    private func dueChecks(_ failing: (Int) -> Set<String>, of count: Int = 100) -> [Int] {
        var pace = RetryPace()
        return (1 ... count).filter { pace.isDue(for: failing($0)) }
    }

    @Test func slowsDownWhileTheSameItemsFail() {
        #expect(dueChecks { _ in ["a"] } == [1, 2, 4, 8, 16, 32, 62, 92])
    }

    @Test func anItemThatIsBeingRetriedKeepsItsPace() {
        #expect(dueChecks({ $0.isMultiple(of: 3) ? [] : ["a"] }, of: 40) == [1, 2, 4, 8, 16, 32])
    }

    @Test func anotherItemIsRetriedAtOnce() {
        #expect(dueChecks({ $0 < 20 ? ["a"] : ["a", "b"] }, of: 23) == [1, 2, 4, 8, 16, 20, 21, 23])
    }

    @Test func startsAgainAfterALongQuietTime() {
        #expect(dueChecks({ $0 < 5 || $0 > 40 ? ["a"] : [] }, of: 42) == [1, 2, 4, 41, 42])
    }

    @Test func nothingIsRetriedWithoutFailures() {
        #expect(dueChecks { _ in [] }.isEmpty)
    }
}
