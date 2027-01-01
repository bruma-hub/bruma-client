// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import CryptoKit
import FileProvider
import Foundation
import Synchronization
import Testing

private func digest(_ text: String) -> String { Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString() }

/// Two files as macOS shows them, and a Trash. The identifiers are the names of the folders they are in.
private final class Desk: Sendable {
    let directory = FileManager.default.temporaryDirectory.appending(path: "Desk-\(UUID().uuidString)")
    let refusesToTrash = Mutex(false)
    let beforeTrash = Mutex<(@Sendable () -> Void)?>(nil)
    /// Right before the file is opened for a change, after it was looked at.
    let whileLocating = Mutex<(@Sendable (_ identifier: String, _ count: Int) -> Void)?>(nil)
    private let located = Mutex<[String: Int]>([:])
    let isUploaded = Mutex(true)

    init() throws {
        for name in ["item", "copy", "trash"] {
            try FileManager.default.createDirectory(at: directory.appending(path: name), withIntermediateDirectories: true)
        }
        write("theirs", to: "item")
        write("mine", to: "copy")
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func name(_ identifier: String) -> String { identifier == "copy" ? "Plan (conflicted copy).txt" : "Plan.txt" }
    func url(_ identifier: String) -> URL { directory.appending(path: identifier).appending(path: Self.name(identifier)) }
    func write(_ text: String, to identifier: String) { try? Data(text.utf8).write(to: url(identifier)) }
    func read(_ identifier: String) -> String? { try? String(contentsOf: url(identifier), encoding: .utf8) }

    /// The contents by name.
    var trash: [String: String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory.appending(path: "trash"), includingPropertiesForKeys: nil)) ?? []
        return Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, (try? String(contentsOf: $0, encoding: .utf8)) ?? "") })
    }

    /// Every version that can be found.
    var versions: Set<String> { Set(["item", "copy"].compactMap(read) + trash.values) }

    var files: ItemFiles {
        ItemFiles(
            locate: { [self] identifier in
                let count = located.withLock {
                    $0[identifier, default: 0] += 1
                    return $0[identifier]!
                }
                whileLocating.withLock { $0 }?(identifier, count)
                let url = url(identifier)
                guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { throw NSFileProviderError(.noSuchItem) }
                return url
            },
            trash: { [self] url in
                if refusesToTrash.withLock({ $0 }) { throw Refused() }
                beforeTrash.withLock { $0 }?()
                try FileManager.default.moveItem(at: url, to: directory.appending(path: "trash").appending(path: url.lastPathComponent))
            },
            isUploaded: { [self] _ in isUploaded.withLock { $0 } }
        )
    }
}

private func conflict(_ progress: Question.Copy.Progress = .asked, revision: Int = 1, mine: String = "mine") -> Question {
    Question(
        id: "item", situation: .changedOnBothSides(Question.Copy(
            id: "copy", name: Desk.name("copy"), path: Desk.name("copy"), digest: digest(mine),
            replacedDigest: progress == .replacing ? digest("theirs") : nil, progress: progress
        )), name: Desk.name("item"), path: Desk.name("item"), revision: revision, date: Date(timeIntervalSinceReferenceDate: 0)
    )
}

private let deletion = Question(
    id: "item", situation: .deletedHereChangedThere, name: "Plan.txt", path: "Plan.txt", revision: 1, date: Date(timeIntervalSinceReferenceDate: 0)
)

/// The item holds an edit whose file or folder the server lacks.
private func held(_ contents: String? = "theirs", situation: Question.Situation = .fileDeletedThere) -> Question {
    Question(
        id: "item", situation: situation, name: "Plan.txt", path: "Plan.txt", revision: 1, date: Date(timeIntervalSinceReferenceDate: 0),
        heldDigest: contents.map(digest)
    )
}

@MainActor @Suite("Decisions about files", .timeLimit(.minutes(1)))
struct FileDecisionsTests {
    private let desk: Desk
    private let engine = FakeEngine(journal: Journal())
    private let decisions: FileDecisions

    init() async throws {
        desk = try Desk()
        engine.serverDigest = digest("theirs")
        try await engine.connect()
        decisions = FileDecisions(files: { [desk] in desk.files }, engine: { [engine] in engine })
    }

    private var question: Question? { engine.openQuestions?.first }

    private func ask(_ question: Question) { engine.openQuestions = [question] }

    // MARK: - Answers

