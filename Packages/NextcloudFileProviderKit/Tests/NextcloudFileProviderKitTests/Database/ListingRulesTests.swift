//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudKit
import Testing

/// What a listing means for one item, without a database.
@Suite("Listing rules")
struct ListingRulesTests {
    typealias Change = ListedChildRules.Decision.Change

    private func childRules(_ rules: ListingRules = RuleFixture.rules(), allowsDownloadRefresh: Bool = true, presentsUploads: Bool = false, readStartedAt: Date? = RuleFixture.readStart) -> ListedChildRules {
        ListedChildRules(
            rules: rules,
            readStartedAt: readStartedAt,
            keepExistingDownloadState: true,
            presentStoredRecoveryMetadata: true,
            presentsPendingUploadVersions: presentsUploads,
            allowsDownloadRefresh: allowsDownloadRefresh
        )
    }

    private func decision(
        _ listed: SendableItemMetadata,
        here: ItemMetadataRecord? = nil,
        elsewhere: ItemMetadataRecord? = nil,
        hasPlannedMove: Bool = false,
        hadNoRowBeforeRead: Bool = false,
        rules: ListedChildRules? = nil
    ) throws -> ListedChildRules.Decision {
        try (rules ?? childRules()).decision(for: listed, storedHere: here, storedElsewhere: elsewhere, hasPlannedMove: hasPlannedMove, hadNoRowBeforeRead: hadNoRowBeforeRead)
    }

    private func updated(_ decision: ListedChildRules.Decision) -> SendableItemMetadata? {
        if case let .update(item) = decision.change { item } else { nil }
    }

    private func creates(_ decision: ListedChildRules.Decision) -> Bool {
        if case .create = decision.change { true } else { false }
    }

    private func leaves(_ decision: ListedChildRules.Decision) -> Bool {
        if case .none = decision.change { true } else { false }
    }

    private let waitingConflict = UploadRecovery.conflict(needsRefresh: true).makeSessionIdentifier()

    // MARK: - Children of a complete listing

    @Test func aChildWithoutARowIsCreated() throws {
        #expect(try creates(decision(RuleFixture.item("a"))))
    }

    @Test func anUnchangedChildIsLeft() throws {
        let file = RuleFixture.item("a")
        let decision = try decision(file, here: .init(file))

        #expect(leaves(decision))
        #expect(!decision.hasDeferredChanges && !decision.reportsStoredRow)
    }

    @Test func aChangedChildKeepsItsLocalState() throws {
        let stored = RuleFixture.row(RuleFixture.item("a")) {
            $0.downloaded = true
            $0.keepDownloaded = true
            $0.lockToken = "token"
        }
        let updated = try #require(try updated(decision(RuleFixture.item("a", etag: "v2"), here: stored)))

        #expect(updated.etag == "v2")
        #expect(updated.downloaded && updated.keepDownloaded && updated.lockToken == "token")
    }

    @Test func aMovedFolderIsPlacedAndLosesItsLockToken() throws {
        let stored = RuleFixture.row(RuleFixture.item("a", in: RuleFixture.account.davFilesUrl, directory: true)) { $0.lockToken = "token" }
        let decision = try decision(RuleFixture.item("a", directory: true), elsewhere: stored)

        #expect(decision.movesFolder)
        #expect(try #require(updated(decision)).lockToken == nil)
    }

