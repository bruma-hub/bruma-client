//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderXPC
import Testing

/// What becomes a question and when it is over, without a database.
@Suite("Rules of questions")
struct PendingDecisionRulesTests {
    private typealias Offer = PendingDecisionRecord.Offer

    private let offer = Offer(operation: .modify, name: "Plan.pdf", path: "Folder/Plan.pdf", baseVersion: Data("v1".utf8), contentsDigest: "digest")

    private func question(
        _ situation: QuestionSituation = .notPermitted, path: String? = "Folder/Plan.pdf", state: PendingDecisionRecord.State = .asked, choice: QuestionChoice? = nil
    ) -> PendingDecisionRecord {
        PendingDecisionRecord(
            itemIdentifier: "item", situation: situation.rawValue, operation: SyncOperationKind.modify.rawValue, name: "Plan.pdf", path: path,
            baseVersion: Data("v1".utf8), contentsDigest: "digest", reason: nil, state: state, choice: choice?.rawValue, revision: 1, date: 0
        )
    }

    @Test func onlyWhatMacOSHoldsForGoodIsAQuestion() {
        let kinds = (1 ... 12).compactMap(SyncFailureKind.init)
        let questions = kinds.filter { QuestionSituation(.failed($0)) != nil }
        #expect(questions == [.notPermitted, .permanent, .unconfirmedUpload])
        #expect([ErrorPolicy.Answer.settled, .itemGone, .undecided].allSatisfy { QuestionSituation($0) == nil })
    }

    @Test(arguments: [(QuestionSituation.notPermitted, false), (.permanent, false), (.unconfirmedUpload, true)])
    func onlyAnUnconfirmedUploadCanBeCancelled(situation: QuestionSituation, canBeCancelled: Bool) {
        #expect(situation.accepts(.tryAgain))
        #expect(situation.accepts(.cancel) == canBeCancelled)
    }

    @Test func anyDifferenceEndsAQuestion() {
        let changed = [
            Offer(operation: .create, name: "Plan.pdf", path: "Folder/Plan.pdf", baseVersion: Data("v1".utf8), contentsDigest: "digest"),
            Offer(operation: .modify, name: "Plan 2.pdf", path: "Folder/Plan 2.pdf", baseVersion: Data("v1".utf8), contentsDigest: "digest"),
            Offer(operation: .modify, name: "Plan.pdf", path: "Plan.pdf", baseVersion: Data("v1".utf8), contentsDigest: "digest"),
            Offer(operation: .modify, name: "Plan.pdf", path: "Folder/Plan.pdf", baseVersion: Data("v2".utf8), contentsDigest: "digest"),
            Offer(operation: .modify, name: "Plan.pdf", path: "Folder/Plan.pdf", baseVersion: Data("v1".utf8), contentsDigest: "other"),
            Offer(operation: .modify, name: "Plan.pdf", path: "Folder/Plan.pdf", baseVersion: Data("v1".utf8), contentsDigest: nil)
        ]
        for situation in [QuestionSituation.notPermitted, .unconfirmedUpload, .permanent] {
            #expect(question(situation).reaction(to: offer) == .hold)
            for change in changed {
                #expect(question(situation).reaction(to: change) == .carryOut)
                #expect(question(situation, state: .answered, choice: .tryAgain).reaction(to: change) == .carryOut, "The permission is for another change.")
            }
        }
    }

    /// The folder cannot be compared.
    @Test func inAnUnknownFolderNothingIsUnchanged() {
        let unknown = Offer(operation: .modify, name: "Plan.pdf", path: nil, baseVersion: Data("v1".utf8), contentsDigest: "digest")
        #expect(question(path: nil).reaction(to: unknown) == .carryOut)
    }

    @Test func aPermissionLetsTheChangeThrough() {
        #expect(question(.notPermitted, state: .answered, choice: .tryAgain).reaction(to: offer) == .carryOut)
        #expect(question(.permanent, state: .answered, choice: .tryAgain).reaction(to: offer) == .carryOut)
        #expect(question(.unconfirmedUpload, state: .answered, choice: .tryAgain).reaction(to: offer) == .findEarlierUpload)
    }

    @Test func aRevisionIsNeverUsedAgain() {
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let first = PendingDecisionRecord.revision(after: nil, at: date)
        #expect(PendingDecisionRecord.revision(after: first, at: date) > first)
        #expect(PendingDecisionRecord.revision(after: first, at: date - 3600) > first, "The clock was set back.")
        #expect(PendingDecisionRecord.revision(after: nil, at: date + 1) > first, "The first question was deleted.")
    }
}