    @Test func savesACopyAndLeavesTheOriginal() async throws {
        let desk = try Desk()
        let saved = desk.directory.appending(path: "saved.txt")

        try await desk.files.copy("copy", to: saved)
        #expect(try String(contentsOf: saved, encoding: .utf8) == "mine")

        // The save panel has asked before a file is replaced.
        try await desk.files.copy("item", to: saved)
        #expect(try String(contentsOf: saved, encoding: .utf8) == "theirs")
        #expect(desk.read("item") == "theirs")
        #expect(desk.read("copy") == "mine")
    }

    @Test func keepingBothTouchesNoFile() async throws {
        ask(conflict())
        #expect(try await decisions.answer(conflict(), with: .keepBoth) == .accepted)
        #expect(desk.read("item") == "theirs" && desk.read("copy") == "mine" && desk.trash.isEmpty)
        #expect(question == nil)
        ask(deletion)
        #expect(try await decisions.answer(deletion, with: .keep) == .accepted)
        #expect(desk.read("item") == "theirs" && desk.trash.isEmpty)
    }

    @Test func keepingTheServersPutsTheCopyInTheTrash() async throws {
        ask(conflict())
        #expect(try await decisions.answer(conflict(), with: .keepServers) == .waiting, "The engine has not heard of it.")
        #expect(desk.read("item") == "theirs" && desk.read("copy") == nil)
        #expect(desk.trash == [Desk.name("copy"): "mine"])
    }

    @Test func deletingAnywayPutsTheItemInTheTrash() async throws {
        ask(deletion)
        desk.beforeTrash.withLock { $0 = { [engine] in Task { @MainActor in engine.setQuestions([]) } } }
        _ = try await decisions.answer(deletion, with: .deleteAnyway)
        #expect(desk.read("item") == nil && desk.trash == [Desk.name("item"): "theirs"])
    }

    /// The user was told that something in it was not uploaded.
    @Test(arguments: [Question.Situation.folderHoldsUnsentChanges, .deletedHereChangedThere])
    func aFolderWithUnsentChangesIsOnlyDeletedKnowingly(situation: Question.Situation) async throws {
        let isTold = situation == .folderHoldsUnsentChanges
        let asked = Question(id: "item", situation: situation, name: "Plans", path: "Plans", revision: 1, date: Date(timeIntervalSinceReferenceDate: 0))
        ask(asked)
        try FileManager.default.removeItem(at: desk.url("item"))
        try FileManager.default.createDirectory(at: desk.url("item"), withIntermediateDirectories: false)
        desk.isUploaded.withLock { $0 = false }
        #expect(try await decisions.answer(asked, with: .deleteAnyway) == (isTold ? .waiting : .changed))
        #expect(desk.trash.isEmpty != isTold)
    }

    @Test(arguments: [Question.Choice.keepServers, .keepMine, .deleteAnyway])
    func whatCannotBePutInTheTrashIsNotDiscarded(choice: Question.Choice) async throws {
        desk.refusesToTrash.withLock { $0 = true }
        let asked = choice == .deleteAnyway ? deletion : conflict()
        ask(asked)
        await #expect(throws: Refused.self) { try await decisions.answer(asked, with: choice) }
        #expect(desk.read("item") == "theirs" && desk.read("copy") == "mine")
        #expect(question?.copy?.progress ?? .asked == .asked)
        #expect(question != nil)
    }

    @Test(arguments: [Question.Choice.keepServers, .keepMine, .deleteAnyway], [true, false])
    func withoutTheEnginesConsentNoFileIsTouched(choice: Question.Choice, isChanged: Bool) async throws {
        let asked = choice == .deleteAnyway ? deletion : conflict()
        ask(asked)
        engine.refusal = isChanged ? .success(.changed) : .failure(Refused())
        if isChanged {
            #expect(try await decisions.answer(asked, with: choice) == .changed)
        } else {
            await #expect(throws: Refused.self) { try await decisions.answer(asked, with: choice) }
        }
        #expect(desk.read("item") == "theirs" && desk.read("copy") == "mine" && desk.trash.isEmpty)
    }

    /// It was never uploaded, and that is no reason against it.
    @Test(arguments: [Question.Situation.fileDeletedThere, .folderDeletedThere])
    func discardingPutsTheHeldEditInTheTrash(situation: Question.Situation) async throws {
        let asked = held(situation: situation)
        ask(asked)
        desk.isUploaded.withLock { $0 = false }
        #expect(try await decisions.answer(asked, with: .discard) == .waiting, "macOS has not told the engine yet.")
        #expect(engine.answers == [.discard])
        #expect(desk.read("item") == nil && desk.trash == [Desk.name("item"): "theirs"])
    }

