// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import Foundation
import Testing

private func waiting(_ id: String, since date: Date = Date(timeIntervalSinceReferenceDate: 0)) -> QueueItem {
    QueueItem(id: id, name: id, path: id, state: .waiting(since: date))
}

private func question(_ id: String, _ situation: Question.Situation = .notPermitted, revision: Int = 1) -> Question {
    Question(id: id, situation: situation, name: id, path: id, revision: revision, date: Date(timeIntervalSinceReferenceDate: 0))
}

/// The queue of one account, with stand-ins for macOS and the engine.
@MainActor @Suite("Pending actions", .timeLimit(.minutes(1)))
struct PendingActionsTests {
    private let folders = FakeFolders(journal: Journal())
    private let engine = FakeEngine(journal: Journal())
    private let controller: PendingActionsController
    private let time = Time()

    /// Later than the real time by as much as a test says.
    private final class Time {
        var advance: TimeInterval = 0
    }

    init() async throws {
        let folder = AccountFolder(domain: NSFileProviderDomain(identifier: .init("domain"), displayName: ""), isEnabled: true)
        controller = PendingActionsController(folders: folders, folder: { folder }, engine: { [engine] in engine }, now: { [time] in .now + time.advance })
        try await engine.connect()
    }

    private func list(_ items: [QueueItem]) {
        engine.listDownloads(items)
        controller.listChanged(engine.report)
    }

    /// Long enough for a download that must not start.
    private func rest() async { try? await Task.sleep(for: .milliseconds(50)) }

    // MARK: - Starting

    @Test func aWaitingDownloadStartsOnceWhenTheServerAnswers() async {
        list([waiting("a")])
        await rest()
        #expect(folders.started.isEmpty)

        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
        controller.serverAnswered(nil)
        list([waiting("a")])
        await rest()
        #expect(folders.started == ["a"])
    }

