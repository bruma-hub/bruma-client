// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import FileProvider
import Foundation
import Testing

struct SyncStateTests {
    private static let problem = SyncProblem(path: "/Docs/a.txt", name: "a.txt", reason: "")
    private static let quotaProblem = SyncProblem(path: "/b.mov", name: "b.mov", reason: "", isQuota: true)

    private static func status(_ change: (inout AccountStatus) -> Void = { _ in }) -> AccountStatus {
        var status = AccountStatus(isFolderEnabled: true, engine: .idle)
        change(&status)
        return status
    }

    private static func held(_ id: String) -> SyncProblem {
        SyncProblem(path: id, name: id, reason: "", waitsForServer: true, itemIdentifier: id)
    }

    private static func pending(_ waiting: Set<String>, folders: Set<String> = [], isComplete: Bool = true) -> PendingItems {
        PendingItems(problems: [], isComplete: isComplete, waitingFiles: waiting, folders: folders)
    }

    @Test func pausedComesAfterItemsNotSyncedAndBeforeOffline() {
        var status = Self.status { $0.isPaused = true; $0.problems = [Self.problem]; $0.serverError = .unreachable }
        #expect(SyncState.of(status) == .notSynced(1))
        status.problems = []
        #expect(SyncState.of(status) == .paused)
        #expect(SyncState.overall([Self.status { $0.serverError = .unreachable }, status]) == .paused)
        #expect(SyncState.overall([status, Self.status { $0.problems = [Self.problem] }]) == .notSynced(1))
    }

    @Test func heldChangesAreNotListedAsErrors() {
        let status = Self.status {
            $0.isPaused = true
            $0.problems = [Self.held("1"), Self.held("2")]
            $0.waitingUploads = ["1"]
        }
        #expect(SyncState.of(status) == .paused)
    }

    @Test func aHeldFileInBothListsIsCountedOnce() {
        let status = Self.status {
            $0.isPaused = true
            $0.problems = [Self.held("1"), Self.held("2")]
            $0.pendingItems = Self.pending(["1", "3"])
        }
        #expect(status.filesWaiting == 3)
    }

    @Test func heldChangesACutListLeavesOutAreCounted() {
        let status = Self.status {
            $0.isPaused = true
            $0.problems = [Self.held("1")]
            $0.heldBeyondList = ["2", "3"]
            $0.pendingItems = Self.pending(["1", "2"])
        }
        #expect(status.filesWaiting == 3)
    }

    @Test func foldersAreNotCountedAsWaitingFiles() {
        let status = Self.status {
            $0.isPaused = true
            $0.problems = [Self.held("folder")]
            $0.pendingItems = Self.pending(["folder", "file"], folders: ["folder"])
        }
        #expect(status.filesWaiting == 1)
    }

    @Test func noCountIsSaidWhenItIsNotKnown() {
        var status = Self.status { $0.isPaused = true; $0.problems = [Self.held("1")] }
        #expect(status.filesWaiting == nil)
        status.pendingItems = Self.pending(["1"], isComplete: false)
        #expect(status.filesWaiting == nil)
        status.pendingItems = Self.pending(["1"])
        status.unlistedProblems = 4
        #expect(status.filesWaiting == nil)
    }

    // Each step removes the reason for the state before it.
    @Test func prioritiesAreInOrder() {
        var status = AccountStatus(
            isFolderEnabled: false, needsSignIn: true, serverError: .unreachable, engine: .unknown,
            problems: [Self.quotaProblem, Self.problem]
        )
        #expect(SyncState.of(status) == .folderOff)
        status.isFolderEnabled = true
        #expect(SyncState.of(status) == .signInRequired)
        status.needsSignIn = false
        #expect(SyncState.of(status) == .storageFull)
        status.problems = [Self.problem]
        #expect(SyncState.of(status) == .notSynced(1))
        status.problems = []
        #expect(SyncState.of(status) == .offline)
        status.serverError = .unavailable
        #expect(SyncState.of(status) == .serverUnavailable)
        status.serverError = nil
        #expect(SyncState.of(status) == .connecting)
        status.engine = .syncing
        #expect(SyncState.of(status) == .syncing)
        status.engine = .idle
        #expect(SyncState.of(status) == .upToDate)
    }