    /// A folder has no contents to compare. A file whose contents are unknown stays.
    @Test(arguments: [true, false])
    func onlyAFolderIsDiscardedWithoutComparing(isFolder: Bool) async throws {
        ask(held(nil, situation: .folderDeletedThere))
        if isFolder {
            try FileManager.default.removeItem(at: desk.url("item"))
            try FileManager.default.createDirectory(at: desk.url("item"), withIntermediateDirectories: false)
        }
        #expect(try await decisions.answer(held(nil, situation: .folderDeletedThere), with: .discard) == (isFolder ? .waiting : .changed))
        #expect(desk.trash.isEmpty != isFolder)
    }

    @Test func aHeldEditThatCannotBePutInTheTrashStays() async throws {
        ask(held())
        desk.refusesToTrash.withLock { $0 = true }
        await #expect(throws: Refused.self) { try await decisions.answer(held(), with: .discard) }
        #expect(desk.read("item") == "theirs" && question == held())
    }

    /// Saved again, and macOS has not offered that yet.
    @Test func aLaterEditIsNotDiscarded() async throws {
        ask(held("an earlier edit"))
        #expect(try await decisions.answer(held("an earlier edit"), with: .discard) == .changed)
        #expect(desk.read("item") == "theirs" && desk.trash.isEmpty)
    }

    @Test(arguments: [true, false])
    func withoutTheEnginesConsentNothingIsDiscarded(isChanged: Bool) async throws {
        ask(held())
        engine.refusal = isChanged ? .success(.changed) : .failure(Refused())
        #expect(await (try? decisions.answer(held(), with: .discard)) == (isChanged ? .changed : nil))
        #expect(desk.read("item") == "theirs" && desk.trash.isEmpty)
    }

    @Test func aChoiceTheQuestionDoesNotHaveIsRefused() async throws {
        for (question, choice) in [(conflict(), Question.Choice.deleteAnyway), (deletion, .keepMine), (conflict(.replacing), .keepServers)] {
            ask(question)
            await #expect(throws: FileDecisions.Failure.self) { try await decisions.answer(question, with: choice) }
        }
        #expect(engine.answers.isEmpty && desk.trash.isEmpty)
    }

    /// macOS has not uploaded the last edit, so the engine did not hear of it.
    @Test(arguments: [Question.Choice.keepServers, .deleteAnyway])
    func anEditThatWasNotUploadedIsNotPutInTheTrash(choice: Question.Choice) async throws {
        let asked = choice == .deleteAnyway ? deletion : conflict()
        ask(asked)
        desk.write("edited here", to: choice == .deleteAnyway ? "item" : "copy")
        desk.isUploaded.withLock { $0 = false }

        #expect(try await decisions.answer(asked, with: choice) == .changed)

        #expect(desk.trash.isEmpty && desk.versions.contains("edited here"))
        #expect(question == asked)
    }

    // MARK: - Keep Mine

    /// The engine asked again with the contents the copy has now.
    @Test func anEditedCopyCanBeKept() async throws {
        desk.write("mine, edited", to: "copy")
        ask(conflict())
        await #expect(throws: ItemFiles.Failure.self) { try await decisions.answer(conflict(), with: .keepMine) }

        let next = conflict(revision: 5, mine: "mine, edited")
        ask(next)
        #expect(try await decisions.answer(next, with: .keepMine) == .waiting)
        #expect(desk.read("item") == "mine, edited" && desk.trash == [Desk.name("item"): "theirs"])
    }

    @Test func twoAnswersAtOnceDoNotDisturbEachOther() async throws {
        ask(conflict())
        async let first = try? decisions.answer(conflict(), with: .keepMine)
        async let second = try? decisions.answer(conflict(), with: .keepMine)
        let answers = await [first, second]
        #expect(answers.contains(.waiting) && answers.contains(.changed))
        #expect(engine.answers == [.keepMine])
        #expect(question?.copy?.progress == .replacing && question?.revision == 1)
        #expect(desk.read("item") == "mine")

        decisions.listChanged(engine.openQuestions ?? [])
        try await Task.sleep(for: .milliseconds(100))
        #expect(question?.copy?.progress == .replacing, "The upload is still awaited.")
    }

    @Test func aCopyEditedRightBeforeTheTrashStays() async throws {
        desk.write("mine", to: "item")
        ask(conflict(.replaced))
        desk.whileLocating.withLock { [desk] in
            $0 = { identifier, count in if identifier == "copy", count == 2 { desk.write("mine, edited", to: "copy") } }
        }
        decisions.listChanged(engine.openQuestions ?? [])
        #expect(await eventually { question == nil })
        #expect(desk.read("copy") == "mine, edited" && desk.trash.isEmpty)
        #expect(engine.answers == [.keepBoth])
    }