    @Test func aDownloadThatFailsAgainWaitsForTheNextOutage() async {
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })

        let again = waiting("a", since: .now)
        for _ in 0 ..< 3 {
            controller.serverAnswered(nil)
            list([again])
        }
        await rest()
        #expect(folders.started == ["a"])

        controller.serverAnswered(.unreachable)
        list([again])
        await rest()
        #expect(folders.started == ["a"])
        controller.serverAnswered(nil)
        list([again])
        #expect(await eventually { folders.started == ["a", "a"] })
    }

    @Test func anEngineThatCannotTellStartsNothing() async {
        controller.serverAnswered(nil)
        controller.listChanged(nil)
        await rest()
        #expect(folders.started.isEmpty)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
    }

    /// Accepted by macOS, but not begun.
    @Test func theNextOnesStartWhenMacOSDoesNotBegin() async {
        let items = (0 ..< 9).map { waiting("\($0)") }
        controller.serverAnswered(nil)
        list(items)
        #expect(await eventually { folders.started.count == 4 })
        await rest()
        #expect(folders.started.count == 4)

        engine.running = ["0"]
        controller.serverAnswered(nil)
        await rest()
        #expect(folders.started.count == 4, "macOS may be about to begin.")

        time.advance = 30
        controller.serverAnswered(nil)
        #expect(await eventually { folders.started.count == 7 })
        await rest()
        #expect(Set(folders.started) == Set(items.prefix(7).map(\.id)))
    }

    /// Two of four end while the engine answers, and two others take their places.
    @Test func anAnswerSaysNothingAboutWhatStartedSince() async {
        var items = (0 ..< 9).map { waiting("\($0)") }
        controller.serverAnswered(nil)
        list(items)
        #expect(await eventually { folders.started.count == 4 })

        let gate = StepGate()
        engine.running = ["0", "1", "2", "3"]
        engine.whileListingRunning = { await gate.wait() }
        time.advance = 30
        controller.serverAnswered(nil)
        #expect(await eventually { gate.isReached })
        time.advance = 60
        items.removeFirst(2)
        list(items)
        #expect(await eventually { folders.started.count == 6 })
        gate.open()
        await rest()
        list(items)
        await rest()
        #expect(folders.started.count == 6)
    }

    // MARK: - The end of the session

    @Test func aStoppedSessionStartsNothing() async {
        let gate = StepGate()
        folders.state.withLock { $0.whileLocating = { await gate.wait() } }
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { gate.isReached })
        controller.stop()
        gate.open()
        await rest()
        #expect(folders.started.isEmpty)

        list([waiting("a")])
        await rest()
        #expect(folders.started.isEmpty, "The server has not answered the new session.")
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
    }

    /// macOS was never asked, so nothing would change the failure.
    @Test func aStartThatEndsWithTheSessionBeforeMacOSIsAskedIsRepeated() async {
        let gate = StepGate()
        folders.state.withLock { $0.whileStarting = { await gate.wait() } }
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { gate.isReached })
        controller.stop()
        gate.open()
        await rest()
        #expect(folders.started.isEmpty)

        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
    }

    @Test func aStartForALaterFailureEndsWithTheSessionToo() async {
        let earlier = StepGate(), later = StepGate()
        folders.state.withLock { $0.whileLocating = { await earlier.wait() } }
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { earlier.isReached })
        folders.state.withLock { $0.whileLocating = { await later.wait() } }
        let again = waiting("a", since: .now)
        controller.serverAnswered(.unreachable)
        controller.serverAnswered(nil)
        list([again])
        #expect(await eventually { later.isReached })
        earlier.open()
        await rest()

        controller.stop()
        folders.state.withLock { $0.whileLocating = nil }
        controller.serverAnswered(nil)
        list([again])
        #expect(await eventually { folders.started == ["a"] })
        later.open()
        await rest()
        #expect(folders.started == ["a"])
    }

    enum CancelStep: CaseIterable { case stopping, forgetting }

    @Test(arguments: CancelStep.allCases) func aCancellationEndsWithTheSession(step: CancelStep) async throws {
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
        let gate = StepGate()
        switch step {
            case .stopping: folders.state.withLock { $0.whileStopping = { await gate.wait() } }
            case .forgetting: engine.whileCancelling = { await gate.wait() }
        }
        let cancellation = Task { try await controller.cancel("a") }
        #expect(await eventually { gate.isReached })
        controller.stop()
        if step == .stopping { folders.state.withLock { $0.downloading = ["a"] } }
        gate.open()
        await #expect(throws: CancellationError.self) { try await cancellation.value }
        await rest()
        #expect(folders.stopped.isEmpty)
        #expect(folders.watches == 0)
    }

    // MARK: - Items that are gone or cannot be found

    /// It was deleted, and nobody told the engine.
    @Test func anItemMacOSNoLongerHasLeavesTheList() async {
        folders.state.withLock { $0.unlocated["a"] = NSFileProviderError(.noSuchItem) }
        controller.serverAnswered(nil)
        list([waiting("a"), waiting("b")])
        #expect(await eventually { engine.cancelled == ["a"] && folders.started == ["b"] })
    }

    @Test func anItemThatIsGoneIsForgottenAtTheNextAnswerIfTheEngineCouldNot() async {
        folders.state.withLock { $0.unlocated["a"] = NSFileProviderError(.noSuchItem) }
        engine.refusesToCancel = true
        controller.serverAnswered(nil)
        list([waiting("a")])
        await rest()
        #expect(engine.cancelled.isEmpty)

        engine.refusesToCancel = false
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { engine.cancelled == ["a"] })
    }

    /// For example because macOS did not answer in time.
    @Test func anItemWhosePlaceIsUnknownIsTriedAtTheNextAnswer() async {
        folders.state.withLock { $0.unlocated["a"] = EngineError.timedOut }
        controller.serverAnswered(nil)
        list([waiting("a")])
        await rest()
        #expect(folders.started.isEmpty && engine.cancelled.isEmpty)

        folders.state.withLock { $0.unlocated = [:] }
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
    }

    @Test func itemsWhosePlaceIsUnknownDoNotHoldUpTheOthers() async {
        let items = (0 ..< 6).map { waiting("\($0)") }
        folders.state.withLock { state in items.prefix(5).forEach { state.unlocated[$0.id] = EngineError.timedOut } }
        controller.serverAnswered(nil)
        list(items)
        #expect(await eventually { folders.started == ["5"] })
    }

    @Test func aDownloadMacOSRefusesIsRepeatedOnlyAfterAnOutage() async {
        folders.state.withLock { $0.refusesToDownload = true }
        controller.serverAnswered(nil)
        for _ in 0 ..< 3 { list([waiting("a")]) }
        #expect(await eventually { folders.started == ["a"] })
        controller.serverAnswered(nil)
        list([waiting("a")])
        await rest()
        #expect(folders.started == ["a"])

        controller.serverAnswered(.unreachable)
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a", "a"] })
    }

    // MARK: - The list

    @Test func listsTheRunningOnesFirstAndEachOnce() async throws {
        list([waiting("a"), waiting("b")])
        engine.running = ["b", "c"]
        #expect(try await controller.items().map(\.id) == ["b", "c", "a"])
        #expect(try await controller.items().map(\.state) == [.inProgress, .inProgress, .waiting(since: Date(timeIntervalSinceReferenceDate: 0))])
    }

    @Test func withoutTheEngineTheListIsUnknown() async {
        list([waiting("a")])
        engine.running = nil
        await #expect(throws: (any Error).self) { try await controller.items() }
        engine.running = []
        engine.report = nil
        await #expect(throws: (any Error).self) { try await controller.items() }
    }

    // MARK: - Cancelling

    @Test func aCancelledWaitingDownloadLeavesTheListAndDoesNotStart() async throws {
        list([waiting("a"), waiting("b")])
        #expect(try await controller.cancel("a") == .cancelled)
        #expect(try await controller.items().map(\.id) == ["b"])
        #expect(folders.stopped.isEmpty)

        controller.serverAnswered(nil)
        controller.listChanged(engine.report)
        #expect(await eventually { folders.started == ["b"] })
        #expect(try await controller.cancel("a") == .alreadyFinished)
    }

    @Test func aCancelledRunningDownloadIsStopped() async throws {
        engine.running = ["a"]
        folders.state.withLock { $0.downloading = ["a"] }
        #expect(try await controller.cancel("a") == .cancelled)
        #expect(folders.stopped == ["a"])
    }

    /// The failure from before stays listed until the download ends.
    @Test func aDownloadStartedAgainIsStoppedAndLeavesTheList() async throws {
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
        // macOS has not asked the engine yet.
        folders.state.withLock { $0.downloading = ["a"] }
        #expect(try await controller.cancel("a") == .cancelled)
        #expect(folders.stopped == ["a"])
        #expect(engine.cancelled == ["a"])
    }

    @Test func aDownloadCancelledWhileItIsLookedForDoesNotStart() async throws {
        let gate = StepGate()
        folders.state.withLock { $0.whileLocating = { await gate.wait() } }
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { gate.isReached })
        folders.state.withLock { $0.whileLocating = nil }

        #expect(try await controller.cancel("a") == .cancelled)
        gate.open()
        await rest()
        #expect(folders.started.isEmpty)
    }

    /// macOS was asked for it, but published no progress, and the engine does not know it.
    @Test func aDownloadThatHasNotBegunIsCancelledWhenItBegins() async throws {
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
        #expect(try await controller.cancel("a") == .cancelledWhenItBegins)
        #expect(engine.cancelled == ["a"])
        #expect(try await controller.items().isEmpty)
        #expect(await eventually { folders.watches == 1 })
        #expect(folders.state.withLock { $0.watchLimit } == .seconds(600))
        #expect(folders.stopped.isEmpty)

        folders.state.withLock { $0.downloading = ["a"] }
        #expect(await eventually { folders.stopped == ["a"] && folders.watches == 0 })
    }

    /// It began and ended before the app found its progress.
    @Test func aDownloadThatEndedMeanwhileIsNotCancelledLater() async throws {
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
        engine.running = ["a"]
        engine.whileListingRunning = { [engine] in await MainActor.run { engine.running = [] } }
        #expect(try await controller.cancel("a") == .cancelled)
        await rest()
        #expect(folders.watches == 0)
    }

    /// The user opened it again, so it is wanted.
    @Test(arguments: [true, false])
    func aDownloadIsNoLongerCancelledOnceItIsListedAgainOrTheSessionEnds(isListed: Bool) async throws {
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
        #expect(try await controller.cancel("a") == .cancelledWhenItBegins)
        list([])
        await rest()
        #expect(folders.watches == 1)

        if isListed { list([waiting("a", since: .now)]) } else { controller.stop() }
        #expect(await eventually { folders.watches == 0 })
        folders.state.withLock { $0.downloading = ["a"] }
        await rest()
        #expect(folders.stopped.isEmpty)
    }

    @Test func aCancellationThatFailsStartsNothingAgain() async throws {
        controller.serverAnswered(nil)
        list([waiting("a")])
        #expect(await eventually { folders.started == ["a"] })
        engine.refusesToCancel = true
        let gate = StepGate()
        engine.whileListingRunning = { await gate.wait() }
        let cancellation = Task { try await controller.cancel("a") }
        #expect(await eventually { gate.isReached })
        list([waiting("a")])
        gate.open()
        await #expect(throws: (any Error).self) { try await cancellation.value }

        list([waiting("a")])
        await rest()
        #expect(folders.started == ["a"])
    }

    @Test func aRunningDownloadThatCannotBeStoppedIsAnError() async {
        engine.running = ["a"]
        await #expect(throws: PendingActionsController.Failure.stillRunning) { try await controller.cancel("a") }
    }

    // MARK: - Questions

    @Test func tryingAgainHasMacOSOfferTheItemOnce() async throws {
        engine.openQuestions = [question("a"), question("b")]
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .tryAgain) == .accepted)
        #expect(engine.answers == [.tryAgain])
        #expect(folders.offeredAgain == ["a"])
    }

    @Test func uploadingAgainHasMacOSOfferTheItemOnce() async throws {
        engine.openQuestions = [question("a", .folderDeletedThere), question("b", .fileDeletedThere)]
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .uploadAgain) == .accepted)
        #expect(engine.answers == [.uploadAgain])
        #expect(folders.offeredAgain == ["a"])
    }

    /// The engine changes no file, so without the app nothing would be discarded.
    @Test func discardingPutsTheItemInTheTrash() async throws {
        let item = FileManager.default.temporaryDirectory.appending(path: "Discarded-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
        folders.state.withLock { $0.files = ItemFiles(locate: { _ in item }, trash: { try FileManager.default.removeItem(at: $0) }) }
        engine.openQuestions = [question("a", .folderDeletedThere)]
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .discard) == .waiting)
        #expect(!FileManager.default.fileExists(atPath: item.path(percentEncoded: false)))
        #expect(engine.answers == [.discard] && folders.offeredAgain.isEmpty)
    }

    /// The server did not answer the engine, which keeps the question.
    @Test func anUploadTheEngineDoesNotAllowIsNotOffered() async throws {
        engine.openQuestions = [question("a", .fileDeletedThere)]
        engine.refusal = .failure(Refused())
        await #expect(throws: Refused.self) { try await controller.answerQuestion(of: "a", revision: 1, with: .uploadAgain) }
        #expect(folders.offeredAgain.isEmpty)
        #expect(try await controller.questions().count == 1)
    }

    @Test func anAnswerToAnEarlierQuestionDoesNothing() async throws {
        engine.openQuestions = [question("a", revision: 2)]
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .tryAgain) == .changed)
        #expect(folders.offeredAgain.isEmpty)
    }

    @Test(arguments: [Question.Choice.keepServers, .deleteAnyway, .discard, .keepMine])
    func anAnswerWhichNeedsTheFilesDoesNothingFromAnOldPage(choice: Question.Choice) async throws {
        engine.questionsOnOtherPages = [question("a", .folderDeletedThere)]
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: choice) == .changed)
        #expect(engine.answers.isEmpty)
    }

    @Test func cancellingAQuestionOffersNothing() async throws {
        engine.openQuestions = [question("a", .unconfirmedUpload)]
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .cancel) == .accepted)
        #expect(folders.offeredAgain.isEmpty)
        #expect(try await controller.questions().isEmpty)
    }

    @Test func anAnswerMacOSDoesNotTakeUpCanBeRepeated() async throws {
        engine.openQuestions = [question("a")]
        folders.state.withLock { $0.offerFailure = Refused() }
        await #expect(throws: Refused.self) { try await controller.answerQuestion(of: "a", revision: 1, with: .tryAgain) }
        folders.state.withLock { $0.offerFailure = nil }
        #expect(try await controller.questions().map(\.id) == ["a"])
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .tryAgain) == .accepted)
        #expect(folders.offeredAgain == ["a", "a"])
    }

    /// What macOS answers then is the server's refusal. The answer to the question counted.
    @Test(arguments: [true, false])
    func anItemThatIsRefusedAgainWasOffered(isTimeout: Bool) async throws {
        engine.openQuestions = [question("a"), question("b")]
        folders.state.withLock {
            $0.offerFailure = isTimeout ? EngineError.timedOut : NSFileProviderError(.cannotSynchronize)
            $0.whileOffering = { [engine] in await engine.setQuestions([question("a", revision: 2), question("b")]) }
        }
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .tryAgain) == .accepted)
        #expect(try await controller.questions().map(\.revision) == [2, 1])
    }

    /// The engine drops the question when the upload begins.
    @Test func anUploadThatTakesLongerWasOffered() async throws {
        engine.openQuestions = [question("a")]
        folders.state.withLock {
            $0.offerFailure = EngineError.timedOut
            $0.whileOffering = { [engine] in await engine.setQuestions([]) }
        }
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .tryAgain) == .accepted)
    }

    @Test func aTimeoutWithoutAnOfferIsNotCalledAccepted() async throws {
        engine.openQuestions = [question("a")]
        folders.state.withLock { $0.offerFailure = EngineError.timedOut }
        #expect(try await controller.answerQuestion(of: "a", revision: 1, with: .tryAgain) == .waiting)
        #expect(try await controller.questions().map(\.id) == ["a"])
    }

    @Test func withoutTheEngineQuestionsAreUnknown() async {
        engine.openQuestions = nil
        await #expect(throws: EngineError.self) { try await controller.questions() }
        await #expect(throws: EngineError.self) { try await controller.answerQuestion(of: "a", revision: 1, with: .tryAgain) }
        #expect(folders.offeredAgain.isEmpty)
    }

    // MARK: - Uploads and deletions

    private static let upload = QueueItem(id: "a", name: "a", path: "a", state: .waiting(since: Date(timeIntervalSinceReferenceDate: 0)), kind: .upload)
    private static let onlyHere = OnlyHere(id: "a", name: "a", path: "a", revision: 3, date: Date(timeIntervalSinceReferenceDate: 0))

    @Test func theQueueHasEverything() async throws {
        list([waiting("b")])
        engine.running = ["c"]
        engine.queuedChanges = [Self.upload]
        #expect(try await controller.items().map(\.id) == ["c", "a", "b"])
    }

    @Test func anUploadIsCancelledInTheEngine() async throws {
        engine.queuedChanges = [Self.upload]
        #expect(try await controller.cancel("a") == .cancelled)
        #expect(engine.cancelledChanges == [Self.upload])
        #expect(folders.offeredAgain.isEmpty && folders.stopped.isEmpty)
    }

    /// Only an offer lets the engine look for what may have arrived.
    @Test(arguments: [CancelResult.cancelled, .alreadyFinished, .unconfirmed])
    func anUploadThatMayHaveArrivedIsOfferedAgain(result: CancelResult) async throws {
        engine.queuedChanges = [Self.upload]
        engine.changeCancellation = .unconfirmed
        folders.state.withLock {
            $0.offerFailure = Refused()
            $0.whileOffering = { [engine] in
                switch result {
                    case .cancelled: await engine.setUploads(onlyHere: [Self.onlyHere])
                    case .unconfirmed: await engine.setUploads(questions: [question("a", .unconfirmedUpload)])
                    default: await engine.setUploads()
                }
            }
        }
        #expect(try await controller.cancel("a") == result)
        #expect(folders.offeredAgain == ["a"])
    }

    /// An offer would wait for that call, and the answer is due now.
    @Test func anUploadWhoseCallStillRunsIsNotOfferedAgain() async throws {
        engine.queuedChanges = [QueueItem(id: "a", name: "a", path: "a", state: .inProgress, kind: .upload)]
        engine.changeCancellation = .unconfirmed
        #expect(try await controller.cancel("a") == .unconfirmed)
        #expect(folders.offeredAgain.isEmpty)
    }

    /// The offer did not come, so nothing is known.
    @Test func anUploadMacOSDoesNotOfferIsStillUnconfirmed() async throws {
        engine.queuedChanges = [Self.upload]
        engine.changeCancellation = .unconfirmed
        #expect(try await controller.cancel("a") == .unconfirmed)
        engine.setUploads(questions: [question("a", .unconfirmedUpload)])
        engine.queuedChanges = [Self.upload]
        #expect(try await controller.cancel("a") == .unconfirmed)
        #expect(folders.offeredAgain == ["a"], "It is a question already.")
    }

    /// Unconfirmed, the server can still delete it, and it is brought back all the same.
    @Test(arguments: [CancelResult.cancelled, .unconfirmed, .alreadyFinished])
    func macOSOffersACancelledDeletionAgain(result: CancelResult) async throws {
        engine.queuedChanges = [QueueItem(id: "a", name: "a", path: "a", state: .waiting(since: .now), kind: .deletion(toTrash: false))]
        engine.changeCancellation = result
        #expect(try await controller.cancel("a") == result)
        #expect(folders.retries == (result == .alreadyFinished ? [] : [[.serverUnreachable, .notAuthenticated, .cannotSynchronize]]))
        #expect(folders.offeredAgain.isEmpty)
    }

    @Test func aRowWithoutCancelIsRefused() async {
        engine.queuedChanges = [QueueItem(id: "a", name: "a", path: "a", state: .waiting(since: .now), kind: .change, canCancel: false)]
        await #expect(throws: PendingActionsController.Failure.self) { try await controller.cancel("a") }
        #expect(engine.cancelledChanges.isEmpty)
    }

    @Test func uploadingHasMacOSOfferTheItem() async throws {
        #expect(try await controller.upload("a") == .changed)
        engine.canceledUploads = [Self.onlyHere]
        #expect(try await controller.upload("a") == .accepted)
        #expect(engine.uploaded == [Self.onlyHere] && folders.offeredAgain == ["a"])
    }

    /// Still listed, it can be pressed again. Refused by the server, it is a failure like any other.
    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func anUploadSaysWhetherItWasOffered(isTimeout: Bool, isOffered: Bool) async throws {
        engine.canceledUploads = [Self.onlyHere]
        folders.state.withLock {
            $0.offerFailure = isTimeout ? EngineError.timedOut : Refused()
            $0.whileOffering = { [engine] in if isOffered { await engine.setUploads() } }
        }
        if isOffered {
            #expect(try await controller.upload("a") == .accepted)
        } else if isTimeout {
            #expect(try await controller.upload("a") == .waiting)
        } else {
            await #expect(throws: Refused.self) { try await controller.upload("a") }
        }
    }

    @Test func withoutTheEngineNothingIsCancelled() async {
        list([waiting("a")])
        engine.invalidate()
        await #expect(throws: (any Error).self) { try await controller.cancel("a") }
        #expect(folders.stopped.isEmpty)
    }
}