    /// Nothing is wrong, but the server does not have everything.
    @Test func whatIsOnlyHereIsSaidInPlaceOfUpToDate() {
        #expect(SyncState.of(Self.status { $0.onlyHere = 2 }) == .onlyOnThisMac(2))
        #expect(SyncState.of(Self.status { $0.onlyHere = 2; $0.problems = [Self.problem] }) == .notSynced(1))
        #expect(SyncState.of(Self.status { $0.onlyHere = 2; $0.serverError = .unreachable }) == .offline)
        #expect(SyncState.of(Self.status { $0.onlyHere = 2; $0.engine = .syncing }) == .syncing)
        #expect(SyncState.overall([Self.status(), Self.status { $0.onlyHere = 2 }, Self.status { $0.onlyHere = 1 }]) == .onlyOnThisMac(3))
    }

    @Test func missingKeptFilesAreSaidInPlaceOfUpToDate() {
        #expect(SyncState.of(Self.status { $0.kept = .missing(1240) }) == .downloadsLeft(1240))
        #expect(SyncState.of(Self.status { $0.kept = .checking }) == .checkingDownloads)
        #expect(SyncState.of(Self.status { $0.kept = .complete }) == .upToDate)
        #expect(SyncState.of(Self.status { $0.kept = .missing(3); $0.problems = [Self.problem] }) == .notSynced(1))
        #expect(SyncState.of(Self.status { $0.kept = .missing(3); $0.engine = .syncing }) == .syncing)
        #expect(StatusText.title(.downloadsLeft(1240)) == "1,240 Files to Download")
        #expect(StatusText.title(.downloadsLeft(1)) == "1 File to Download")
    }

    /// A count is not given while one account is still listing.
    @Test func foldersWhichCouldNotBeReadAreNeverAllOnThisMac() {
        #expect(SyncState.of(Self.status { $0.kept = .unreadable(3) }) == .downloadsLeft(3))
        #expect(SyncState.of(Self.status { $0.kept = .unreadable(0) }) == .notSynced(nil))
        #expect(StatusText.kept(.unreadable(3)) == "3 files still to download; some folders could not be read")
        #expect(StatusText.kept(.unreadable(0)) == "Some folders could not be read")
    }

    @Test func keptFilesAreCountedAcrossAccounts() {
        let two = Self.status { $0.kept = .missing(2) }
        #expect(SyncState.overall([two, Self.status { $0.kept = .missing(3) }, Self.status()]) == .downloadsLeft(5))
        #expect(SyncState.overall([two, Self.status { $0.kept = .checking }]) == .checkingDownloads)
    }

    @Test func allKeptIsNotClaimedWhileTheServerIsUnknown() {
        for status in [
            Self.status { $0.kept = .complete; $0.serverError = .unreachable },
            Self.status { $0.kept = .complete; $0.hasUnreadChanges = true },
            Self.status { $0.kept = .complete; $0.isAwaitingImport = true },
            Self.status { $0.kept = .complete; $0.engine = .unknown },
        ] {
            #expect(status.claimedKept == .checking)
        }
        #expect(Self.status { $0.kept = .missing(2); $0.serverError = .unreachable }.claimedKept == .missing(2))
        #expect(Self.status().claimedKept == nil)
    }