    /// The server refuses the upload for good, and then the user takes the item back.
    @Test func whatIsAwaitedIsLookedAtAgainWhenTheListChanges() async throws {
        ask(conflict())
        #expect(try await decisions.answer(conflict(), with: .keepMine) == .waiting)
        engine.advance("item", to: .refused)
        decisions.listChanged(engine.openQuestions ?? [])
        try await Task.sleep(for: .milliseconds(100))
        #expect(question?.choices == [.keepBoth])

        desk.write("theirs", to: "item")
        engine.openQuestions?.append(deletion)
        decisions.listChanged(engine.openQuestions ?? [])
        #expect(await eventually { question?.copy?.progress == .asked })
    }

    @Test func keepingMineReplacesTheContentsAndKeepsAllVersions() async throws {
        ask(conflict())
        desk.beforeTrash.withLock { [desk] in
            $0 = { #expect(desk.read("item") == "theirs", "The duplicate comes first.") }
        }

        #expect(try await decisions.answer(conflict(), with: .keepMine) == .waiting)
        desk.beforeTrash.withLock { $0 = nil }

        #expect(desk.read("item") == "mine" && desk.read("copy") == "mine", "The copy stays until the upload is confirmed.")
        #expect(desk.trash == [Desk.name("item"): "theirs"])
        #expect(question?.copy?.progress == .replacing)

        engine.advance("item", to: .replaced)
        decisions.listChanged(engine.openQuestions ?? [])
        #expect(await eventually { desk.read("copy") == nil })
        #expect(desk.read("item") == "mine")
        #expect(desk.trash == [Desk.name("item"): "theirs", Desk.name("copy"): "mine"])
    }

    /// macOS has not brought the server's version here yet, or somebody saved another one.
    @Test(arguments: ["item", "copy"])
    func anotherVersionHereIsNotReplaced(changed: String) async throws {
        ask(conflict())
        desk.write("something else", to: changed)
        let before = desk.versions
        await #expect(throws: ItemFiles.Failure.self) { try await decisions.answer(conflict(), with: .keepMine) }
        #expect(desk.versions == before && desk.trash.isEmpty)
        #expect(question?.copy?.progress == .asked)
    }

    @Test func aVersionSavedAfterTheDuplicateIsNotReplaced() async throws {
        ask(conflict())
        desk.beforeTrash.withLock { [desk] in $0 = { desk.write("saved meanwhile", to: "item") } }
        await #expect(throws: ItemFiles.Failure.self) { try await decisions.answer(conflict(), with: .keepMine) }
        #expect(desk.versions == ["saved meanwhile", "mine", "theirs"])
        #expect(question?.copy?.progress == .asked && question?.revision == 2)
    }

    /// The list arrives while the answer is still carried out.
    @Test func aListDoesNotInterfereWithARunningAnswer() async throws {
        ask(conflict())
        desk.beforeTrash.withLock { [engine, decisions] in
            $0 = { Task { @MainActor in decisions.listChanged(engine.openQuestions ?? []) } }
        }
        #expect(try await decisions.answer(conflict(), with: .keepMine) == .waiting)
        try await Task.sleep(for: .milliseconds(50))
        #expect(question?.copy?.progress == .replacing && desk.read("item") == "mine")
    }

    /// The app ended after each step; a new session gets the list of the engine.
    enum Interruption: CaseIterable { case confirmed, duplicated, written, uploaded, trashed }

    @Test(arguments: Interruption.allCases)
    func anInterruptionLosesNoVersion(after step: Interruption) async throws {
        ask(conflict(.replacing))
        if step != .confirmed { try Data("theirs".utf8).write(to: desk.directory.appending(path: "trash").appending(path: Desk.name("item"))) }
        if [.written, .uploaded, .trashed].contains(step) { desk.write("mine", to: "item") }
        if [.uploaded, .trashed].contains(step) { ask(conflict(.replaced)) }
        if step == .trashed { try desk.files.trash(desk.url("copy")) }

        decisions.listChanged(engine.openQuestions ?? [])
        try await Task.sleep(for: .milliseconds(150))

        #expect(desk.versions == ["mine", "theirs"])
        switch step {
            case .confirmed, .duplicated:
                #expect(question?.copy?.progress == .asked && question?.revision == 2)
                #expect(desk.read("item") == "theirs" && desk.read("copy") == "mine")
            case .written:
                #expect(question?.copy?.progress == .replacing)
                #expect(desk.read("copy") == "mine", "The server does not have it in the item yet.")
            case .uploaded, .trashed:
                #expect(desk.read("item") == "mine" && desk.trash[Desk.name("copy")] == "mine")
        }
    }

    @Test func aCopyEditedSinceStays() async throws {
        desk.write("mine", to: "item")
        desk.write("mine, edited", to: "copy")
        ask(conflict(.replaced))
        decisions.listChanged(engine.openQuestions ?? [])
        #expect(await eventually { question == nil })
        #expect(engine.answers == [.keepBoth])
        #expect(desk.read("copy") == "mine, edited" && desk.trash.isEmpty)
    }

    @Test func aCopyThatCannotBePutInTheTrashStaysAndIsTriedAfterAnOutage() async throws {
        desk.write("mine", to: "item")
        ask(conflict(.replaced))
        desk.refusesToTrash.withLock { $0 = true }
        decisions.listChanged(engine.openQuestions ?? [])
        try await Task.sleep(for: .milliseconds(100))
        #expect(desk.read("copy") == "mine" && question?.choices == [.keepBoth])

        desk.refusesToTrash.withLock { $0 = false }
        decisions.listChanged(engine.openQuestions ?? [])
        try await Task.sleep(for: .milliseconds(100))
        #expect(desk.read("copy") == "mine", "Not at every list.")
        decisions.serverFailed()
        decisions.listChanged(engine.openQuestions ?? [])
        #expect(await eventually { desk.trash[Desk.name("copy")] == "mine" })
    }

    /// As when the account is removed.
    @Test func aSessionThatEndsLeavesTheItemAlone() async throws {
        ask(conflict())
        let gate = StepGate()
        let answer = Task { try await decisions.answer(conflict(), with: .keepMine) }
        desk.beforeTrash.withLock { [decisions] in
            $0 = {
                Task { @MainActor in
                    decisions.stop()
                    gate.open()
                }
                let end = Date(timeIntervalSinceNow: 2)
                while !gate.isOpen, Date() < end { usleep(1000) }
            }
        }
        await #expect(throws: CancellationError.self) { try await answer.value }
        #expect(desk.read("item") == "theirs" && desk.read("copy") == "mine")
    }
}

/// What the account says and does while versions wait for a decision.
@MainActor @Suite("Accounts with questions about versions", .timeLimit(.minutes(1)))
struct AccountVersionQuestionTests {
    private let world: AccountWorld
    private let model: AppModel
    private let account: Account

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        model = AppModel(services: world.services)
    }

