// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Testing

struct EngineStatusTests {
    private static let problem = SyncProblem(path: "a.txt", name: "a.txt", failure: .temporary)
    private static let nothingOpen = EngineReport(problems: [], total: 0, hasReadRemoteChanges: true)

    /// Connected, idle, and its list was read.
    private func readStatus(_ report: EngineReport? = nothingOpen) -> EngineStatus {
        var status = EngineStatus()
        status.reported(.idle)
        let read = status.startReading()
        status.finishReading(read, report)
        return status
    }

    @Test func isIdleOnlyWhenEverySourceWasRead() {
        var status = EngineStatus()
        status.reported(.idle)
        #expect(status.activity(isPendingListComplete: true) == .unknown)
        status = readStatus()
        #expect(status.activity(isPendingListComplete: nil) == .unknown)
        #expect(status.activity(isPendingListComplete: false) == .syncing)
        #expect(status.activity(isPendingListComplete: true) == .idle)
    }

    @Test func aListThatCannotBeReadIsNotEmpty() {
        var status = readStatus()
        let read = status.startReading()
        #expect(status.activity(isPendingListComplete: true) == .idle, "The last list holds until the answer.")
        status.finishReading(read, nil)
        #expect(status.activity(isPendingListComplete: true) == .unknown)
    }

    @Test func aNewDatabaseIsStillSyncing() {
        let status = readStatus(EngineReport(problems: [], total: 0, hasReadRemoteChanges: false))
        #expect(status.activity(isPendingListComplete: true) == .syncing)
    }

    @Test func aReportedFailureCountsUntilAListReadAfterwards() {
        var status = readStatus()
        let earlier = status.startReading()
        status.reported(.failed)
        status.reported(.syncing)
        status.reported(.idle)
        #expect(status.activity(isPendingListComplete: true) == .failed)
        status.finishReading(earlier, Self.nothingOpen)
        #expect(status.activity(isPendingListComplete: true) == .failed)

        let later = status.startReading()
        status.finishReading(later, Self.nothingOpen)
        #expect(status.activity(isPendingListComplete: true) == .idle)
    }

    @Test func anOlderListNeverReplacesANewerOne() {
        var status = readStatus()
        let older = status.startReading(), newer = status.startReading()
        status.finishReading(newer, EngineReport(problems: [Self.problem], total: 1, hasReadRemoteChanges: true))
        status.finishReading(older, Self.nothingOpen)
        #expect(status.report?.problems == [Self.problem])
    }

    @Test func aNewConnectionKnowsNothing() {
        var status = readStatus()
        let read = status.startReading()
        status.connectionLost()
        status.reported(.idle)
        status.finishReading(read, Self.nothingOpen)
        #expect(status.report == nil)
        #expect(status.activity(isPendingListComplete: true) == .unknown)
    }
}
