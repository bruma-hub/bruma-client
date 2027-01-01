//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import os
import Testing

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let path = "Folder/Report.txt"
private let mine = Data("The contents saved on this Mac".utf8)
private let theirs = Data("theirs".utf8)
private let savedOver = Data("saved over the copy".utf8)

/// How an edit comes to be kept as a copy.
enum WayToACopy: CaseIterable {
    /// The file changed on both sides.
    case conflict
    /// The edit had been uploaded as a new file, and another file replaced that one. The connection breaks once the copy is on the server.
    case besideReplacement
    /// The same, but the attempt got to its end.
    case besideReplacementRecorded
    /// macOS offers the edit as a new file, and its file is back.
    case offeredAsNew
}

/// What became of the copy before macOS repeats the edit, because it never got the answer.
enum StateOfTheCopy: CaseIterable {
    case unchanged, renamed
    /// Another version with the same contents, as after a lock.
    case newVersion, renamedWithNewVersion
    case savedOver, deleted
    /// The question about it could not be stored.
    case notRecorded
    /// The first one was saved over, and the attempt after that made another one, whose answer was lost too.
    case two, twoAndRenamed
}

/// What the user answers before the edit is repeated.
enum AnswerBeforeTheRepeat: CaseIterable {
    case none, keepBoth, keepMine, keepServers

    var choice: QuestionChoice? {
        switch self {
            case .none: nil
            case .keepBoth: .keepBoth
            case .keepMine: .keepMine
            case .keepServers: .keepServers
        }
    }
}

private func isRepeated(_ error: (any Error)?) -> Bool {
    (error as? CocoaError)?.code == .fileWriteUnknown || (error as? NSFileProviderError)?.code == .serverUnreachable
}

/// An edit macOS repeats until it is answered.
private struct RepeatedEdit {
    var fixture: UnknownItemFixture
    let way: WayToACopy

    var server: DAVServerMock { fixture.server }
    var files: [String: Data] { server.files(in: "Folder") }
    var filesBesideTheReport: [String] { files.keys.filter { $0 != "Report.txt" }.sorted() }
    var newFiles: Int { server.requests(method: "PUT").count { $0.headers["If-None-Match"] == "*" } }

    // MARK: - Getting there

    /// Right before the attempt that makes the copy.
    init(_ way: WayToACopy) async throws {
        self.way = way
        fixture = UnknownItemFixture(offersTrash: true)
        fixture.server.setListsTrash()
        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/Folder/Report.txt") }
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        _ = await server.kit.currentCapabilities(account: server.account)
        switch way {
            case .conflict:
                server[path] = .init(number: 42, etag: "v2", contents: theirs)
                #expect(try await isRepeated(offer()))
                try await fixture.recordItems()
            case .besideReplacement, .besideReplacementRecorded:
                server[path] = nil
                #expect(try await offer() != nil)
                let question = try #require(try await questions().first)
                try #require(await answer(question, .uploadAgain) == .accepted)
                #expect(try await offer() == nil)
                try #require(files == ["Report.txt": mine])
                try restart()
                server[path] = .init(number: 77, etag: "theirs-1", contents: theirs)
            case .offeredAsNew:
                server[path] = .init(number: 42, etag: "v2", contents: theirs)
        }
    }

    /// The first attempt, and what happened to its copy since.
    static func with(_ state: StateOfTheCopy, _ way: WayToACopy) async throws -> RepeatedEdit {
        var edit = try await RepeatedEdit(way)
        if state == .notRecorded {
            try await edit.store("CREATE TRIGGER refuse BEFORE INSERT ON versionQuestion BEGIN SELECT RAISE(ABORT, 'refused'); END")
        }
        try await edit.attemptWithoutAnswer()
        if state == .notRecorded {
            try await edit.store("DROP TRIGGER refuse")
        }
        let copy = "Folder/Report (conflicted copy).txt"
        try #require(edit.server[copy]?.contents == mine)
        edit.server[copy]?.checksum = nil
        try edit.restart()
        switch state {
            case .unchanged, .notRecorded: break
            case .renamed, .renamedWithNewVersion: edit.server.move(copy, to: "Folder/Mine.txt")
            case .newVersion: edit.server[copy]?.etag = "locked"
            case .deleted: edit.server[copy] = nil
            case .savedOver, .two, .twoAndRenamed:
                edit.server[copy]?.etag = "saved-over"
                edit.server[copy]?.contents = savedOver
        }
        if state == .renamedWithNewVersion { edit.server["Folder/Mine.txt"]?.etag = "locked" }
        if state == .two || state == .twoAndRenamed {
            let before = Set(edit.filesBesideTheReport)
            try await edit.attemptWithoutAnswer()
            let second = try #require(Set(edit.filesBesideTheReport).subtracting(before).first)
            try #require(edit.files[second] == mine)
            if state == .twoAndRenamed { edit.server.move("Folder/" + second, to: "Folder/Mine.txt") }
            try edit.restart()
        }
        return edit
    }

