// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Testing

/// The interface is in English, so its numbers are too, whatever the region of the Mac.
struct InterfaceStyleTests {
    @Test func storageHasADecimalPoint() {
        #expect(Storage(used: 12_400_000_000, total: 50_000_000_000).text == "12.4 GB of 50 GB")
        #expect(Storage(used: 12_400_000_000, total: nil).text == "12.4 GB used")
    }

    @Test func largeCountsAreGrouped() {
        #expect(StatusText.title(.notSynced(1240)) == "1,240 Items Not Synced")
        #expect(StatusText.title(.onlyOnThisMac(1240)) == "1,240 Files Only on This Mac")
        var context = StatusText.Context()
        context.itemsWaitingForSpace = 1240
        #expect(StatusText.detail(.storageFull, progress: nil, context: context) == "1,240 files waiting to upload")
        context.filesOnlyHere = 1240
        #expect(StatusText.detail(.needsAttention, progress: nil, context: context) == "1,240 files only on this Mac")
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.unlistedProblems = 1240
        account.unlistedQuestions = 1240
        account.unlistedWaiting = 1240
        let details = ActivityRow.rows(of: [account]).map(\.detail)
        #expect(details.count == 3 && details.allSatisfy { $0.hasPrefix("1,240 more ") })
        let many = (0 ..< 1240).map { ActivityRow(id: "\($0)", section: .needsAttention, name: "a", detail: "d") }
        #expect(ShortList(many, showsAll: false).toggle?.title == "Show All (1,240)")
        #expect(ShortList(many, showsAll: false).toggle?.accessibilityLabel == "Show All (1,240), 1,237 hidden in Needs Attention")
        let items = (0 ..< 1240).map { SharedItem(id: "\($0)", ownerID: "bo", ownerName: "Bo", path: "/a", fileID: "1") }
        #expect(ShareNotice(summarizing: items, account: UUID()).title == "1,240 items were shared with you")
        let losses = DatabaseProblem.Losses(items: 1240, exclusions: 0, uploads: 0, failures: 0)
        #expect(losses.phrases.first?.hasPrefix("1,240 ") == true)
    }

    @Test func theAppIsCalledByItsName() {
        #expect(SyncFailure.serverUnreachable.reason(for: "a").hasSuffix("Bruma will try again."))
        #expect(SyncFailure.temporary.reasonForReading == "This could not be read yet. Bruma will try again.")
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.isPasswordUnsaved = true
        #expect(ActivityRow.rows(of: [account]).first?.detail == "The password could not be saved for the next start. Bruma keeps trying.")
    }

    @Test func aLockOfSomebodyElseIsSaidWithoutAName() {
        let problem = SyncProblem(path: "a.txt", name: "a.txt", failure: .lockedByOthers, itemIdentifier: "a")
        #expect(problem.reason == "Someone else has locked this file on the server.")
        #expect(!problem.waitsForUser && !problem.waitsForServer)
        #expect(SyncFailure.lockedByApp.reason(for: "a") == "This file is open in an app. Bruma will try again once it is closed.")
        #expect(SyncFailure.locked.reason(for: "a") == "This file is locked on the server. Bruma will try again.")
    }

    @Test func askingMacOSIsNotOfferedAgainWhileItWorksOnTheRequest() throws {
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.isAwaitingImport = true
        #expect(try #require(ActivityRow.rows(of: [account]).first?.buttons.first).isEnabled)
        account.hasAskedMacOS = true
        #expect(try #require(ActivityRow.rows(of: [account]).first?.buttons.first).isEnabled == false)
    }

    @Test func theSettingsPaneIsRemembered() throws {
        let suite = "SettingsPaneTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(SettingsPane.saved(in: defaults) == .general)
        SettingsPane.advanced.save(in: defaults)
        #expect(SettingsPane.saved(in: defaults) == .advanced)
        defaults.set("gone", forKey: "settingsPane")
        #expect(SettingsPane.saved(in: defaults) == .general)
    }
}
