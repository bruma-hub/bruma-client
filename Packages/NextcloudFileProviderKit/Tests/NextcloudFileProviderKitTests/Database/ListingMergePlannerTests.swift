//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudKit
import Testing

/// What a complete listing moves and what waits, without a database.
@Suite("Listing merge plan")
struct ListingMergePlannerTests {
    private let folder = RuleFixture.folder

    private func plan(
        _ children: [SendableItemMetadata],
        target: SendableItemMetadata = RuleFixture.folder,
        targetRow: ItemMetadataRecord = .init(RuleFixture.folder),
        serverUrl: String = RuleFixture.folderUrl,
        stored: [ItemMetadataRecord],
        elsewhere: [ItemMetadataRecord] = [],
        copies: [String: ItemMetadataRecord] = [:],
        atTarget: ItemMetadataRecord? = nil,
        pendingBelow: Set<String> = [],
        readStartedAt: Date? = RuleFixture.readStart,
        fetching: Bool = false,
        presentsDownloadRenames: Bool = false,
        rules: ListingRules = RuleFixture.rules()
    ) throws -> ListingMergePlan {
        let listing = [target] + children
        let listedIds = Set(listing.map(\.ocId))
        var planner = ListingMergePlanner(
            listing: listing,
            serverUrl: serverUrl,
            accountIdentifier: RuleFixture.account.ncKitAccount,
            account: RuleFixture.account,
            stored: .init(
                siblings: stored.filter { !$0.deleted },
                listed: Dictionary((stored + elsewhere + [targetRow]).filter { listedIds.contains($0.ocId) }.map { ($0.ocId, $0) }) { $1 },
                conflictCopiesByServerId: copies,
                atTarget: atTarget ?? targetRow,
                hasPendingUploads: !pendingBelow.isEmpty,
                hasPendingUploadBelow: { pendingBelow.contains($0) }
            ),
            readStartedAt: readStartedAt,
            fetchingDirectoryContents: fetching,
            presentsDownloadRenames: presentsDownloadRenames,
            rules: rules
        )
        return try planner.plan()
    }

    private func refusedEdit(_ ocId: String, name: String? = nil, syncTime: Date = RuleFixture.beforeRead) -> ItemMetadataRecord {
        ItemMetadataRecord(RuleFixture.item(ocId, name: name, syncTime: syncTime, status: .uploadError, uploaded: false))
    }

    @Test func anUnchangedListingMovesNothing() throws {
        let file = RuleFixture.item("a")
        let plan = try plan([file], stored: [.init(file)])

        #expect(plan.movingOcIds.isEmpty && plan.predecessors.isEmpty && plan.withheldIncomingOcIds.isEmpty && plan.conflictCopies.isEmpty)
    }

    @Test func aRenamedFileMoves() throws {
        let plan = try plan([RuleFixture.item("a", name: "new")], stored: [.init(RuleFixture.item("a", name: "old"))])

        #expect(plan.movingOcIds == ["a"])
    }