    /// Until the edit is in another copy. What macOS would be told is ignored, because the process ends before.
    private func attemptWithoutAnswer() async throws {
        let earlier = newFiles
        if way == .besideReplacement {
            let isSent = OSAllocatedUnfairLock(initialState: false)
            server.answer { request in
                if request.method == "PUT", request.headers["If-None-Match"] == "*" {
                    isSent.withLock { $0 = true }
                    return nil
                }
                return isSent.withLock { $0 } ? .offline : nil
            }
        }
        for _ in 0 ..< 4 where newFiles == earlier {
            _ = try await offer()
            if newFiles == earlier { try await fixture.recordItems() }
        }
        server.answer(with: nil)
        try #require(newFiles == earlier + 1)
    }

    mutating func restart() throws {
        fixture = try UnknownItemFixture(restarting: fixture)
        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/Folder/Report.txt") }
    }

    private func store(_ sql: String) async throws {
        try await fixture.manager.database.writer.write { try $0.execute(sql: sql) }
    }

    // MARK: - macOS

    func offer() async throws -> (any Error)? {
        way == .offeredAsNew ? try await create() : try await change(reportID, "Report.txt", to: mine, version: "v1")
    }

    /// - Returns: How often macOS had to offer it. Nil if it is repeated without end.
    func offerUntilAnswered() async throws -> Int? {
        for attempt in 1 ... 5 {
            guard let error = try await offer() else { return attempt }
            #expect(isRepeated(error))
            try await fixture.recordItems()
        }
        return nil
    }