    @Test func aCancelledUploadIsNoProblem() {
        let cancelled = NSFileProviderError(.cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.userCancelled) as NSError])
        #expect(SyncProblem(path: "/a", name: "a", error: cancelled) == nil)
        #expect(SyncProblem(path: "/a", name: "a", error: NSFileProviderError(.cannotSynchronize)) != nil)
        #expect(SyncProblem(path: "/a", name: "a", error: CocoaError(.userCancelled)) != nil)
    }

    /// For some seconds macOS lists the error from before the user canceled.
    @Test func whatMacOSListsAboutACancelledUploadIsOutdated() {
        let earlier = SyncProblem(path: "/a", name: "a", reason: "earlier", itemIdentifier: "a")
        let other = SyncProblem(path: "/b", name: "b", reason: "", itemIdentifier: "b")
        var list = ProblemList()
        list.update(with: PendingItems(problems: [earlier, other], isComplete: true))
        #expect(list.items(and: [], canceled: ["a"]) == [other])
        #expect(list.items(and: []) == [earlier, other])
        let trashing = SyncProblem(path: "/a", name: "a", reason: "not moved to the Trash", itemIdentifier: "a")
        #expect(list.items(and: [trashing], canceled: ["a"]) == [other, trashing])
    }

    @Test func aFailureWithoutKnownProblemsHasNoCount() {
        #expect(SyncState.of(Self.status { $0.engine = .failed }) == .notSynced(nil))
        #expect(SyncState.of(Self.status { $0.engine = .failed; $0.serverError = .unreachable }) == .notSynced(nil))
        let other = SyncProblem(path: "/c", name: "c", reason: "")
        #expect(SyncState.of(Self.status { $0.engine = .failed; $0.problems = [Self.problem, other] }) == .notSynced(2))
    }

    // An outage explains why the server could not be read, but not why an item was not uploaded.
    @Test func changesThatCouldNotBeReadAreLessUrgentThanAnOutage() {
        let unread = SyncProblem(path: "", name: "", failure: .serverUnreachable, isReading: true)
        #expect(SyncState.of(Self.status { $0.problems = [unread] }) == .notSynced(nil))
        #expect(SyncState.of(Self.status { $0.problems = [unread]; $0.engine = .unknown }) == .notSynced(nil))
        #expect(SyncState.of(Self.status { $0.problems = [unread]; $0.serverError = .unreachable }) == .offline)
        #expect(SyncState.of(Self.status { $0.problems = [unread, Self.problem]; $0.serverError = .unreachable }) == .notSynced(1))
    }

    @Test func itemsThatWaitForAServerWhichDoesNotAnswerAreNotCalledNotSynced() {
        let waiting = SyncProblem(path: "/w", name: "w", reason: "", waitsForServer: true, itemIdentifier: "w")
        let offline = Self.status { $0.problems = [waiting]; $0.waitingUploads = ["w"]; $0.serverError = .unreachable }
        #expect(SyncState.of(offline) == .offline)
        #expect(SyncState.of(Self.status { $0.problems = [waiting] }) == .notSynced(1))
        #expect(SyncState.of(Self.status { $0.problems = [waiting, Self.problem]; $0.serverError = .unavailable }) == .notSynced(1))
        #expect(SyncState.of(Self.status { $0.problems = [waiting]; $0.askedItems = ["w"]; $0.serverError = .unreachable }) == .notSynced(1))
    }

    @Test func aFolderWhichMacOSHasNotReadAgainIsNotCalledSyncingOrUpToDate() {
        for engine in [EngineActivity.unknown, .idle, .syncing] {
            #expect(SyncState.of(Self.status { $0.isAwaitingImport = true; $0.engine = engine }) == .waitingForMacOS)
        }
        #expect(SyncState.of(Self.status { $0.isAwaitingImport = true; $0.serverError = .unreachable }) == .offline)
        #expect(SyncState.of(Self.status { $0.isAwaitingImport = true; $0.problems = [Self.problem] }) == .notSynced(1))
        #expect(SyncState.overall([Self.status { $0.engine = .syncing }, Self.status { $0.isAwaitingImport = true }]) == .waitingForMacOS)
    }

    @Test func waitingForMacOSHidesNothingThatNeedsTheUser() {
        #expect(SyncState.of(Self.status { $0.isAwaitingImport = true; $0.onlyHere = 2 }) == .onlyOnThisMac(2))
        let awaiting = Self.status { $0.isAwaitingImport = true }
        #expect(SyncState.overall([awaiting], needsAttention: true) == .needsAttention)
        #expect(SyncState.overall([awaiting, Self.status { $0.onlyHere = 1 }]) == .onlyOnThisMac(1))
        #expect(SyncState.of(Self.status { $0.isAwaitingImport = true; $0.askedItems = ["q"] }) == .notSynced(1))
    }

    @Test func countsWhatACutListLeavesOut() {
        #expect(SyncState.of(Self.status { $0.problems = [Self.problem]; $0.unlistedProblems = 7 }) == .notSynced(8))
        #expect(SyncState.of(Self.status { $0.problems = [Self.problem]; $0.unlistedProblems = 7; $0.waitingUploads = ["waiting"] }) == .notSynced(8))
    }

    @Test(arguments: [
        (ServerError.unreachable, SyncState.offline), (.unavailable, .serverUnavailable),
        (.unexpectedResponse(500), .serverUnavailable), (.insecureRedirect, .serverUnavailable),
        (.unauthorized, .signInRequired), (.cancelled, .upToDate),
    ])
    func namesTheServerError(error: ServerError, state: SyncState) {
        #expect(SyncState.of(Self.status { $0.serverError = error }) == state)
    }

    @Test func overallIsTheMostUrgent() {
        #expect(SyncState.overall([]) == .noAccount)
        let ordered = [
            Self.status { $0.isFolderEnabled = false }, Self.status { $0.needsSignIn = true },
            Self.status { $0.problems = [Self.quotaProblem] }, Self.status { $0.problems = [Self.problem] },
            Self.status { $0.serverError = .unreachable }, Self.status { $0.serverError = .unavailable },
            Self.status { $0.engine = .unknown }, Self.status { $0.engine = .syncing }, Self.status(),
        ]
        for index in ordered.indices {
            #expect(SyncState.overall(ordered[index...].reversed()) == SyncState.of(ordered[index]))
        }
    }

    @Test func overallCountsTheProblemsOfAllAccounts() {
        let known = Self.status { $0.problems = [Self.problem] }
        #expect(SyncState.overall([known, known]) == .notSynced(2))
        #expect(SyncState.overall([known, Self.status { $0.engine = .failed }]) == .notSynced(nil))
    }

    @Test func readsTheReportsOfTheEngine() {
        #expect(EngineActivity(report: "SYNC_STARTED") == .syncing)
        #expect(EngineActivity(report: "SYNC_FINISHED") == .idle)
        #expect(EngineActivity(report: "SYNC_FAILED") == .failed)
        #expect(EngineActivity(report: "SYNC_PAUSED") == nil)
    }

    // MARK: - Problems

    private func problem(_ error: any Error) -> SyncProblem? { SyncProblem(path: "/a", name: "a", error: error) }

    private static let refused = NSFileProviderError(
        .cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileWriteNoPermission) as NSError]
    )

    private static let inTrash = NSFileProviderError(
        .cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileWriteVolumeReadOnly) as NSError]
    )

    private static let neverDownloaded = NSFileProviderError(
        .cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileReadNoSuchFile) as NSError]
    )

    private static let unconfirmed = NSFileProviderError(
        .cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileWriteFileExists) as NSError]
    )

    @Test func onlyAFullServerIsAQuotaProblem() {
        #expect(problem(NSFileProviderError(.insufficientQuota))?.isQuota == true)
        #expect(problem(CocoaError(.fileWriteOutOfSpace))?.isQuota == false)
        #expect(problem(Self.refused)?.isQuota == false)
        #expect(problem(Self.inTrash)?.isQuota == false)
    }

    @Test func tellsMissingPermissionFromAPermanentFailure() {
        let refused = problem(Self.refused)?.reason
        #expect(refused == "You don’t have permission to change this item on the server.")
        #expect(problem(NSFileProviderError(.cannotSynchronize))?.reason != refused)
        #expect(problem(CocoaError(.fileWriteNoPermission))?.reason != refused)
    }

    @Test func everyFailureHasItsOwnReasonWithoutErrorText() {
        let secret = [NSLocalizedDescriptionKey: "raw text"]
        let errors: [any Error] = [
            NSFileProviderError(.insufficientQuota, userInfo: secret), NSFileProviderError(.serverUnreachable, userInfo: secret),
            NSFileProviderError(.notAuthenticated, userInfo: secret), NSFileProviderError(.cannotSynchronize, userInfo: secret),
            NSFileProviderError(.filenameCollision, userInfo: secret), NSFileProviderError(.noSuchItem, userInfo: secret),
            CocoaError(.fileWriteOutOfSpace, userInfo: secret), CocoaError(.fileWriteUnknown, userInfo: secret), Self.refused, Self.inTrash,
            Self.neverDownloaded, Self.unconfirmed,
        ]
        let reasons = errors.compactMap { problem($0)?.reason }
        #expect(Set(reasons).count == errors.count)
        #expect(!reasons.contains { $0.contains("raw text") })
    }

    @Test func anUnknownFailureIsAProblemToo() {
        #expect(problem(NSError(domain: "x", code: 1))?.reason == problem(CocoaError(.fileWriteUnknown))?.reason)
        #expect(problem(NSError(domain: "x", code: 1)) != nil)
    }

    @Test func findsTheFailureInsideAnother() {
        let wrapped = NSError(domain: "x", code: 1, userInfo: [NSUnderlyingErrorKey: NSFileProviderError(.insufficientQuota) as NSError])
        #expect(problem(wrapped)?.isQuota == true)
    }

    @Test func anExcludedItemIsNoProblem() {
        #expect(problem(NSFileProviderError(.excludedFromSync)) == nil)
    }

    @Test func aCompleteListReplacesWhatMacOSListedBefore() {
        var problems = ProblemList()
        problems.update(with: PendingItems(problems: [Self.problem], isComplete: true))
        #expect(problems.items(and: []) == [Self.problem])
        problems.update(with: PendingItems(problems: [], isComplete: true))
        #expect(problems.items(and: []).isEmpty)
    }

    // macOS never lists the first upload of a new file.
    @Test func theEnginesListDoesNotDependOnMacOS() {
        var problems = ProblemList()
        problems.update(with: PendingItems(problems: [Self.quotaProblem], isComplete: true))
        problems.update(with: PendingItems(problems: [], isComplete: true))
        #expect(problems.items(and: [Self.quotaProblem]) == [Self.quotaProblem])
        #expect(problems.items(and: []).isEmpty)
    }

    @Test func onlyAnUnreachableServerIsRetriedByItself() {
        #expect(problem(NSFileProviderError(.serverUnreachable))?.waitsForServer == true)
        #expect(problem(NSFileProviderError(.insufficientQuota))?.waitsForServer == false)
        #expect(problem(Self.refused)?.waitsForServer == false)
        #expect(problem(CocoaError(.fileWriteUnknown))?.waitsForServer == false)
    }

    @Test func anIncompleteListRemovesNothing() {
        var problems = ProblemList()
        problems.update(with: PendingItems(problems: [Self.quotaProblem], isComplete: true))
        problems.update(with: PendingItems(problems: [Self.problem], isComplete: false))
        #expect(problems.items(and: []) == [Self.quotaProblem, Self.problem])
    }

    @Test func thereIsOneProblemPerPathAndTheEngineKnowsTheReason() {
        var problems = ProblemList()
        problems.update(with: PendingItems(problems: [Self.problem, Self.problem], isComplete: true))
        #expect(problems.items(and: []).count == 1)
        #expect(problems.items(and: [SyncProblem(path: "Docs/a.txt", name: "a.txt", reason: "new")]).map(\.reason) == ["new"])
    }

    /// In the Trash, the server and macOS have different names and places for the same item.
    @Test func anItemIsOneProblemWhateverItsPathIs() {
        var problems = ProblemList()
        problems.update(with: PendingItems(
            problems: [SyncProblem(path: ".Trash/a.txt", name: "a.txt", failure: .temporary, itemIdentifier: "1")], isComplete: true
        ))
        let trashed = SyncProblem(path: "a.txt.d17", name: "a.txt.d17", failure: .serverUnreachable, itemIdentifier: "1")
        #expect(problems.items(and: [trashed]) == [trashed])
    }

    @Test func twoItemsAreTwoProblemsAlsoAtTheSamePath() {
        let first = SyncProblem(path: "a.txt", name: "a.txt", failure: .temporary, itemIdentifier: "1")
        let second = SyncProblem(path: "a.txt", name: "a.txt", failure: .temporary, itemIdentifier: "2")
        let unidentified = SyncProblem(path: "a.txt", name: "a.txt", failure: .temporary)
        let both = ProblemList().items(and: [first, second])
        #expect(both == [first, second])
        #expect(Set(both.map(\.id)).count == 2)
        #expect(ProblemList().items(and: [first, unidentified]).count == 1)
    }

    @Test func aFolderThatWasNotUploadedCountsAlsoWhenItCannotBeRead() {
        let item = SyncProblem(path: "Docs", name: "Docs", failure: .notPermitted)
        let unread = SyncProblem(path: "Docs", name: "Docs", failure: .temporary, isReading: true)
        #expect(ProblemList().items(and: [item, unread]) == [item])
        #expect(ProblemList().items(and: [unread, item]) == [item])
    }

    @Test func aProblemIsComparedWithItsOwnItemOnly() {
        var index = ProblemIndex()
        for number in 0 ..< 10000 {
            index.add(SyncProblem(path: "\(number)", name: "", reason: "", itemIdentifier: "\(number)"), at: number)
        }
        let problem = SyncProblem(path: "7000", name: "", reason: "", itemIdentifier: "7000")
        #expect(index.candidates(for: problem).map(\.count).reduce(0, +) == 1)
    }

    /// The index follows a problem which takes the place of another one.
    @Test func aReplacedProblemIsFoundAsWhatItIsNow() {
        let unidentified = SyncProblem(path: "a.txt", name: "a.txt", reason: "first")
        let identified = SyncProblem(path: "a.txt", name: "a.txt", reason: "second", itemIdentifier: "1")
        let moved = SyncProblem(path: "b.txt", name: "b.txt", reason: "third", itemIdentifier: "1")
        let other = SyncProblem(path: "a.txt", name: "a.txt", reason: "fourth")
        #expect(ProblemList().items(and: [unidentified, identified, moved, other]) == [moved, other])
    }

    /// macOS can list failures which the cut list of the engine leaves out.
    @Test func aFailureMacOSListsIsNotCountedAgainAsUnlisted() {
        func problem(_ number: Int) -> SyncProblem {
            SyncProblem(path: "\(number)", name: "", reason: "", itemIdentifier: "\(number)")
        }
        let report = EngineReport(problems: (0 ..< 500).map(problem), total: 600, hasReadRemoteChanges: true)
        #expect(report.unlistedProblems(beyond: report.problems) == 100)
        #expect(report.unlistedProblems(beyond: (0 ..< 530).map(problem)) == 70)
        #expect(report.unlistedProblems(beyond: (0 ..< 700).map(problem)) == 0)
        let complete = EngineReport(problems: [problem(1)], total: 1, hasReadRemoteChanges: true)
        #expect(complete.unlistedProblems(beyond: [problem(1), problem(2)]) == 0)
    }

    @Test(arguments: [0, 500, 501]) func theTotalIsTheEnginesCountAndWhatItDoesNotHave(_ count: Int) {
        func problem(_ name: String) -> SyncProblem { SyncProblem(path: name, name: "", reason: "", itemIdentifier: name) }
        let sent = (0 ..< min(count, 500)).map { problem("\($0)") }
        // Two operations of every item failed.
        let report = EngineReport(problems: sent, total: 2 * count, hasReadRemoteChanges: true, itemCount: count)
        let listed = sent + [problem("onlyMacOS")]
        let uncounted: Set = ["onlyMacOS"]
        #expect(report.unsentItems(of: listed) == ["onlyMacOS"])

        let unlisted = report.unlistedProblems(beyond: listed, uncounted: uncounted)

        // Of a complete list macOS's own items are in `listed` already.
        #expect(listed.count + unlisted == count + 1)
    }

    @Test func aTotalTheEngineDoesNotSayIsNotShownAsExact() {
        let report = EngineReport(problems: [Self.problem], total: 600, hasReadRemoteChanges: true, itemCount: -1)
        #expect(report.isTotalUnknown)
        #expect(report.itemCount == 600)
        #expect(SyncState.of(Self.status { $0.problems = [Self.problem]; $0.unlistedProblems = 599; $0.isTotalUnknown = true }) == .notSynced(nil))
    }

    @Test(arguments: [0, 500, 501]) func aQuestionTheCutListLeavesOutIsCounted(_ count: Int) {
        let copy = Question.Copy(id: "copy", name: "a", path: "a", digest: "d")
        let questions = (0 ..< min(count, 500)).map {
            Question(id: "\($0)", situation: .changedOnBothSides(copy), name: "a", path: "a", revision: 1, date: .distantPast)
        }
        let report = EngineReport(
            problems: [], questions: questions, total: 0, hasReadRemoteChanges: true, itemCount: count, unlistedQuestions: count - questions.count
        )

        let status = Self.status {
            $0.askedItems = Set(questions.map(\.id))
            $0.unlistedProblems = report.unlistedProblems(beyond: [])
        }

        #expect(SyncState.of(status) == (count == 0 ? SyncState.of(Self.status { _ in }) : .notSynced(count)))
    }

    @Test func noNumberIsSaidForACutListWhileTheServerDoesNotAnswer() {
        let waiting = SyncProblem(path: "/w", name: "w", reason: "", waitsForServer: true, itemIdentifier: "w")
        let status = Self.status { $0.problems = [waiting]; $0.unlistedProblems = 100; $0.serverError = .unreachable }
        #expect(SyncState.of(status) == .notSynced(nil))
    }

    @Test func whatCouldNotBeReadHasItsOwnWords() {
        let unread = SyncProblem(path: "", name: "", failure: .temporary, isReading: true)
        #expect(unread.isReading)
        #expect(!unread.name.isEmpty)
        #expect(unread.reason != SyncProblem(path: "a", name: "a", failure: .temporary).reason)
        let forbidden = SyncProblem(path: "Docs", name: "Docs", failure: .notPermitted, isReading: true)
        #expect(forbidden.name == "Docs")
        #expect(forbidden.reason != SyncProblem(path: "a", name: "a", failure: .notPermitted).reason)
        // Reading it again changes nothing, so the words for a passing problem would be wrong.
        let missing = SyncProblem(path: "Docs/a.txt", name: "a.txt", failure: .missing, isReading: true)
        #expect(missing.reason != unread.reason)
    }
}