    @Test func aRowWrittenAfterTheReadIsNotMovedBack() {
        #expect(throws: NKError.staleRemoteRead) {
            try plan([RuleFixture.item("a", name: "new")], stored: [.init(RuleFixture.item("a", name: "old", syncTime: RuleFixture.afterRead))])
        }
    }

    @Test func twoItemsAtOnePathAreRefused() {
        #expect(throws: NKError.staleRemoteRead) {
            try plan([RuleFixture.item("a", name: "same"), RuleFixture.item("b", name: "same")], stored: [])
        }
    }

    @Test func oneItemAtTwoPathsIsRefused() {
        #expect(throws: NKError.staleRemoteRead) {
            try plan([RuleFixture.item("a", name: "one"), RuleFixture.item("a", name: "two")], stored: [])
        }
    }

    @Test func anEditGivesUpItsNameToAnotherServerFile() throws {
        let edit = refusedEdit("mine", name: "report.txt")
        let plan = try plan([RuleFixture.item("theirs", name: "report.txt")], stored: [edit])

        #expect(plan.conflictCopies.map(\.fileName) == ["report (conflicted copy).txt"])
        #expect(plan.conflictCopies.map(\.status) == [Status.uploadConflictCopy.rawValue])
        #expect(plan.predecessors == ["theirs": ["mine"]])
        #expect(plan.movingOcIds == ["mine"])
    }

    @Test func theNameOfAConflictCopyIsFreeInTheListingToo() throws {
        let plan = try plan(
            [RuleFixture.item("theirs", name: "report.txt"), RuleFixture.item("other", name: "REPORT (conflicted copy).txt")],
            stored: [refusedEdit("mine", name: "report.txt")]
        )

        #expect(plan.conflictCopies.map(\.fileName) == ["report (conflicted copy 2).txt"])
    }

    @Test(arguments: [true, false])
    func anEditThatIsStillUsedKeepsItsName(isModifying: Bool) throws {
        let transfers = RuleFixture.transfers()
        let rules = RuleFixture.rules(transfers: transfers)
        let edit = refusedEdit("mine", name: "report.txt", syncTime: isModifying ? RuleFixture.beforeRead : RuleFixture.afterRead)
        if isModifying {
            #expect(transfers.beginItemModification(ocId: "mine"))
        }
        defer { transfers.endItemModification(ocId: "mine") }
        let plan = try plan([RuleFixture.item("theirs", name: "report.txt")], stored: [edit], rules: rules)

        #expect(plan.conflictCopies.isEmpty)
        #expect(plan.withheldIncomingOcIds == ["theirs"])
    }

    @Test func whatNeedsTheNameOfAWithheldItemWaitsToo() throws {
        // "b" takes the name of "a", which takes the name of an edit that a modification holds.
        let transfers = RuleFixture.transfers()
        let rules = RuleFixture.rules(transfers: transfers)
        #expect(transfers.beginItemModification(ocId: "mine"))
        defer { transfers.endItemModification(ocId: "mine") }
        let plan = try plan(
            [RuleFixture.item("a", name: "edit"), RuleFixture.item("b", name: "a")],
            stored: [refusedEdit("mine", name: "edit"), .init(RuleFixture.item("a", name: "a")), .init(RuleFixture.item("b", name: "b"))],
            rules: rules
        )

        #expect(plan.withheldIncomingOcIds == ["a", "b"])
        #expect(plan.movingOcIds.isEmpty)
    }

    @Test func aFolderWithAPendingUploadIsNotReplaced() throws {
        let old = RuleFixture.row(RuleFixture.item("old", name: "Sub", directory: true))
        let new = RuleFixture.item("new", name: "Sub", directory: true)

        #expect(try plan([new], stored: [old]).withheldIncomingOcIds.isEmpty)
        #expect(try plan([new], stored: [old], pendingBelow: [old.remotePath()]).withheldIncomingOcIds == ["new"])
    }

    @Test func theListedFolderIsNotReplacedAboveAPendingUpload() {
        let target = RuleFixture.item("recreated", name: "Folder", in: RuleFixture.account.davFilesUrl, directory: true)
        #expect(throws: NKError.staleRemoteRead) {
            try plan([], target: target, stored: [], pendingBelow: [target.remotePath()])
        }
        #expect(throws: Never.self) {
            try plan([], target: target, stored: [])
        }
    }

    @Test func aFileInTransitIsNotReplaced() {
        let download = ItemMetadataRecord(RuleFixture.item("old", name: "a", status: .downloading))
        #expect(throws: NKError.staleRemoteRead) {
            try plan([RuleFixture.item("new", name: "a")], stored: [download])
        }
    }

    @Test func aFailedDownloadIsRenamedOnlyForFinder() throws {
        let failed = ItemMetadataRecord(RuleFixture.item("a", name: "old", status: .downloadError))
        let renamed = RuleFixture.item("a", name: "new")

        #expect(try plan([renamed], stored: [failed]).movingOcIds == ["a"])
        #expect(try plan([renamed], stored: [failed], presentsDownloadRenames: true).movingOcIds.isEmpty)
        #expect(try plan([renamed], stored: [failed], fetching: true).movingOcIds.isEmpty)
    }

    @Test func aFolderDownloadTakesNoFailedDownloadFromAnotherFolder() {
        let failed = ItemMetadataRecord(RuleFixture.item("a", in: RuleFixture.account.davFilesUrl, status: .downloadError))
        #expect(throws: NKError.staleRemoteRead) {
            try plan([RuleFixture.item("a")], stored: [], elsewhere: [failed], fetching: true)
        }
    }

    @Test func anAcceptedConflictCopyStandsForItsServerFile() throws {
        let session = UploadRecovery.conflictCopyVerification(digest: "digest1", ocId: "server").makeSessionIdentifier()
        let copy = ItemMetadataRecord(RuleFixture.item("copy", name: "a (conflicted copy)", status: .uploadConflictCopy, uploaded: false, session: session))
        let listed = RuleFixture.item("server", name: "moved")

        let following = try plan([listed], stored: [copy], copies: ["server": copy])
        #expect(following.localCopyIdsByServerId == ["server": "copy"])
        #expect(following.movingOcIds == ["copy"])
        #expect(following.conflictCopies.map(\.fileName) == ["moved"])

        let transfers = RuleFixture.transfers()
        let rules = RuleFixture.rules(transfers: transfers)
        #expect(transfers.beginItemModification(ocId: "copy"))
        defer { transfers.endItemModification(ocId: "copy") }
        #expect(try plan([listed], stored: [copy], copies: ["server": copy], rules: rules).withheldIncomingOcIds == ["copy"])
    }

    @Test func aListingWhoseOwnFolderMustWaitIsRefused() {
        // The stored folder is listed below the folder that replaced it, where an upload holds its name.
        let new = RuleFixture.item("new", name: "Folder", in: RuleFixture.account.davFilesUrl, directory: true)
        let listed = RuleFixture.item("folder", name: "Inner", directory: true)
        let upload = ItemMetadataRecord(RuleFixture.item("mine", name: "Inner", status: .uploading))

        #expect(throws: NKError.staleRemoteRead) { try plan([listed], target: new, stored: [upload]) }
        #expect(throws: Never.self) { try plan([listed], target: new, stored: []) }
    }

    @Test func aPendingEditFollowsItsFileUnlessItIsStillSentOrNewer() throws {
        func plan(_ status: Status, syncTime: Date = RuleFixture.beforeRead, isModifying: Bool = false) throws -> ListingMergePlan {
            let transfers = RuleFixture.transfers()
            let rules = RuleFixture.rules(transfers: transfers)
            if isModifying {
                #expect(transfers.beginItemModification(ocId: "mine"))
            }
            defer { transfers.endItemModification(ocId: "mine") }
            let edit = ItemMetadataRecord(RuleFixture.item("mine", name: "old", syncTime: syncTime, status: status, uploaded: false))
            return try self.plan([RuleFixture.item("mine", name: "new")], stored: [edit], rules: rules)
        }

        for status in [Status.uploadError, .uploadAwaitingReconciliation, .uploading] {
            #expect(try plan(status).movingOcIds == ["mine"], "\(status)")
            let newer = try plan(status, syncTime: RuleFixture.afterRead)
            #expect(newer.withheldIncomingOcIds == ["mine"] && newer.movingOcIds.isEmpty, "\(status)")
        }
        #expect(try plan(.uploading, isModifying: true).withheldIncomingOcIds == ["mine"])
    }

    @Test func aRunningUploadGivesUpItsNameOnlyWithAReceipt() throws {
        func plan(session: String) throws -> ListingMergePlan {
            let upload = ItemMetadataRecord(RuleFixture.item("mine", name: "a", status: .uploading, session: session))
            return try self.plan([RuleFixture.item("theirs", name: "a")], stored: [upload])
        }

        let running = try plan(session: "sent")
        #expect(running.conflictCopies.isEmpty && running.withheldIncomingOcIds == ["theirs"])
        let receipt = UploadRecovery.editVerification(digest: "digest1", destination: "/a", baseETag: nil).makeSessionIdentifier()
        #expect(try plan(session: receipt).conflictCopies.map(\.ocId) == ["mine"])
    }

    @Test func aFolderWrittenAfterTheReadMakesNoConflictCopies() throws {
        let newer = RuleFixture.row(RuleFixture.folder) { $0.syncTime = RuleFixture.afterRead }
        let plan = try plan([RuleFixture.item("theirs", name: "a")], targetRow: newer, stored: [refusedEdit("mine", name: "a")])

        #expect(plan.conflictCopies.isEmpty && plan.withheldIncomingOcIds == ["theirs"])
    }

    @Test func aConflictCopyIsAlsoMadeInTheTopLevelFolder() throws {
        let filesUrl = RuleFixture.account.davFilesUrl
        var root = RuleFixture.item(NSFileProviderItemIdentifier.rootContainer.rawValue, name: "", in: filesUrl, directory: true)
        let edit = ItemMetadataRecord(RuleFixture.item("mine", name: "a", in: filesUrl, status: .uploadError, uploaded: false))
        let theirs = RuleFixture.item("theirs", name: "a", in: filesUrl)

        // The row of the root is not compared, unlike the row of any other folder.
        #expect(try plan([theirs], target: root, serverUrl: filesUrl, stored: [edit]).conflictCopies.map(\.ocId) == ["mine"])

        root.serverUrl = filesUrl + "/Folder"
        let elsewhere = try plan(
            [RuleFixture.item("theirs", name: "a")], target: root, stored: [refusedEdit("mine", name: "a")]
        )
        #expect(elsewhere.conflictCopies.isEmpty && elsewhere.withheldIncomingOcIds == ["theirs"])
    }

    @Test func anIdentifierThatBelongsToAConflictCopyIsLeftOut() throws {
        // The server still lists the original of a copy that has its identifier.
        let copy = ItemMetadataRecord(RuleFixture.item("mine", name: "a (conflicted copy)", status: .uploadConflictCopy, uploaded: false))
        let original = try plan([RuleFixture.item("mine", name: "a")], stored: [copy])
        #expect(original.discardedOriginalIds == ["mine"])
        #expect(original.movingOcIds.isEmpty && original.withheldIncomingOcIds.isEmpty)

        // An edit becomes a copy in this listing, while its original is listed under another name.
        let renamed = try plan([RuleFixture.item("theirs", name: "a"), RuleFixture.item("mine", name: "b")], stored: [refusedEdit("mine", name: "a")])
        #expect(renamed.discardedOriginalIds == ["mine"])
        #expect(renamed.conflictCopies.map(\.fileName) == ["a (conflicted copy)"])
    }

    @Test func theMovesBehindAPendingUploadKeepTheirOrder() {
        let plan = ListingMergePlan(
            movingOcIds: ["edit", "a", "b"],
            predecessors: ["a": ["edit"], "b": ["a"], "c": ["d"]],
            hasPendingUploads: true,
            withheldIncomingOcIds: [],
            discardedOriginalIds: [],
            localCopyIdsByServerId: [:],
            conflictCopies: []
        )

        #expect(plan.pendingMovePredecessors(movedUploads: ["edit"]) == ["a": ["edit"]])
        #expect(plan.pendingMovePredecessors(movedUploads: ["b"]) == ["b": ["a"], "a": ["edit"]])
        #expect(plan.pendingMovePredecessors(movedUploads: []).isEmpty)
    }
}