    private func create() async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try mine.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.createItem(
                basedOn: ItemTemplate(reportID, "Report.txt", in: .init(folderID), contentType: .plainText), fields: [.contents, .filename], contents: url,
                options: .deletionConflicted, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    /// - Parameter contents: Nil puts the item in the Trash.
    private func change(_ identifier: String, _ name: String, to contents: Data?, version: String) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.modifyItem(
                ItemTemplate(identifier, name, in: contents == nil ? .trashContainer : .init(folderID), contentType: .plainText),
                baseVersion: .init(contentVersion: Data(version.utf8), metadataVersion: Data()), changedFields: contents == nil ? .parentItemIdentifier : .contents,
                contents: contents == nil ? nil : url, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    // MARK: - The user

    func questions() async throws -> [PendingQuestion] {
        let actions: PendingActions? = await UnknownItemFixture.waitForAnswer { answer in fixture.provider.getPendingActions { answer($0) } }
        return try #require(actions).questions
    }

    private func answer(_ question: PendingQuestion, _ choice: QuestionChoice) async -> QuestionAnswer {
        await UnknownItemFixture.waitForAnswer { answer in
            fixture.provider.answerQuestion(withIdentifier: question.itemIdentifier, revision: question.revision, choice: choice) { result, _ in answer(result) }
        }
    }

    /// Answers the question about a copy, once more if something changed, and does what the app does then.
    func decide(aboutCopy copy: String, _ choice: QuestionChoice) async throws {
        for _ in 0 ..< 3 {
            guard let question = try await questions().first(where: { $0.keptCopy?.itemIdentifier == copy }) else { return }
            switch await answer(question, choice) {
                case .accepted: return try await carryOut(choice, question)
                case .changed: continue
                default: Issue.record("The answer failed.")
            }
        }
        Issue.record("The question is asked again without end.")
    }

    private func carryOut(_ choice: QuestionChoice, _ question: PendingQuestion) async throws {
        func onServer(_ identifier: String) -> (name: String, file: DAVServerMock.Entry)? {
            files.keys.lazy.compactMap { name in server["Folder/" + name].map { (name, $0) } }.first { $0.1.ocId == identifier }
        }
        guard choice != .keepBoth, let kept = question.keptCopy, let copy = onServer(kept.itemIdentifier) else { return }
        try await fixture.recordItems()
        if choice == .keepMine {
            let item = try #require(onServer(question.itemIdentifier))
            #expect(try await change(question.itemIdentifier, item.name, to: copy.file.contents, version: item.file.etag) == nil)
        }
        #expect(try await change(kept.itemIdentifier, copy.name, to: nil, version: copy.file.etag) == nil)
    }
}

/// Where the edit of a conflict is, in every state its copy can be in when macOS repeats the edit. The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Suite("An edit kept as a copy, repeated")
    struct KeptEditTests {
        /// The edit ends in a file of the server, macOS gets an answer, and nothing more is made of it after that.
        private func expectSettled(_ edit: inout RepeatedEdit, copies: ClosedRange<Int>, _ context: Comment) async throws {
            #expect(try await edit.offerUntilAnswered() != nil, "\(context) is repeated without end.")
            #expect(copies.contains(edit.files.values.count { $0 == mine }), context)
            let files = edit.files
            try edit.restart()
            #expect(try await edit.offerUntilAnswered() != nil, context)
            #expect(edit.files == files, context)
        }

        @Test(arguments: WayToACopy.allCases, StateOfTheCopy.allCases)
        func aRepeatedEditIsInOneFile(way: WayToACopy, state: StateOfTheCopy) async throws {
            var edit = try await RepeatedEdit.with(state, way)
            defer { edit.fixture.finish() }

            try await expectSettled(&edit, copies: 1 ... 1, "\(way) \(state)")

            #expect(edit.files["Report.txt"] == theirs)
            #expect(edit.files.values.contains(savedOver) == [.savedOver, .two, .twoAndRenamed].contains(state))
            let kept = try #require(edit.files.first { $0.value == mine }?.key)
            let questions = try await edit.questions()
            #expect(questions.contains { $0.keptCopy?.itemIdentifier == edit.server["Folder/" + kept]?.ocId })
            // One of a deleted copy ends with the next search, or when it is answered.
            #expect(questions.count == ([.savedOver, .two, .twoAndRenamed, .deleted].contains(state) ? 2 : 1))
        }

        /// Whether the copy has the edit is unknown, so nothing is sent or answered as done.
        @Test(arguments: WayToACopy.allCases)
        func aCopyThatCannotBeComparedIsNotFollowedByAnother(way: WayToACopy) async throws {
            var edit = try await RepeatedEdit.with(.renamedWithNewVersion, way)
            defer { edit.fixture.finish() }
            let files = edit.files
            edit.server.answer { $0.method == "GET" ? .init(status: 503) : nil }

            for _ in 0 ..< 2 {
                #expect(try await isRepeated(edit.offer()))
                try await edit.fixture.recordItems()
            }

            #expect(edit.files == files)
            edit.server.answer(with: nil)
            try await expectSettled(&edit, copies: 1 ... 1, "\(way)")
        }

        /// - Parameter state: Those with something to answer.
        @Test(arguments: WayToACopy.allCases, StateOfTheCopy.allCases.filter { $0 != .notRecorded })
        func anAnswerBeforeTheRepeatLosesNothing(way: WayToACopy, state: StateOfTheCopy) async throws {
            let hasTwo = [.two, .twoAndRenamed].contains(state)
            for first in AnswerBeforeTheRepeat.allCases {
                for second in hasTwo ? AnswerBeforeTheRepeat.allCases : [.none] where first != .none || second != .none {
                    for isReversed in hasTwo && first != .none && second != .none ? [false, true] : [false] {
                        let context: Comment = "\(way) \(state) \(first) \(second) \(isReversed ? "second first" : "")"
                        var edit = try await RepeatedEdit.with(state, way)
                        defer { edit.fixture.finish() }
                        let copies = try await edit.questions().sorted { $0.date < $1.date }.compactMap(\.keptCopy?.itemIdentifier)
                        try #require(copies.count == (hasTwo ? 2 : 1), context)
                        var decisions = zip(copies, [first, second]).compactMap { copy, answer in answer.choice.map { (copy, $0) } }
                        if isReversed { decisions.reverse() }

                        for (copy, choice) in decisions { try await edit.decide(aboutCopy: copy, choice) }

                        // The question is forgotten then, so a copy whose name does not tell gets a second one, once.
                        let keepsBoth = decisions.contains { $0.1 == .keepBoth }
                        try await expectSettled(&edit, copies: 1 ... (keepsBoth ? 2 : 1), context)
                    }
                }
            }
        }
    }
}