struct OpenQuestionTests {
    @Test func anOpenQuestionIsNeverUpToDate() {
        var status = AccountStatus(isFolderEnabled: true, engine: .idle, askedItems: ["a"])
        #expect(SyncState.of(status) == .notSynced(1))
        status.engine = .syncing
        #expect(SyncState.of(status) == .notSynced(1))
        status.askedItems = []
        #expect(SyncState.of(status) == .syncing)
    }

    /// Such as a canceled upload of which nothing tells yet whether it arrived.
    @Test func aWaitingUploadIsNeverUpToDate() {
        #expect(SyncState.of(AccountStatus(isFolderEnabled: true, engine: .idle, waitingUploads: ["a"])) == .notSynced(1))
        let problem = SyncProblem(path: "a", name: "a", failure: .temporary, itemIdentifier: "a")
        #expect(SyncState.of(AccountStatus(isFolderEnabled: true, problems: [problem], askedItems: ["a"], waitingUploads: ["a"])) == .notSynced(1))
    }

    @Test func anItemWithAProblemAndAQuestionCountsOnce() {
        func problem(_ id: String, isReading: Bool = false) -> SyncProblem {
            SyncProblem(path: id, name: id, failure: .temporary, isReading: isReading, itemIdentifier: id)
        }
        #expect(SyncState.of(AccountStatus(isFolderEnabled: true, problems: [problem("a"), problem("b")], askedItems: ["a", "c"])) == .notSynced(3))
        #expect(SyncState.of(AccountStatus(isFolderEnabled: true, problems: [problem("a", isReading: true)], askedItems: ["a"])) == .notSynced(1))
    }
}

