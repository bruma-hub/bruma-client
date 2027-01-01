//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderXPC
import Testing

/// What an answer about versions on the server does, without a database or a server.
@Suite("Rules of questions about versions")
struct VersionQuestionRulesTests {
    private typealias ServerVersion = VersionQuestionRecord.ServerVersion

    private func conflict(_ progress: QuestionProgress = .asked) -> VersionQuestionRecord {
        VersionQuestionRecord(
            itemIdentifier: "item", copyIdentifier: "copy", situation: QuestionSituation.changedOnBothSides.rawValue, name: "Plan.pdf", path: "Plan.pdf", version: "v2",
            copyName: "Plan (conflicted copy).pdf", copyPath: "Plan (conflicted copy).pdf", copyVersion: "c1", copyDigest: "mine", progress: progress.rawValue, revision: 7, date: 0
        )
    }

    private let deletion = VersionQuestionRecord(
        itemIdentifier: "item", copyIdentifier: "", situation: QuestionSituation.deletedHereChangedThere.rawValue, name: "Plan.pdf", path: "Plan.pdf", version: "v2", revision: 7, date: 0
    )

    private let choices = (1 ... 8).compactMap(QuestionChoice.init)

    @Test func everyQuestionHasItsOwnChoices() {
        #expect(choices.filter { conflict().reaction(to: $0) != nil } == [.keepBoth, .keepMine, .keepServers, .askAgain])
        #expect(choices.filter { deletion.reaction(to: $0) != nil } == [.keep, .deleteAnyway])
    }

    @Test(arguments: [QuestionProgress.asked, .replacing, .replaced])
    func aFileFoundDifferentIsAnsweredLikeAConflict(progress: QuestionProgress) {
        var found = conflict(progress)
        found.situation = QuestionSituation.foundDifferent.rawValue
        #expect(choices.map { found.reaction(to: $0) } == choices.map { conflict(progress).reaction(to: $0) })
    }

    @Test func onlyWhatChangesNothingEndsAtOnce() {
        #expect(choices.filter { conflict().reaction(to: $0) == .end } == [.keepBoth])
        #expect(choices.filter { deletion.reaction(to: $0) == .end } == [.keep])
        #expect(choices.filter { conflict().reaction(to: $0) == .confirm } == [.keepMine, .keepServers])
        #expect(deletion.reaction(to: .deleteAnyway) == .confirm)
    }

    @Test func whileMineIsBeingKeptNothingIsDiscarded() {
        #expect(conflict(.replacing).reaction(to: .keepServers) == .ignore)
        #expect(conflict(.replacing).reaction(to: .keepMine) == .ignore)
        #expect(conflict(.replacing).reaction(to: .askAgain) == .askAgain)
        #expect(conflict(.replaced).reaction(to: .keepServers) == .ignore)
        #expect(conflict(.replaced).reaction(to: .askAgain) == .ignore, "The server has the user's version already.")
        #expect(conflict(.replaced).reaction(to: .keepBoth) == .end)
        #expect(conflict().reaction(to: .askAgain) == .ignore)
    }

    @Test func aChoiceCountsForTheVersionsItWasMadeFor() {
        let item = ServerVersion(etag: "v2", digest: "theirs")
        let copy = ServerVersion(etag: "c1", digest: nil)
        #expect(conflict().confirmation(item: item, copy: copy) == .unchanged)
        #expect(conflict().confirmation(item: .init(etag: "v3", digest: "other"), copy: copy) == .changed)
        #expect(conflict().confirmation(item: item, copy: .init(etag: "c2", digest: nil)) == .changed)
        #expect(conflict().confirmation(item: nil, copy: copy) == .settled)
        #expect(conflict().confirmation(item: item, copy: nil) == .settled)
        #expect(conflict().confirmation(item: .init(etag: "v3", digest: "mine"), copy: copy) == .settled)
        #expect(conflict().confirmation(item: .init(etag: "v3", digest: "mine"), copy: .init(etag: "c2", digest: nil)) == .changed, "The copy has other contents since.")
        #expect(deletion.confirmation(item: item, copy: nil) == .unchanged)
        #expect(deletion.confirmation(item: .init(etag: "v3", digest: nil), copy: nil) == .changed)
        #expect(deletion.confirmation(item: nil, copy: nil) == .settled)
    }

    @Test func onlyTheUsersVersionCompletesKeepingIt() {
        let replaced = conflict(.replacing).afterUpload(ofDigest: "mine", version: "v3")
        #expect(replaced.progress == QuestionProgress.replaced.rawValue && replaced.version == "v3" && replaced.revision == 7)
        for digest in ["other", nil] {
            let asked = conflict(.replacing).afterUpload(ofDigest: digest, version: "v3")
            #expect(asked.progress == QuestionProgress.asked.rawValue && asked.version == "v3" && asked.revision == VersionQuestionRecord.newRevision && asked.replacedDigest == nil)
        }
    }

    @Test func theListedDigestIsReadAsBase64() {
        let digest = Data((0 ..< 32).map { UInt8($0) }).base64EncodedString()
        let header = CreateUploadChecksum.header(forBase64Digest: digest)!.lowercased()
        func read(_ checksums: [String]) -> String? { CreateUploadChecksum(checksums: checksums, size: nil, modificationDate: nil).sha256Digest }
        #expect(read(["sha1:00", header]) == digest)
        #expect(read(["sha1:00"]) == nil)
        #expect(read(["sha256:00ff"]) == nil)
        #expect(read([String(header.dropLast(2)) + "zz"]) == nil)
    }
}
