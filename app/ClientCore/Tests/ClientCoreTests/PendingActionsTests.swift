// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import FileProvider
import Foundation
import Testing

struct DownloadRetriesTests {
    private static let failed = Date(timeIntervalSinceReferenceDate: 1000)
    private var retries = DownloadRetries()
    private var lastAnswer = failed

    private func item(_ id: String, failedAfter seconds: TimeInterval = 0) -> QueueItem {
        QueueItem(id: id, name: id, path: id, state: .waiting(since: Self.failed + seconds))
    }

    private mutating func answer(after seconds: TimeInterval) {
        lastAnswer = Self.failed + seconds
        retries.serverAnswered(at: lastAnswer)
    }

    /// The identifiers of the ones to start.
    private mutating func due(_ listed: [QueueItem], isComplete: Bool = true, cancelling: Set<String> = []) -> [String] {
        retries.next(of: listed, isComplete: isComplete, except: cancelling).map(\.id)
    }

    /// Started, and handed to macOS a moment after the last answer of the server.
    private mutating func start(_ listed: [QueueItem]) -> [String] {
        let started = retries.next(of: listed, isComplete: true)
        started.forEach { retries.handedOver($0, at: lastAnswer) }
        return started.map(\.id)
    }

    /// - Parameter delay: When the engine was asked, after the last answer of the server.
    private mutating func check(running: Set<String>, after delay: TimeInterval = 10) {
        retries.engineRuns(running, asked: lastAnswer + delay)
    }

    private mutating func outage(until seconds: TimeInterval) {
        retries.serverFailed()
        answer(after: seconds)
    }

    @Test mutating func aDownloadIsDueOnceWhenTheServerAnswers() {
        #expect(due([item("a")]).isEmpty, "Nobody knows whether the server answers.")
        answer(after: 10)
        #expect(due([item("a")]) == ["a"])
        #expect(due([item("a")]).isEmpty)
        answer(after: 40)
        #expect(due([item("a")]).isEmpty)
    }

    /// Without this rule it would be started again and again.
    @Test mutating func aDownloadThatFailsAgainWaitsForTheNextOutage() {
        answer(after: 10)
        #expect(due([item("a")]) == ["a"])
        for time in stride(from: 11.0, to: 100, by: 10) {
            answer(after: time + 5)
            #expect(due([item("a", failedAfter: time)]).isEmpty)
        }
        retries.serverFailed()
        #expect(due([item("a", failedAfter: 91)]).isEmpty)
        answer(after: 200)
        #expect(due([item("a", failedAfter: 91)]) == ["a"])
        #expect(due([item("a", failedAfter: 201)]).isEmpty)
    }

    /// It began, so macOS asks for it again or gave it up.
    @Test mutating func aDownloadThatBeganIsStartedOnceForEachFailure() {
        answer(after: 10)
        #expect(start([item("a")]) == ["a"])
        check(running: ["a"])
        outage(until: 60)
        check(running: [])
        #expect(due([item("a")]).isEmpty)
        outage(until: 90)
        #expect(due([item("a")]).isEmpty)
    }

    /// Nothing changes its date, so it would wait for a restart of the app.
    @Test(arguments: [true, false]) mutating func aDownloadThatNeverBeganIsDueAgainAfterEachOutage(isAccepted: Bool) {
        answer(after: 10)
        #expect(due([item("a")]) == ["a"])
        for time in [60.0, 120] {
            if isAccepted { retries.handedOver(item("a"), at: lastAnswer) } else { retries.refused(item("a")) }
            answer(after: time)
            check(running: [])
            #expect(due([item("a")]).isEmpty)
            outage(until: time + 20)
            #expect(due([item("a")]) == ["a"])
        }
    }

    /// The outage can come before anybody knows that the download did not begin.
    @Test mutating func aDownloadThatDidNotBeginBeforeAnOutageIsDueAfterIt() {
        answer(after: 10)
        #expect(start([item("a")]) == ["a"])
        outage(until: 60)
        #expect(due([item("a")]).isEmpty)
        check(running: [])
        #expect(due([item("a")]) == ["a"])
    }

    /// The app may not have noticed yet that the server went away.
    @Test mutating func aFailureWaitsForAnAnswerThatCameLater() {
        answer(after: -5)
        #expect(due([item("a")]).isEmpty)
        answer(after: 25)
        #expect(due([item("a")]) == ["a"])
    }

    @Test mutating func aRestartedAppTriesAgain() {
        answer(after: 10)
        #expect(due([item("a")]) == ["a"])
        retries = DownloadRetries()
        answer(after: 20)
        #expect(due([item("a")]) == ["a"])
    }

