//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import Testing

/// What the state of a row allows an upload to do, without a database.
@Suite("Pending upload rules")
struct PendingUploadRulesTests {
    private let account = RuleFixture.account
    private let version = Data("v1".utf8)

    private func receipt(_ digest: String = "digest1", attempted: String? = nil) -> String {
        UploadRecovery.conflictCopyVerification(digest: digest, ocId: "server", attemptedDigest: attempted).makeSessionIdentifier()
    }

    private func copy(session: String?) -> ItemMetadataRecord {
        ItemMetadataRecord(RuleFixture.item("copy", etag: "", status: .uploadConflictCopy, uploaded: false, session: session))
    }

    // MARK: - Starting

    private func recovery(_ start: ItemMetadataRecord.ContentUploadStart) -> UploadRecovery? {
        if case let .attempt(session) = start { UploadRecovery(session: session) } else { nil }
    }

    @Test func aConflictCopyIsStagedAndVerifiedAfterAnInterruption() {
        let new = copy(session: nil).contentUploadStart(replacingVerificationSession: nil, conflictCopyAttempt: nil)
        #expect(recovery(new)?.isConflictCopyStaging == true)

        let interrupted = copy(session: "sent").contentUploadStart(replacingVerificationSession: nil, conflictCopyAttempt: nil)
        let unknown = recovery(interrupted)?.conflictCopyReceipt
        #expect(unknown != nil && unknown?.digest == nil && unknown?.ocId == nil)

        let accepted = copy(session: receipt()).contentUploadStart(replacingVerificationSession: nil, conflictCopyAttempt: nil)
        #expect(accepted == .verifiesEarlierAttempt)
    }

    @Test func anotherEditOfAnAcceptedCopyNeedsItsVerifiedContents() {
        let session = receipt("digest1", attempted: "digest2")
        let row = copy(session: session)
        func start(verified: String, replacing: String) -> ItemMetadataRecord.ContentUploadStart {
            row.contentUploadStart(replacingVerificationSession: replacing, conflictCopyAttempt: (verified, "digest3"))
        }

        for digest in ["digest1", "digest2"] {
            let next = recovery(start(verified: digest, replacing: session))?.conflictCopyReceipt
            #expect(next?.digest == digest && next?.ocId == "server" && next?.attemptedDigest == "digest3")
        }
        #expect(start(verified: "digest9", replacing: session) == .refused)
        #expect(start(verified: "digest1", replacing: "another") == .refused)
        #expect(row.contentUploadStart(replacingVerificationSession: session, conflictCopyAttempt: nil) == .refused)
    }

    // MARK: - Base version

    private func validate(_ row: ItemMetadataRecord, base: Data, allowsFirstSync: Bool = false, at path: String? = nil) throws {
        try row.validateContentUpload(at: path ?? row.remotePath(), of: account, baseVersion: base, allowsFirstSyncUpload: allowsFirstSync)
    }

    @Test func aRefusedEditNeedsTheVersionTheServerHas() {
        let refused = ItemMetadataRecord(RuleFixture.item("a", status: .uploadError))
        #expect(throws: Never.self) { try validate(refused, base: version) }
        #expect(throws: UploadReconciliationError.versionConflict) { try validate(refused, base: Data("v0".utf8)) }
        #expect(throws: UploadReconciliationError.awaitingListing) { try validate(refused, base: Data()) }
        #expect(throws: UploadReconciliationError.awaitingListing) { try validate(refused, base: version, at: account.davFilesUrl + "/elsewhere") }
    }

