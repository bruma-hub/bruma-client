//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderXPC
import Testing

/// What a canceled upload means for the next offer, and how an offer ends whose upload was canceled, without a database.
@Suite("Rules of canceled uploads")
struct CancelledUploadRulesTests {
    typealias Rules = CancelledUploadRules
    typealias Offer = CancelledUploadRules.Offer

    private static let edit = Offer(hasContents: true, isInTrash: false, isNew: false, isTrashedThere: false, mayHaveArrived: false)

    private static func edit(_ change: (inout Offer) -> Void) -> Offer {
        var offer = edit
        change(&offer)
        return offer
    }

    @Test(arguments: [
        (edit, .hold), (edit { $0.isNew = true }, .hold), (edit { $0.isTrashedThere = true }, .hold),
        // Something that arrived before does not matter once it was looked for.
        (edit { $0.mayHaveArrived = true }, .hold),
        (edit { $0.hasContents = false }, .hold), (edit { $0.hasContents = false; $0.isInTrash = true }, .hold),
        (edit { $0.isInTrash = true }, .leaveEditBehind), (edit { $0.isInTrash = true; $0.isTrashedThere = true }, .hold),
        (edit { $0.isInTrash = true; $0.isNew = true }, .discard)
    ] as [(Offer, CancelledUploadRules.Reaction)])
    func aCancelledUploadStaysCancelled(offer: Offer, reaction: CancelledUploadRules.Reaction) {
        #expect(Rules.reaction(in: .cancelled, to: offer) == reaction)
        if !offer.mayHaveArrived {
            #expect(Rules.reaction(in: .cancelling, to: offer) == reaction, "Nothing was sent, so there is nothing to look for.")
        }
    }

    @Test(arguments: [false, true])
    func whatMayHaveArrivedIsLookedFor(isInTrash: Bool) {
        #expect(Rules.reaction(in: .cancelling, to: Self.edit { $0.mayHaveArrived = true; $0.isInTrash = isInTrash }) == .look)
        #expect(Rules.reaction(in: .cancelling, to: Self.edit { $0.mayHaveArrived = true; $0.hasContents = false }) == .hold)
    }

    @Test func onlyContentsAreUploadedAfterTheAnswer() {
        #expect(Rules.reaction(in: .released, to: Self.edit) == .upload)
        #expect(Rules.reaction(in: .released, to: Self.edit { $0.hasContents = false }) == .hold)
    }

    private static let stopped = ServerAccess.Evidence(stoppedSending: true)
    private static let unanswered = ServerAccess.Evidence(hasUnansweredWrite: true)
    private static let unread = ServerAccess.Evidence(hasUnansweredRead: true)

    @Test(arguments: [
        // Nothing arrived, whatever went wrong.
        (.failed(.serverUnreachable), false, unread, false, .cancelled), (.undecided, false, .init(), false, .cancelled), (.failed(.temporary), false, stopped, false, .cancelled),
        // An earlier attempt may have, and this one got as far as sending again.
        (.failed(.temporary), false, stopped, true, .cancelled),
        // The server says what it has instead.
        (.failed(.deletedOnServer), true, .init(), true, .cancelled), (.failed(.nameTaken), false, .init(), true, .cancelled), (.failed(.storageFull), false, .init(), true, .cancelled),
        // Sent just now without an answer: only another look tells.
        (.failed(.serverUnreachable), false, unanswered, true, .undecided), (.failed(.serverUnreachable), false, unanswered, false, .undecided),
        (.failed(.temporary), false, .init(), true, .undecided), (.undecided, false, .init(), true, .undecided), (.undecided, false, unread, true, .undecided),
        // The look got no answer.
        (.failed(.serverUnreachable), false, unread, true, .unknown), (.failed(.temporary), false, unread, true, .unknown),
        (.failed(.unconfirmedUpload), false, .init(), true, .unknown), (.failed(.notPermitted), false, .init(), true, .unknown), (.failed(.signInRequired), false, .init(), true, .unknown)
    ] as [(ErrorPolicy.Answer, Bool, ServerAccess.Evidence, Bool, CancelledUploadRules.End)])
    func anOfferEndsOnWhatIsKnown(answer: ErrorPolicy.Answer, isDeletedThere: Bool, evidence: ServerAccess.Evidence, mayHaveArrived: Bool, end: CancelledUploadRules.End) {
        #expect(Rules.end(of: answer, isDeletedThere: isDeletedThere, evidence: evidence, mayHaveArrived: mayHaveArrived, mayStillArrive: false) == end)
    }

    @Test(arguments: [
        (.failed(.temporary), false, .init(stoppedSending: true, hasEarlierAttempt: true)), (.failed(.deletedOnServer), true, .init()), (.failed(.nameTaken), false, .init()), (.failed(.storageFull), false, .init())
    ] as [(ErrorPolicy.Answer, Bool, ServerAccess.Evidence)])
    func whatCanStillArriveIsNotSaidToBeMissing(answer: ErrorPolicy.Answer, isDeletedThere: Bool, evidence: ServerAccess.Evidence) {
        #expect(Rules.end(of: answer, isDeletedThere: isDeletedThere, evidence: evidence, mayHaveArrived: true, mayStillArrive: true) == .undecided)
        #expect(Rules.end(of: answer, isDeletedThere: isDeletedThere, evidence: evidence, mayHaveArrived: false, mayStillArrive: false) == .cancelled)
    }

    /// The server has what was sent before, so these contents were never there.
    @Test(arguments: [false, true])
    func whatWasSavedSinceTheArrivedContentsIsCancelledAtOnce(mayStillArrive: Bool) {
        let evidence = ServerAccess.Evidence(stoppedSending: true, foundEarlierContents: true)
        #expect(Rules.end(of: .failed(.temporary), isDeletedThere: false, evidence: evidence, mayHaveArrived: true, mayStillArrive: mayStillArrive) == .cancelled)
    }

    @Test func theOnlyAttemptThatDidNotSendEverythingIsCancelledAtOnce() {
        #expect(Rules.end(of: .failed(.temporary), isDeletedThere: false, evidence: .init(stoppedSending: true), mayHaveArrived: true, mayStillArrive: true) == .cancelled)
    }

    @Test func theServerMayWorkOnAWriteForAnHour() {
        #expect(Rules.mayStillArrive(sentBefore: 0, at: Date(timeIntervalSinceReferenceDate: 3599)))
        #expect(!Rules.mayStillArrive(sentBefore: 0, at: Date(timeIntervalSinceReferenceDate: 3600)))
    }
}
