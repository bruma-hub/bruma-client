// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Testing

@Suite struct DeletionWarningTests {
    @Test func theStopsRunFromAlwaysToNever() {
        #expect(DeletionWarning.allCases.map(\.rawValue) == [0, 10, 50, 100, 500, 1000, 1_000_000_000])
        #expect(DeletionWarning.allCases.map(\.title) == ["Always", "10 files", "50 files", "100 files", "500 files", "1,000 files", "Never"])
        #expect(DeletionWarning.standard == .above100)
    }

    @Test func eachStopSaysWhatFinderDoes() {
        #expect(DeletionWarning.always.explanation == "Finder asks before every deletion.")
        #expect(DeletionWarning.above1000.explanation == "Finder asks before deleting more than 1,000 files.")
        #expect(DeletionWarning.never.explanation == "Finder does not warn about large deletions.")
    }
}

@Suite("Slider drag")
struct SliderDragTests {
    @Test func aDragAppliesOnlyWhereItEnds() {
        var drag = SliderDrag<Int>()

        #expect(drag.setDragging(true) == nil)
        #expect(drag.move(to: 1) == nil)
        #expect(drag.move(to: 2) == nil)
        #expect(drag.value == 2)
        #expect(drag.setDragging(false) == 2)
        #expect(drag.value == nil)
    }

    @Test func aStepWithoutADragIsAppliedAtOnce() {
        var drag = SliderDrag<Int>()

        #expect(drag.move(to: 1) == 1)
    }

    @Test func aClickWhichMovesNothingAppliesNothing() {
        var drag = SliderDrag<Int>()

        #expect(drag.setDragging(true) == nil)
        #expect(drag.setDragging(false) == nil)
    }
}