    @Test func aConflictWaitsForAListing() {
        let waiting = ItemMetadataRecord(RuleFixture.item("a", status: .uploadError, session: UploadRecovery.conflict(needsRefresh: true).makeSessionIdentifier()))
        let refreshed = ItemMetadataRecord(RuleFixture.item("a", status: .uploadError, session: UploadRecovery.conflict(needsRefresh: false).makeSessionIdentifier()))
        #expect(throws: UploadReconciliationError.versionConflict) { try validate(waiting, base: version) }
        #expect(throws: Never.self) { try validate(refreshed, base: version) }
        #expect(throws: UploadReconciliationError.versionConflict) {
            try validate(refreshed, base: NSFileProviderItemVersion.beforeFirstSyncComponent, allowsFirstSync: true)
        }
    }

    // MARK: - Results

    @Test func aLateAnswerBelongsToItsOwnAttempt() {
        let attempted = RuleFixture.item("a", status: .uploading, session: "first")
        func isCurrent(_ change: (inout ItemMetadataRecord) -> Void) -> Bool {
            RuleFixture.row(attempted, change).isCurrentAttempt(attempted)
        }

        #expect(isCurrent { _ in })
        #expect(!isCurrent { $0.session = "second" })
        #expect(!isCurrent { $0.deleted = true })
        #expect(!isCurrent { $0.account = "other" })
        #expect(!isCurrent { $0.status = Status.normal.rawValue })
        #expect(!ItemMetadataRecord(RuleFixture.item("a", status: .uploading)).isCurrentAttempt(RuleFixture.item("a", status: .uploading)))
    }

    private func accept(_ row: ItemMetadataRecord, as ocId: String?, verifiedPath: String? = nil, sentTo path: String? = nil) throws {
        try row.validateAcceptedUpload(uploadedOcId: ocId, verifiedRemotePath: verifiedPath, destination: path ?? row.remotePath(), of: account)
    }

    @Test func anAnswerForAnotherFileIsNotAccepted() {
        let edit = ItemMetadataRecord(RuleFixture.item("a", status: .uploading))
        let elsewhere = account.davFilesUrl + "/elsewhere"
        #expect(throws: Never.self) { try accept(edit, as: "a") }
        #expect(throws: Never.self) { try accept(edit, as: nil) }
        #expect(throws: UploadReconciliationError.awaitingListing) { try accept(edit, as: "b") }
        #expect(throws: Never.self) { try accept(edit, as: "a", sentTo: elsewhere) }
        #expect(throws: (any Error).self) { try accept(edit, as: nil, sentTo: elsewhere) }
        #expect(throws: (any Error).self) { try accept(edit, as: "a", verifiedPath: elsewhere) }
    }

    @Test func aConflictCopyNeedsAnIdentifierOfItsOwn() {
        let copy = copy(session: receipt())
        #expect(throws: Never.self) { try accept(copy, as: "server") }
        for ocId in [nil, "", "copy", "other"] {
            #expect(throws: (any Error).self) { try accept(copy, as: ocId) }
        }
    }

    @Test func aFailureKeepsWhatTheNextAttemptNeeds() {
        func failed(_ item: SendableItemMetadata, conflict: Bool = false, awaiting: Bool = false) -> ItemMetadataRecord {
            RuleFixture.row(item) {
                $0.lockToken = "stale"
                $0.failUpload(errorDescription: "refused", staleLockToken: "stale", serverVersionConflict: conflict, awaitingReconciliation: awaiting, recovery: nil)
            }
        }
        let sent = RuleFixture.item("a", status: .uploading, uploaded: false)

        let plain = failed(sent)
        #expect(plain.status == Status.uploadError.rawValue && !plain.uploaded && plain.syncTime == sent.syncTime)
        #expect(plain.lockToken == nil && plain.session == "" && plain.sessionError == "refused")
        let conflict = failed(sent, conflict: true)
        #expect(conflict.uploaded && conflict.syncTime > sent.syncTime)
        let awaiting = failed(sent, conflict: true, awaiting: true)
        #expect(awaiting.status == Status.uploadAwaitingReconciliation.rawValue && !awaiting.uploaded && awaiting.syncTime > sent.syncTime)
        #expect(failed(copy(session: "sent").metadata, conflict: true).status == Status.uploadConflictCopy.rawValue)
    }

    // MARK: - Names

    @Test func theNameOfAConflictCopyFitsAndIsFree() {
        #expect(ConflictCopyName.make("a.txt", reserving: []) == "a (conflicted copy).txt")
        #expect(ConflictCopyName.make("a.txt", reserving: [ConflictCopyName.key("A (Conflicted Copy).TXT")]) == "a (conflicted copy 2).txt")
        #expect(ConflictCopyName.isName("a (conflicted copy 12).txt", ofCopyOf: "a.txt"))
        #expect(!ConflictCopyName.isName("a (conflicted copy).txt", ofCopyOf: "abc.txt"))
        #expect(!ConflictCopyName.isName("a (conflicted copy).t", ofCopyOf: "a.txt"))
        for name in [String(repeating: "ä", count: 125) + ".txt", "a." + String(repeating: "x", count: 253)] {
            let copy = ConflictCopyName.make(name, reserving: [])
            #expect(ConflictCopyName.isName(copy, ofCopyOf: name))
            #expect(!ConflictCopyName.isName(name, ofCopyOf: name))
            #expect(!ConflictCopyName.isName(copy, ofCopyOf: "Another.txt"))
            #expect(copy.utf8.count <= 255 && copy.contains(" (conflicted copy)"))
        }
    }
}