    @Test func anotherVersionOfAFileWrittenAfterTheReadIsRefused() {
        let stored = ItemMetadataRecord(RuleFixture.item("a", etag: "v2", syncTime: RuleFixture.afterRead))
        #expect(throws: NKError.staleRemoteRead) {
            try decision(RuleFixture.item("a", etag: "v1"), here: stored)
        }
    }

    @Test func aFolderAnotherListingPlacedElsewhereWaits() throws {
        let stored = ItemMetadataRecord(RuleFixture.item("a", in: RuleFixture.account.davFilesUrl, directory: true))
        let decision = try decision(RuleFixture.item("a", directory: true), elsewhere: stored, hadNoRowBeforeRead: true)

        #expect(leaves(decision) && decision.hasDeferredChanges)
    }

    @Test func aRowHereThatWasNeverUploadedCountsAsNew() throws {
        let file = RuleFixture.item("a", uploaded: false)
        #expect(try creates(decision(file, elsewhere: .init(file))))
    }

    @Test func aDownloadInProgressIsRefreshedOnlyBySearches() throws {
        let stored = ItemMetadataRecord(RuleFixture.item("a", status: .downloading))
        let listed = RuleFixture.item("a", etag: "v2")

        #expect(try updated(decision(listed, here: stored))?.status == Status.downloading.rawValue)
        #expect(try leaves(decision(listed, here: stored, rules: childRules(allowsDownloadRefresh: false))))
    }

    @Test func aConflictWrittenAfterTheReadIsReportedAsStored() throws {
        let stored = ItemMetadataRecord(RuleFixture.item("a", syncTime: RuleFixture.afterRead, status: .uploadError, session: waitingConflict))
        let decision = try decision(RuleFixture.item("a", etag: "v2"), here: stored)

        #expect(leaves(decision) && decision.reportsStoredRow && decision.hasDeferredChanges)
    }

    @Test func aPendingUploadStaysAndTheServerVersionIsDeferred() throws {
        let stored = ItemMetadataRecord(RuleFixture.item("a", status: .uploading))

        let changed = try decision(RuleFixture.item("a", etag: "v2"), here: stored, rules: childRules(presentsUploads: true))
        #expect(leaves(changed) && changed.hasDeferredChanges && changed.reportsStoredRow)

        let unchanged = try decision(RuleFixture.item("a"), here: stored)
        #expect(leaves(unchanged) && !unchanged.hasDeferredChanges && !unchanged.reportsStoredRow)
    }

    @Test func aFailedUploadFollowsItsFileOnlyWithAPlannedMove() throws {
        let stored = ItemMetadataRecord(RuleFixture.item("a", name: "old", status: .uploadError, uploaded: false))
        let listed = RuleFixture.item("a", name: "new")

        #expect(try updated(decision(listed, here: stored, hasPlannedMove: true))?.fileName == "new")
        #expect(try leaves(decision(listed, here: stored)))
    }

    // MARK: - Children a complete listing does not have

    @Test func whatIsMissingIsDeletedUnlessAnUploadNeedsIt() {
        let rules = childRules()
        func decide(_ item: SendableItemMetadata) -> ListedChildRules.UnlistedDecision {
            rules.decision(forUnlisted: .init(item), savesDeletions: true)
        }

        #expect(decide(RuleFixture.item("a")) == .isMissing)
        #expect(decide(RuleFixture.item("a", status: .uploading)) == .staysForUpload)
        #expect(decide(RuleFixture.item("a", status: .uploadError)) == .staysForUpload)
        #expect(decide(RuleFixture.item("a", session: waitingConflict)) == .staysForUpload)
        #expect(decide(RuleFixture.item("a", syncTime: RuleFixture.afterRead, session: waitingConflict)) == .isNewerThanListing)
    }

    @Test func whatWasStoredAfterTheReadIsNotDeleted() {
        let created = ItemMetadataRecord(RuleFixture.item("a", syncTime: RuleFixture.afterRead))
        let deleted = RuleFixture.row(created.metadata) { $0.deleted = true }
        func decide(_ row: ItemMetadataRecord, savesDeletions: Bool, readStartedAt: Date? = RuleFixture.readStart) -> ListedChildRules.UnlistedDecision {
            childRules(readStartedAt: readStartedAt).decision(forUnlisted: row, savesDeletions: savesDeletions)
        }

        #expect(decide(created, savesDeletions: true) == .refusesListing)
        #expect(decide(created, savesDeletions: false) == .isIgnored)
        #expect(decide(deleted, savesDeletions: true) == .isMissing)
        #expect(decide(deleted, savesDeletions: false) == .isIgnored)

        let stampedAtTheRead = ItemMetadataRecord(RuleFixture.item("a", syncTime: RuleFixture.readStart))
        #expect(decide(stampedAtTheRead, savesDeletions: true) == .isMissing)
        #expect(decide(created, savesDeletions: true, readStartedAt: nil) == .isMissing)
    }

    // MARK: - Items of a page

    private func page(_ listed: SendableItemMetadata, stored: ItemMetadataRecord, cachedSince: Date? = nil) -> String {
        switch RuleFixture.rules().pageDecision(for: listed, stored: stored, cachedSince: cachedSince, readStartedAt: RuleFixture.readStart) {
            case .waitsForCompleteListing: "waits"
            case .isOutdated: "outdated"
            case .staysAsStored: "stays"
            case let .refreshesRejectedUpload(item): "refreshes \(item.etag)"
            case .merges: "merges"
        }
    }

    @Test func aPageDoesNotMoveATransfer() {
        for status in [Status.downloading, .downloadError, .uploadError, .uploading] {
            let stored = ItemMetadataRecord(RuleFixture.item("a", name: "old", status: status))
            #expect(page(RuleFixture.item("a", name: "new"), stored: stored) == "waits", "\(status)")
        }
        #expect(page(RuleFixture.item("a", name: "new"), stored: .init(RuleFixture.item("a", name: "old"))) == "merges")
    }

    @Test func aPageDoesNotTouchAConflictCopy() {
        #expect(page(RuleFixture.item("a"), stored: .init(RuleFixture.item("a", status: .uploadConflictCopy, uploaded: false))) == "waits")
    }

    @Test func aRowNewerThanTheCachedResultStays() {
        let listed = RuleFixture.item("a", etag: "v0")
        let row = ItemMetadataRecord(RuleFixture.item("a"))
        let earlier = RuleFixture.beforeRead.addingTimeInterval(-1)

        #expect(page(listed, stored: row, cachedSince: earlier) == "stays")
        #expect(page(listed, stored: row, cachedSince: RuleFixture.beforeRead) == "merges")
        #expect(page(listed, stored: RuleFixture.row(row.metadata) { $0.deleted = true }, cachedSince: earlier) == "outdated")
        #expect(page(listed, stored: .init(RuleFixture.item("a", in: RuleFixture.account.davFilesUrl)), cachedSince: earlier) == "outdated")
    }

    @Test func aPageRefreshesARejectedUploadInItsPlace() {
        let rejected = ItemMetadataRecord(RuleFixture.item("a", status: .uploadAwaitingReconciliation, uploaded: false))

        #expect(page(RuleFixture.item("a", etag: "v2"), stored: rejected) == "refreshes v2")
        #expect(page(RuleFixture.item("a", etag: "v2"), stored: .init(RuleFixture.item("a", status: .uploading))) == "stays")
    }

    // MARK: - Failed uploads

    @Test func aRejectedUploadIsReconciledOnlyByALaterRead() {
        let listed = RuleFixture.item("a", etag: "v2")
        func reconcile(syncTime: Date) -> SendableItemMetadata? {
            RuleFixture.rules().reconcileRejectedUpload(
                .init(RuleFixture.item("a", syncTime: syncTime, status: .uploadAwaitingReconciliation, uploaded: false)),
                to: listed,
                keepExistingDownloadState: true,
                readStartedAt: RuleFixture.readStart
            )
        }

        #expect(reconcile(syncTime: RuleFixture.beforeRead)?.etag == "v2")
        #expect(reconcile(syncTime: RuleFixture.beforeRead)?.status == Status.uploadError.rawValue)
        #expect(reconcile(syncTime: RuleFixture.afterRead) == nil)
    }

    @Test func anUploadWhoseFileMovedFollowsItOnlyWhenNothingSendsIt() {
        let transfers = RuleFixture.transfers()
        let rules = RuleFixture.rules(transfers: transfers)
        let receipt = UploadRecovery.editVerification(digest: "digest1", destination: "/a", baseETag: nil).makeSessionIdentifier()
        let sent = ItemMetadataRecord(RuleFixture.item("a", name: "old", status: .uploading, session: receipt))
        let listed = RuleFixture.item("a", name: "new")

        #expect(transfers.beginItemModification(ocId: "a"))
        #expect(rules.relocatedFailedUpload(sent, to: listed, readStartedAt: RuleFixture.readStart) == nil)
        transfers.endItemModification(ocId: "a")
        let moved = rules.relocatedFailedUpload(sent, to: listed, readStartedAt: RuleFixture.readStart)
        #expect(moved?.fileName == "new")
        #expect(moved?.status == Status.uploadError.rawValue)
        #expect(moved?.session == receipt)
    }
}
