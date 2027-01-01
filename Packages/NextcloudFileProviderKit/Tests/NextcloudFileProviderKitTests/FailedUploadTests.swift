//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudKit
import Testing

/// What a failed upload leaves to verify, without a server.
@Suite("Failed uploads")
struct FailedUploadTests {
    private static let refused = NKError(statusCode: 412, fallbackDescription: "")
    private static let timedOut = NKError(statusCode: 504, fallbackDescription: "")
    private static let guarded = UploadRecovery.conflict(needsRefresh: false)

    private func failure(_ error: NKError, ofCopy isConflictCopy: Bool = false, after earlier: UploadRecovery? = nil, started: Bool = true) -> FailedUpload {
        FailedUpload(
            error: error,
            isConflictCopy: isConflictCopy,
            earlierRecovery: earlier,
            unconfirmedReceipt: isConflictCopy ? nil : .editVerification(digest: "edit", destination: "", baseETag: "v1"),
            confirmedReceipt: isConflictCopy ? nil : .editVerification(digest: "edit", destination: "", baseETag: nil),
            startedDestinationWrite: started
        )
    }

    @Test func onlyAStartedWriteCanHaveArrived() {
        #expect(failure(Self.timedOut).recovery(serverHasAnotherVersion: false)?.editReceipt?.baseETag == "v1")
        #expect(failure(Self.timedOut, started: false).recovery(serverHasAnotherVersion: false) == nil)

        let withoutReadback = failure(.errorChunkMoveFile).recovery(serverHasAnotherVersion: false)?.editReceipt
        #expect(withoutReadback != nil && withoutReadback?.baseETag == nil)
    }

    @Test func aRefusedEditWaitsForAListingOrForTheNewVersion() {
        #expect(failure(Self.refused).awaitsListing)
        #expect(!failure(Self.refused).needsVersionCheck)

        let again = failure(Self.refused, after: Self.guarded)
        #expect(!again.awaitsListing)
        #expect(again.needsVersionCheck)
        #expect(again.recovery(serverHasAnotherVersion: false)?.conflictNeedsRefresh == false)
        #expect(again.recovery(serverHasAnotherVersion: true)?.conflictNeedsRefresh == true)
    }

    @Test func aFirstCopyThatMayHaveArrivedIsNotSentAgain() {
        let unknown = failure(Self.timedOut, ofCopy: true, after: .conflictCopyStaging)
        #expect(unknown.needsExplicitCopyRecovery)
        #expect(unknown.recovery(serverHasAnotherVersion: false)?.conflictCopyReceipt.map { $0.digest == nil && $0.ocId == nil } == true)

        let unsent = failure(Self.timedOut, ofCopy: true, after: .conflictCopyStaging, started: false)
        #expect(!unsent.needsExplicitCopyRecovery)
        #expect(unsent.recovery(serverHasAnotherVersion: false) == nil)
    }

    @Test func aNewerEditOfACopyIsForgottenOnlyIfItDidNotArrive() {
        let earlier = UploadRecovery.conflictCopyVerification(digest: "accepted", ocId: "copy", attemptedDigest: "newer")
        func attempted(_ error: NKError, started: Bool = true) -> String? {
            let receipt = failure(error, ofCopy: true, after: earlier, started: started).recovery(serverHasAnotherVersion: false)?.conflictCopyReceipt
            #expect(receipt?.digest == "accepted" && receipt?.ocId == "copy")
            return receipt?.attemptedDigest
        }
        #expect(attempted(Self.timedOut) == "newer")
        #expect(attempted(Self.timedOut, started: false) == nil)
        #expect(attempted(Self.refused) == nil)
    }
}