struct TransferProgressTests {
    private func progress(_ completed: Int64, of total: Int64, files: (Int, Int)? = nil) -> Progress {
        let progress = Progress(totalUnitCount: total)
        progress.completedUnitCount = completed
        if let files { (progress.fileCompletedCount, progress.fileTotalCount) = files }
        return progress
    }

    @Test func finishedTransfersHaveNoProgress() {
        #expect(TransferProgress(progress(1, of: 1)) == nil)
        #expect(TransferProgress(progress(0, of: 0)) == nil)
        #expect(TransferProgress(progress(0, of: -1)) == nil)
        #expect(TransferProgress.total([]) == nil)
    }

    @Test func countsTheFilesThatAreLeft() {
        #expect(TransferProgress(progress(10, of: 50, files: (1, 3))) == TransferProgress(completedBytes: 10, totalBytes: 50, fileCount: 2))
        #expect(TransferProgress(progress(10, of: 50)) == TransferProgress(completedBytes: 10, totalBytes: 50, fileCount: nil))
    }

    @Test func addsUploadsAndDownloads() {
        let uploads = TransferProgress(completedBytes: 1, totalBytes: 5, fileCount: 2)
        #expect(TransferProgress.total([uploads, uploads]) == TransferProgress(completedBytes: 2, totalBytes: 10, fileCount: 4))
        let unknown = TransferProgress(completedBytes: 1, totalBytes: 5, fileCount: nil)
        #expect(TransferProgress.total([uploads, unknown])?.fileCount == nil)
    }
}