    /// It was downloaded or cancelled, and the user opened it again.
    @Test mutating func aDownloadThatLeftTheListStartsAnew() {
        answer(after: 10)
        #expect(due([item("a")]) == ["a"])
        #expect(due([]).isEmpty)
        answer(after: 60)
        #expect(due([item("a", failedAfter: 50)]) == ["a"])
    }

    /// The engine cuts a long list.
    @Test mutating func anIncompleteListProvesNothingAboutTheMissing() {
        answer(after: 10)
        #expect(due([item("a")]) == ["a"])
        #expect(due([], isComplete: false).isEmpty)
        answer(after: 60)
        #expect(due([item("a", failedAfter: 50)]).isEmpty)
    }

    @Test mutating func aPostponedDownloadIsDueAtTheNextAnswerAndMakesRoom() {
        let items = (0 ... DownloadRetries.limit).map { item("\($0)") }
        answer(after: 10)
        #expect(due(items) == items.dropLast().map(\.id))
        items[1 ... 2].forEach { retries.handedOver($0, at: lastAnswer) }
        retries.postpone(items[0])
        #expect(due(items) == [items.last?.id])
        check(running: [])
        #expect(due(items).isEmpty)
        answer(after: 40)
        #expect(due(items) == ["0"])
    }

    /// The start for the first failure is still looking for the file when the second one begins.
    @Test mutating func anEarlierStartDoesNotDisturbTheOneForALaterFailure() {
        let earlier = item("a"), later = item("a", failedAfter: 20)
        answer(after: 10)
        #expect(due([earlier]) == ["a"])
        outage(until: 40)
        #expect(due([later]) == ["a"])

        retries.postpone(earlier)
        retries.refused(earlier)
        retries.handedOver(earlier, at: lastAnswer)
        #expect(!retries.canBeginLater("a"))
        answer(after: 70)
        #expect(due([later]).isEmpty)
        retries.handedOver(later, at: lastAnswer)
        #expect(retries.canBeginLater("a"))
    }

    @Test mutating func aRunningDownloadIsNotStarted() {
        answer(after: 10)
        let running = QueueItem(id: "a", name: "a", path: "a", state: .inProgress)
        #expect(due([running]).isEmpty)
    }

    // MARK: - The limit

    @Test mutating func onlySomeRunAtOnceAndEachThatEndsMakesRoom() {
        let limit = DownloadRetries.limit
        let items = (0 ..< limit * 3).map { item("\($0)") }
        answer(after: 10)
        #expect(due(items) == items.prefix(limit).map(\.id))
        #expect(due(items).isEmpty)

        // One arrived, one failed again.
        let failedAgain = [item("0", failedAfter: 20)] + items.dropFirst(2)
        #expect(due(failedAgain) == items[limit ..< limit + 2].map(\.id))
        #expect(due(failedAgain).isEmpty)
    }

    /// macOS accepted the request, but does not ask for the contents.
    @Test mutating func aDownloadThatNeverBeganDoesNotHoldUpTheOthers() {
        let limit = DownloadRetries.limit
        let items = (0 ..< limit * 2).map { item("\($0)") }
        answer(after: 10)
        #expect(start(items) == items.prefix(limit).map(\.id))

        check(running: ["0"])
        #expect(due(items) == items[limit ..< limit * 2 - 1].map(\.id))
    }

    /// macOS needs a moment to reach the engine, and the question can also be older than the start.
    @Test(arguments: [-5.0, 0, 1, 4]) mutating func aDownloadThatIsJustBeginningKeepsItsSlot(delay: TimeInterval) {
        let limit = DownloadRetries.limit
        let items = (0 ..< limit * 3).map { item("\($0)") }
        answer(after: 10)
        #expect(start(items).count == limit)
        check(running: [], after: delay)
        #expect(due(items).isEmpty)

        answer(after: 40)
        check(running: [])
        #expect(due(items) == items[limit ..< limit * 2].map(\.id))
    }

    /// Four large downloads can fill the connection until a check of the server fails.
    @Test mutating func aRunningDownloadKeepsItsSlotAfterAFailedCheck() {
        let limit = DownloadRetries.limit
        let items = (0 ..< limit * 3).map { item("\($0)") }
        let running = Set(items.prefix(limit).map(\.id))
        answer(after: 10)
        #expect(start(items).count == limit)
        for time in [60.0, 120, 180] {
            outage(until: time)
            #expect(due(items).isEmpty)
            check(running: running)
            #expect(due(items).isEmpty)
        }
    }

    /// macOS can still hold each of them.
    @Test mutating func downloadsThatDoNotBeginAreBounded() {
        let items = (0 ..< 40).map { item("\($0)") }
        var started: [String] = []
        for time in stride(from: 10.0, to: 300, by: 30) {
            answer(after: time)
            check(running: [])
            started += start(items)
        }
        #expect(started == items.prefix(DownloadRetries.unbegunLimit).map(\.id))

        // One of them begins after all.
        check(running: ["0"])
        #expect(start(items) == ["\(DownloadRetries.unbegunLimit)"])
    }