/// Publishes what macOS publishes while it transfers a file.
@Suite("Published progress", .timeLimit(.minutes(1)))
struct PublishedProgressTests {
    @Test(arguments: [(Progress.FileOperationKind.downloading, true), (.uploading, false)])
    func onlyADownloadIsCancelled(kind: Progress.FileOperationKind, isCancelled: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "a.bin")
        try Data().write(to: file)
        let progress = Progress(totalUnitCount: 10)
        progress.kind = .file
        progress.fileURL = file
        progress.fileOperationKind = kind
        progress.isCancellable = true
        progress.publish()
        defer { progress.unpublish() }

        let service = DomainService(supportDirectory: directory, removalsDirectory: directory)
        #expect(await service.cancelDownload(at: file, within: .seconds(3)) == isCancelled)
        // The cancellation comes back from another process.
        let start = ContinuousClock.now
        while isCancelled, !progress.isCancelled, ContinuousClock.now - start < .seconds(5) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(progress.isCancelled == isCancelled)
    }
}

/// What an account passes on to its queue.
@MainActor @Suite("Pending actions of an account", .timeLimit(.minutes(1)))
struct AccountPendingActionsTests {
    private let world: AccountWorld
    private let model: AppModel
    private let account: Account

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        model = AppModel(services: world.services)
    }

    private func check(answering failure: ServerError?) async {
        world.servers.state.withLock { $0.checkFailure = failure }
        await world.checkClock.pass()
    }

    /// Also after a restart: the engine lists a failure from before.
    @Test func waitingDownloadsStartWhenTheServerIsBack() async throws {
        world.servers.state.withLock { $0.checkFailure = .unreachable }
        world.prepareEngine = { $0.listDownloads([waiting("a")]) }
        await model.start()
        await world.clock.settle()
        await check(answering: .unreachable)
        #expect(world.folders.started.isEmpty)

        await check(answering: nil)
        #expect(await eventually { world.folders.started == ["a"] })
        await check(answering: nil)
        #expect(world.folders.started == ["a"])
        model.sessions.forEach { $0.stop() }
    }

    /// The engine keeps the list, and needs no server to show it.
    @Test func afterARestartWithoutTheServerTheQueueIsKnown() async throws {
        world.servers.state.withLock { $0.checkFailure = .unreachable }
        world.prepareEngine = {
            $0.setup = .answer(.connection)
            $0.listDownloads([waiting("a"), waiting("b")])
        }
        await model.start()
        await world.clock.settle()
        let session = try #require(model.sessions.first)
        #expect(!session.isConnected)
        #expect(try await session.pendingActions.items().map(\.id) == ["a", "b"])
        #expect(try await session.pendingActions.cancel("a") == .cancelled)
        #expect(try await session.pendingActions.items().map(\.id) == ["b"])
        session.stop()
    }

    enum End: CaseIterable { case stop, removal, refusedPassword, folderOff }

    @Test(arguments: End.allCases)
    func aSessionThatEndsStartsNothing(end: End) async throws {
        let gate = StepGate()
        world.folders.state.withLock { $0.whileLocating = { await gate.wait() } }
        world.prepareEngine = { $0.listDownloads([waiting("a")]) }
        await model.start()
        await world.clock.settle()
        await check(answering: nil)
        #expect(await eventually { gate.isReached })

        let session = try #require(model.sessions.first)
        switch end {
            case .stop: session.stop()
            case .removal: #expect(await session.deletePassword())
            case .refusedPassword:
                await check(answering: .unauthorized)
                #expect(session.isSignInRequired)
            case .folderOff:
                world.folders.set(account.id, enabled: false)
                #expect(await eventually { !session.isFolderEnabled })
        }
        gate.open()
        try await Task.sleep(for: .milliseconds(50))
        #expect(world.folders.started.isEmpty)
        session.stop()
    }

    @Test func aChangedListStartsTheNextDownloads() async throws {
        world.prepareEngine = {
            $0.listDownloads((0 ..< 6).map { waiting("\($0)") })
            $0.running = (0 ..< 4).map(String.init)
        }
        await model.start()
        await world.clock.settle()
        await check(answering: nil)
        #expect(await eventually { world.folders.started.count == 4 })

        try #require(world.engine(of: account.id)).listDownloads([waiting("4"), waiting("5")])
        model.engineFailuresChanged(domain: account.id.uuidString)
        #expect(await eventually { Set(world.folders.started) == Set((0 ..< 6).map(String.init)) })
        model.sessions.forEach { $0.stop() }
    }

    private func hold(_ asked: Question) {
        world.prepareEngine = {
            $0.openQuestions = [asked]
            $0.list([SyncProblem(path: "a", name: "a", failure: .unconfirmedUpload, itemIdentifier: "a")])
        }
    }

    /// Also when the user cancelled the question: the file is only on this Mac.
    @Test(arguments: [(Question.Situation.unconfirmedUpload, Question.Choice?.none), (.unconfirmedUpload, .tryAgain), (.unconfirmedUpload, .cancel), (.fileDeletedThere, nil), (.folderDeletedThere, .uploadAgain)])
    func anAccountWithAHeldFileIsNotSynced(situation: Question.Situation, answer: Question.Choice?) async throws {
        hold(question("a", situation))
        await model.start()
        await world.clock.settle()
        await check(answering: nil)
        let session = try #require(model.sessions.first)
        if let answer { #expect(try await session.pendingActions.answerQuestion(of: "a", revision: 1, with: answer) == .accepted) }
        model.engineFailuresChanged(domain: account.id.uuidString)
        await check(answering: nil)
        #expect(SyncState.of(session.status) == .notSynced(1))
        session.stop()
    }

    /// macOS keeps what was not uploaded, and nobody answers for the user.
    @Test(arguments: [Question.Situation.notPermitted, .fileDeletedThere])
    func removingAnAccountPreservesAHeldFile(situation: Question.Situation) async throws {
        let preserved = URL(filePath: "/preserved")
        world.folders.state.withLock { $0.preserved = preserved }
        hold(question("a", situation))
        await model.start()
        await world.clock.settle()
        let session = try #require(model.sessions.first)
        let engine = try #require(world.engine(of: account.id))

        #expect(try await model.removeAccount(session) == preserved)

        #expect(engine.answers.isEmpty)
        #expect(world.folders.offeredAgain.isEmpty)
        #expect(model.preservedFiles.map(\.location) == [preserved])
    }
}