struct NeedsAttentionTests {
    private let fine = AccountStatus(isFolderEnabled: true, engine: .idle)

    @Test func whatNeedsAttentionIsNeverUpToDate() {
        #expect(SyncState.overall([fine], needsAttention: true) == .needsAttention)
        #expect(SyncState.overall([], needsAttention: true) == .needsAttention)
        #expect(SyncState.overall([fine]) == .upToDate)
        #expect(SyncState.overall([]) == .noAccount)
    }

    @Test func whatIsMoreUrgentStays() {
        var offline = fine
        offline.serverError = .unreachable
        #expect(SyncState.overall([offline], needsAttention: true) == .offline)
        var onlyHere = fine
        onlyHere.onlyHere = 1
        #expect(SyncState.overall([fine, onlyHere], needsAttention: true) == .needsAttention)
    }

    /// From the worst to the best. No status stands for what no account's status says.
    private static let ranked: [(state: SyncState, status: AccountStatus?)] = {
        func status(_ change: (inout AccountStatus) -> Void) -> AccountStatus {
            var status = AccountStatus(isFolderEnabled: true, engine: .idle)
            change(&status)
            return status
        }
        return [
            (.folderOff, status { $0.isFolderEnabled = false }),
            (.folderMissing, status { $0.isFolderEnabled = false; $0.hasFolder = false }),
            (.signInRequired, status { $0.needsSignIn = true }),
            (.databaseProblem, status { $0.databaseProblem = DatabaseProblem(kind: .missing) }),
            (.storageFull, status { $0.problems = [SyncProblem(path: "a", name: "a", reason: "", isQuota: true)] }),
            (.notSynced(1), status { $0.problems = [SyncProblem(path: "a", name: "a", reason: "")] }),
            (.offline, status { $0.serverError = .unreachable }),
            (.serverUnavailable, status { $0.serverError = .unavailable }),
            (.connecting, status { $0.engine = .unknown }),
            (.syncing, status { $0.engine = .syncing }),
            (.needsAttention, nil),
            (.onlyOnThisMac(1), status { $0.onlyHere = 1 }),
            (.upToDate, status { _ in }),
        ]
    }()