    /// Those that were never tried come first.
    @Test mutating func downloadsThatDoNotBeginLetTheOthersGoFirstAfterAnOutage() {
        let items = (0 ..< 6).map { item("\($0)") }
        answer(after: 10)
        #expect(start(items) == ["0", "1", "2", "3"])
        retries.serverFailed()
        check(running: [])
        answer(after: 60)
        #expect(start(items) == ["4", "5", "0", "1"])
    }

    // MARK: - Cancelling

    /// The cancellation can fail, and then the item is still listed with the failure that was tried.
    @Test mutating func aDownloadBeingCancelledIsNeitherStartedNorForgotten() {
        answer(after: 10)
        #expect(due([item("a"), item("b")], cancelling: ["b"]) == ["a"])
        #expect(due([item("a")], cancelling: ["a"]).isEmpty)
        #expect(due([item("a")]).isEmpty)
    }

    @Test mutating func onlyADownloadMacOSHasCanBeginLater() {
        answer(after: 10)
        _ = due([item("a")])
        #expect(!retries.canBeginLater("a"))
        retries.handedOver(item("a"), at: lastAnswer)
        #expect(retries.canBeginLater("a"))
        check(running: [])
        #expect(retries.canBeginLater("a"))
        check(running: ["a"])
        #expect(!retries.canBeginLater("a"))
    }

    // MARK: - The end of the session

    @Test mutating func afterAStopTheServerMustAnswerAgainAndUnfinishedStartsAreDue() {
        answer(after: 10)
        #expect(due([item("a"), item("b")]) == ["a", "b"])
        retries.handedOver(item("a"), at: lastAnswer)
        retries.stop()
        #expect(due([item("a"), item("b")]).isEmpty)
        answer(after: 40)
        #expect(due([item("a"), item("b")]) == ["b"])
    }
}

struct SyncFailureTests {
    @Test(arguments: [
        (SyncFailure.serverUnreachable, true), (.signInRequired, true), (.temporary, true), (.diskFull, true),
        (.notPermitted, false), (.refused, false), (.unconfirmedUpload, false), (.deletedOnServer, false), (.neverDownloaded, false), (.inTrash, false), (.neverUploaded, false),
        (.missing, false), (.nameTaken, false), (.storageFull, false),
    ])
    func onlySomeFailuresEndByWaiting(failure: SyncFailure, canEnd: Bool) {
        #expect(failure.canEndByWaiting == canEnd)
    }
}

struct QuestionTests {
    private func question(_ situation: Question.Situation, id: String = "a") -> Question {
        Question(id: id, situation: situation, name: "Plan.pdf", path: "Docs/Plan.pdf", revision: 1, date: .now)
    }

    @Test(arguments: [
        (Question.Situation.notPermitted, [Question.Choice.tryAgain, .saveACopy]), (.unconfirmedUpload, [.tryAgain, .cancel]),
        (.refused, [.tryAgain, .showInFinder]), (.fileDeletedThere, [.uploadAgain, .discard]), (.folderDeletedThere, [.uploadAgain, .discard]),
    ])
    func eachSituationHasItsChoices(situation: Question.Situation, choices: [Question.Choice]) {
        #expect(question(situation).choices == choices)
    }

    @Test func aQuestionSaysWhatIsWrong() {
        #expect(question(.unconfirmedUpload).text == "The upload of “Plan.pdf” couldn’t be confirmed. The server may or may not have it.")
        #expect(question(.notPermitted).text == "You don’t have permission to change this item on the server.")
        #expect(question(.refused).text == "This item could not be synced. Change it or try again.")
    }

    @Test func anItemDeletedOnTheServerIsHeld() {
        #expect(question(.fileDeletedThere).isHeld && question(.folderDeletedThere).isHeld)
        #expect(question(.fileDeletedThere).text == "“Plan.pdf” was changed on this Mac and deleted on the server.")
        let text = question(.folderDeletedThere).text
        #expect(text.contains("folder of “Plan.pdf” was deleted on the server"))
        #expect(text.contains("Upload Again creates the folder again for everyone who shares it."))
    }

    private func conflict(_ progress: Question.Copy.Progress = .asked) -> Question {
        question(.changedOnBothSides(Question.Copy(id: "copy", name: "Plan (conflicted copy).pdf", path: "Docs/Plan (conflicted copy).pdf", digest: "mine", progress: progress)))
    }