    @Test(arguments: [conflict(), conflict(.replacing), deletion])
    private func theAccountIsNotUpToDate(question: Question) async throws {
        world.prepareEngine = { $0.openQuestions = [question] }
        await model.start()
        await world.clock.settle()
        world.servers.state.withLock { $0.checkFailure = nil }
        await world.checkClock.pass()
        let session = try #require(model.sessions.first)
        #expect(await eventually { SyncState.of(session.status) == .notSynced(1) })

        try #require(world.engine(of: account.id)).setQuestions([])
        model.engineFailuresChanged(domain: account.id.uuidString)
        #expect(await eventually { SyncState.of(session.status) == .upToDate })
        session.stop()
    }

    @Test func anInterruptedDecisionGoesOnAfterTheStart() async throws {
        let desk = try Desk()
        desk.write("mine", to: "item")
        world.folders.state.withLock { $0.files = desk.files }
        world.prepareEngine = { $0.openQuestions = [conflict(.replaced)] }
        await model.start()
        #expect(await eventually { desk.trash[Desk.name("copy")] == "mine" })
        model.sessions.forEach { $0.stop() }
    }

    @Test(arguments: [conflict(), conflict(.replacing)])
    private func removingTheAccountAnswersNothing(question: Question) async throws {
        let desk = try Desk()
        desk.write("mine", to: "item")
        world.folders.state.withLock {
            $0.files = desk.files
            $0.preserved = URL(filePath: "/preserved")
        }
        world.prepareEngine = { $0.openQuestions = [question] }
        await model.start()
        await world.clock.settle()
        let session = try #require(model.sessions.first)
        let engine = try #require(world.engine(of: account.id))

        #expect(try await model.removeAccount(session) == URL(filePath: "/preserved"))

        #expect(engine.answers.isEmpty)
        #expect(desk.read("item") == "mine" && desk.read("copy") == "mine" && desk.trash.isEmpty)
    }
}