    @Test func theWorseOfTwoStatesWins() {
        for (index, worse) in Self.ranked.enumerated() {
            for better in Self.ranked.dropFirst(index + 1) {
                let pair = [worse, better]
                let overall = SyncState.overall(pair.compactMap(\.status), needsAttention: pair.contains { $0.status == nil })
                #expect(overall == worse.state, "\(worse.state) and \(better.state)")
            }
        }
    }
}

struct DatabaseProblemTests {
    private let damaged = DatabaseProblem(kind: .damaged(.init(items: 2, uploads: nil)))

    @Test func anAccountWithADatabaseProblemIsNeverUpToDate() {
        var status = AccountStatus(isFolderEnabled: true, engine: .idle, databaseProblem: damaged)
        #expect(SyncState.of(status) == .databaseProblem)
        status.problems = [SyncProblem(path: "/a", name: "a", reason: "", isQuota: true)]
        #expect(SyncState.of(status) == .databaseProblem)
        #expect(SyncState.overall([AccountStatus(isFolderEnabled: true, engine: .idle), status]) == .databaseProblem)
        status.needsSignIn = true
        #expect(SyncState.of(status) == .signInRequired)
    }

    @Test(arguments: [
        (DatabaseProblem.Kind.damaged(.init()), [DatabaseProblem.Choice.repair, .notNow]),
        (.newerVersion, [.rebuild, .notNow]),
        (.missing, [.rebuild, .notNow]),
        (.cannotOpen(reason: "database or disk is full"), [.tryAgain])
    ])
    func theChoicesAreThoseOfTheDesign(kind: DatabaseProblem.Kind, choices: [DatabaseProblem.Choice]) {
        #expect(DatabaseProblem(kind: kind).choices == choices)
    }