    @Test func aFileFoundDifferentSaysNothingAboutWhoChangedIt() {
        let found = question(.changedOnBothSides(Question.Copy(
            id: "copy", name: "Plan (conflicted copy).pdf", path: "Plan (conflicted copy).pdf", digest: "mine", isFoundDifferent: true
        )))
        #expect(found.text == "“Plan.pdf” on this Mac differed from the server's version. What this Mac had was kept as “Plan (conflicted copy).pdf”.")
        #expect(found.choices == [.keepBoth, .keepMine, .keepServers])
    }

    @Test(arguments: [
        (Question.Copy.Progress.replacing, "“Plan.pdf” is being replaced with “Plan (conflicted copy).pdf”."),
        (.replaced, "“Plan.pdf” now has the contents of “Plan (conflicted copy).pdf”, which is not in the Trash yet."),
        (.refused, "The server does not take the contents of “Plan (conflicted copy).pdf” for “Plan.pdf”. Both are kept."),
    ])
    func aFileFoundDifferentIsNeverCalledYourVersion(progress: Question.Copy.Progress, text: String) {
        let found = question(.changedOnBothSides(Question.Copy(
            id: "copy", name: "Plan (conflicted copy).pdf", path: "Plan (conflicted copy).pdf", digest: "mine", progress: progress, isFoundDifferent: true
        )))
        #expect(found.text == text)
    }

    @Test func aConflictHasItsChoicesUntilOneIsCarriedOut() {
        #expect(conflict().choices == [.keepBoth, .keepMine, .keepServers])
        #expect(conflict(.replacing).choices.isEmpty)
        #expect(conflict(.replaced).choices == [.keepBoth])
        #expect(conflict(.refused).choices == [.keepBoth])
        #expect(question(.deletedHereChangedThere).choices == [.keep, .deleteAnyway])
        #expect(question(.folderHoldsUnsentChanges).choices == [.keep, .deleteAnyway])
    }

    @Test func aConflictNamesBothFiles() {
        for progress in [Question.Copy.Progress.asked, .replaced] {
            #expect(conflict(progress).text.contains("“Plan.pdf”") && conflict(progress).text.contains("“Plan (conflicted copy).pdf”"))
        }
        #expect(question(.deletedHereChangedThere).text == "“Plan.pdf” was not deleted, because it was changed on the server.")
        #expect(question(.folderHoldsUnsentChanges).text == "Something in “Plan.pdf” was not uploaded. If you delete the folder anyway, that is only in the Trash of this Mac.")
    }

    @Test func anInterruptedDecisionGoesOnOrIsAskedAgain() {
        func next(_ progress: Question.Copy.Progress, _ hasMine: Bool) -> Question.Copy.Step? { conflict(progress).copy?.nextStep(hasMine: hasMine) }
        #expect(next(.asked, true) == nil && next(.asked, false) == nil)
        #expect(next(.replacing, false) == .askAgain, "The item was not written.")
        #expect(next(.replacing, true) == .waitForUpload)
        #expect(next(.refused, false) == .askAgain && next(.refused, true) == .waitForUpload)
        #expect(next(.replaced, true) == .moveCopyToTrash)
        #expect(next(.replaced, false) == .keepBoth, "The copy was edited since.")
    }

    @Test func whatIsKeptBecauseItsReplacementIsIgnoredSaysSo() {
        let kept = question(.deletedHereKeptBack)
        #expect(kept.choices == [.keep, .deleteAnyway] && !kept.isHeld)
        #expect(kept.text == "“Plan.pdf” was not deleted from the server. A file with an ignored name had just been kept only on this Mac, and may be meant to replace it.")
    }

    @Test func aMoveIntoAFolderThatStaysHereSaysSo() {
        let error = NSFileProviderError(.cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileWriteInvalidFileName) as NSError])

        let problem = SyncProblem(path: "a.txt", name: "a.txt", error: error)

        #expect(problem?.reason == "Its folder stays only on this Mac because of an ignored pattern, so the server still has this item where it was. Move it out of that folder.")
        #expect(problem?.waitsForUser == true)
    }

    /// The item is synced, so another problem of it is not the question.
    @Test func aQuestionAboutVersionsHidesNoProblem() {
        let problems = [SyncProblem(path: "a", name: "a", failure: .temporary, itemIdentifier: "a")]
        #expect(problems.without([conflict(), question(.deletedHereChangedThere), question(.folderHoldsUnsentChanges)]) == problems)
    }

    @Test func anItemWithAQuestionIsListedOnce() {
        let problems = ["a", "b"].map { SyncProblem(path: $0, name: $0, failure: .notPermitted, itemIdentifier: $0) }
            + [SyncProblem(path: "c", name: "c", failure: .temporary)]
        #expect(problems.without([question(.notPermitted)]).map(\.path) == ["b", "c"])
        #expect(problems.without([]) == problems)
    }
}