    static let counted: [(Int, [String])] = [
        (0, []),
        (1, [
            "1 file record with its “Always Keep Downloaded” mark", "1 mark of an item that is not synced",
            "1 record of an unfinished upload or edit", "1 problem, question or canceled upload or deletion",
        ]),
        (2, [
            "2 file records with their “Always Keep Downloaded” marks", "2 marks of items that are not synced",
            "2 records of unfinished uploads and edits", "2 problems, questions and canceled uploads or deletions",
        ]),
    ]

    @Test(arguments: counted)
    func lossesAreCountedInTheRightNumber(row: (Int, [String])) {
        let (count, phrases) = row
        #expect(DatabaseProblem.Losses(items: count, exclusions: count, uploads: count, failures: count).phrases == phrases)
    }

    @Test func aRepairSaysWhatItLoses() {
        #expect(damaged.text(account: "Ana Ruiz") == "The sync information for “Ana Ruiz” is damaged.")
        let consequence = damaged.consequence
        #expect(consequence.contains("2 file records"))
        #expect(consequence.contains("unfinished uploads and edits (number unknown)"))
        #expect(!consequence.contains("Items that were not synced"))
        #expect(!consequence.contains("come back once"))
    }

    @Test func everyChoiceSaysWhatItCanDoToFiles() {
        let repair = DatabaseProblem(kind: .damaged(.init(failures: 1))).consequence
        #expect(repair.contains("Canceled uploads may be uploaded.\nFiles you delete before macOS reads the folder again come back once."))
        for kind in [DatabaseProblem.Kind.missing, .newerVersion] {
            let rebuild = DatabaseProblem(kind: kind).consequence
            for sentence in [
                "Items that were not synced may be uploaded.", "Unfinished uploads and edits may be uploaded again.",
                "Canceled uploads may be uploaded.", "Files you delete before macOS reads the folder again come back once.",
                "The comparison deletes and overwrites no file.",
            ] {
                #expect(rebuild.contains(sentence))
            }
        }
    }

    @Test func theListSaysWhatIsLostInOneSentenceAndThatNoFileIsDeleted() {
        #expect(damaged.summary == "Repairing it loses “Always Keep Downloaded” marks and upload records. "
            + "No file on this Mac is deleted.")
        for kind in [DatabaseProblem.Kind.missing, .newerVersion] {
            #expect(DatabaseProblem(kind: kind).summary == "Rebuilding loses “Always Keep Downloaded” marks, sync exclusions, "
                + "upload records, and open questions. No file on this Mac is deleted.")
        }
        let nothing = DatabaseProblem(kind: .damaged(.init()))
        #expect(nothing.summary == "No file on this Mac is deleted.")
        #expect(!nothing.consequence.contains("loses"))
        let closed = DatabaseProblem(kind: .cannotOpen(reason: "full"))
        #expect(closed.summary == closed.consequence)
    }
}
