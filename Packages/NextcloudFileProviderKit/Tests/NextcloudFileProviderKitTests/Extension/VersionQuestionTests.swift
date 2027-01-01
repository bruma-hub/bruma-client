//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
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
private let copyPath = "Folder/Report (conflicted copy).txt"
private let mine = Data("The contents saved on this Mac".utf8)
private let theirs = Data("theirs".utf8)
private let newer = Data("their next version".utf8)

private func isRepeated(_ error: (any Error)?) -> Bool {
    (error as? CocoaError)?.code == .fileWriteUnknown || (error as? NSFileProviderError)?.code == .serverUnreachable
}

private func digest(_ contents: Data) throws -> String {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try contents.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try Item.uploadDigest(at: url, isCancelled: { false }).digest
}

private extension UnknownItemFixture {
    static func recorded(offersTrash: Bool = true) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: offersTrash)
        if offersTrash {
            fixture.server.setListsTrash()
        }
        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/.Trash/Report.txt") }
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
        return fixture
    }

    /// The edit is refused once, a listing says why, and then it is kept as a copy.
    func makeConflict(_ contents: Data = mine, basedOn version: String = "v1", theirs etag: String = "v2") async throws {
        server[path]?.etag = etag
        server[path]?.contents = theirs
        server[path]?.checksum = nil
        #expect(try await isRepeated(save(contents, basedOn: version)))
        try await recordItems()
    }

    static func withQuestion() async throws -> UnknownItemFixture {
        let fixture = try await recorded()
        try await fixture.makeConflict()
        #expect(try await fixture.save(mine) == nil)
        return fixture
    }

    func save(_ contents: Data, basedOn version: String = "v1") async throws -> (any Error)? {
        try await change([.contents], contents: contents, version: version)
    }

    func change(
        _ fields: NSFileProviderItemFields, of identifier: String = reportID, name: String = "Report.txt", parent: NSFileProviderItemIdentifier = .init(folderID),
        contents: Data? = nil, version: String, started: (Progress) -> Void = { _ in }
    ) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let error: (any Error)? = await Self.waitForAnswer { answer in
            started(provider.modifyItem(
                ItemTemplate(identifier, name, in: parent, contentType: .plainText), baseVersion: .init(contentVersion: Data(version.utf8), metadataVersion: Data()),
                changedFields: fields, contents: contents == nil ? nil : url, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) })
        }
        await MainActor.run {}
        return error
    }

    /// macOS repeats an edit until it is answered, and lists the folder meanwhile.
    func saveUntilAnswered(_ contents: Data, basedOn version: String = "v1") async throws {
        for _ in 0 ..< 4 {
            let error = try await save(contents, basedOn: version)
            if error == nil { return }
            #expect(isRepeated(error))
            try await recordItems()
        }
        Issue.record("The edit is repeated without end.")
    }

    /// The user edits the copy, and that is uploaded.
    func editCopy(_ contents: Data) async throws {
        let copy = try #require(copy)
        #expect(try await change([.contents], of: copy.ocId, name: "Report (conflicted copy).txt", contents: contents, version: copy.etag) == nil)
        try #require(self.copy?.contents == contents)
    }

    /// Whether a file on the server has these contents.
    func serverHolds(_ contents: Data) -> Bool {
        ["", " (conflicted copy)", " (conflicted copy 2)", " (conflicted copy 3)"].contains { server["Folder/Report\($0).txt"]?.contents == contents }
    }

    /// As after half an hour, or at the start of a process.
    func forgetCapabilities() async {
        let account = server.account.ncKitAccount
        guard let known = await RetrievedCapabilitiesActor.shared.getCapabilities(for: account) else { return }
        await RetrievedCapabilitiesActor.shared.setCapabilities(forAccount: account, capabilities: known.capabilities, retrievedAt: .distantPast)
    }

    func trash(_ identifier: String, name: String, version: String) async throws -> (any Error)? {
        try await change([.parentItemIdentifier], of: identifier, name: name, parent: .trashContainer, version: version)
    }

    func questions() async throws -> [PendingQuestion] {
        let actions: PendingActions? = await Self.waitForAnswer { answer in provider.getPendingActions { answer($0) } }
        return try #require(actions).questions
    }

    func question() async throws -> PendingQuestion {
        let questions = try await questions()
        try #require(questions.count == 1)
        return questions[0]
    }

    func answer(_ question: PendingQuestion, _ choice: QuestionChoice) async -> QuestionAnswer {
        await answerWithError(question, choice).result
    }

    func answerWithError(_ question: PendingQuestion, _ choice: QuestionChoice) async -> (result: QuestionAnswer, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            provider.answerQuestion(withIdentifier: question.itemIdentifier, revision: question.revision, choice: choice) { answer(($0, $1)) }
        }
    }

    /// As a full disk does.
    func refuseToStore(_ operation: String) throws {
        try manager.database.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE \(operation) ON versionQuestion BEGIN SELECT RAISE(ABORT, 'refused'); END") }
    }

    func storeAgain() throws {
        try manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER refuse") }
    }

    /// The Trash of macOS already told the engine.
    var copy: DAVServerMock.Entry? { server[copyPath] }
    var uploads: Int { server.requests(method: "PUT").count }
    var copies: Int { ["", " 2", " 3"].compactMap { server["Folder/Report (conflicted copy\($0)).txt"] }.count }

    func goOffline() { server.answer { _ in .offline } }

    /// macOS hears of every change on the server.
    func scan() async throws {
        try materialize(folderID)
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        var anchor = Enumerator.syncAnchor(at: .distantPast, storeIdentity: manager.storeIdentity)
        for _ in 0 ..< 2 {
            let observer = RecordingObserver()
            enumerator.enumerateChanges?(for: observer, from: anchor)
            _ = try await observer.identifiers()
            anchor = await Self.waitForAnswer { answer in enumerator.currentSyncAnchor? { answer($0!) } }
        }
    }
}

/// Questions about versions that are on the server. The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Suite("Questions about versions")
    struct VersionQuestionTests {
        // MARK: - Changed on both sides

        @Test func aConflictIsOneQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }

            let question = try await fixture.question()

            #expect(question.itemIdentifier == reportID)
            #expect(question.situation == .changedOnBothSides)
            #expect(question.name == "Report.txt" && question.path == path)
            let copy = try #require(question.keptCopy)
            #expect(copy.itemIdentifier == fixture.copy?.ocId)
            #expect(copy.name == "Report (conflicted copy).txt" && copy.path == copyPath)
            #expect(try copy.digest == digest(mine))
            #expect(copy.progress == .asked)
            #expect(try fixture.manager.openFailures().totalCount == 0)
            let record = try #require(try fixture.manager.versionQuestion(ofItem: reportID, revision: question.revision))
            #expect(record.version == "v2" && record.copyVersion == fixture.copy?.etag)
        }

        /// - Parameter listsChecksum: The server does not have one for every file.
        @Test(arguments: [true, false])
        func theSameContentsAreNoQuestion(listsChecksum: Bool) async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            #expect(try await { fixture.server[path]?.etag = "v2"; return try await isRepeated(fixture.save(mine)) }())
            fixture.server[path]?.contents = mine
            fixture.server[path]?.checksum = listsChecksum ? fixture.server.requests(method: "PUT").last?.headers["OC-Checksum"] : nil
            try await fixture.recordItems()

            #expect(try await fixture.save(mine) == nil)

            #expect(fixture.copies == 0)
            #expect(try await fixture.questions().isEmpty)
        }

        @Test func aCopyTheServerRefusesIsNoQuestionAboutVersions() async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            try await fixture.makeConflict()
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(403, "Forbidden") : nil }

            #expect(try await fixture.save(mine) != nil)

            #expect(try await fixture.questions().map(\.situation) == [.notPermitted])
        }

        /// The copy is on the server then, without a checksum as after an upload in one piece.
        @Test(arguments: [false, true])
        func aQuestionThatCannotBeStoredRepeatsTheEditWithoutASecondCopy(restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            try await fixture.makeConflict()
            try fixture.refuseToStore("INSERT")

            #expect(try await isRepeated(fixture.save(mine)))
            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.retainsLocalUpload == true)
            let uploads = fixture.uploads
            fixture.server[copyPath]?.checksum = nil
            #expect(try await isRepeated(fixture.save(mine)))
            try fixture.storeAgain()
            if restarts {
                fixture = try UnknownItemFixture(restarting: fixture)
            }

            #expect(try await fixture.save(mine) == nil)

            #expect(fixture.uploads == uploads)
            #expect(fixture.copies == 1)
            #expect(try await fixture.question().keptCopy?.itemIdentifier == fixture.copy?.ocId)
        }

        /// The process ends after the copy was recorded, before macOS gets its answer.
        @Test(arguments: [false, true])
        func aRepeatedEditFindsItsCopy(isRenamed: Bool) async throws {
            var fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            let uploads = fixture.uploads
            fixture.server[copyPath]?.checksum = nil
            if isRenamed {
                fixture.server.move(copyPath, to: "Folder/Mine.txt")
            }
            fixture = try UnknownItemFixture(restarting: fixture)

            for _ in 0 ..< 3 {
                if try await fixture.save(mine) == nil { break }
                try await fixture.recordItems()
            }

            #expect(fixture.uploads <= uploads + 1, "The edit itself is refused once more.")
            #expect(fixture.copies == (isRenamed ? 0 : 1))
            let again = try await fixture.question()
            #expect(again.revision == question.revision)
            #expect(again.keptCopy?.itemIdentifier == question.keptCopy?.itemIdentifier)
        }

        /// Whether the copy has the edit is unknown, so nothing is sent or answered as done.
        @Test func aCopyThatCannotBeComparedIsNotSentAgain() async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            try await fixture.makeConflict()
            fixture.server[copyPath] = .init(number: 45, etag: "c1", contents: mine)
            let uploads = fixture.uploads
            fixture.server.answer { $0.method == "GET" ? .init(status: 503) : nil }

            #expect(try await isRepeated(fixture.save(mine)))

            #expect(fixture.uploads == uploads && fixture.copies == 1)
            fixture.server.answer(with: nil)
            #expect(try await fixture.save(mine) == nil)
            #expect(fixture.uploads == uploads && fixture.copies == 1)
            #expect(try await fixture.questions().count == 1)
        }

        @Test func everyCopyHasItsOwnQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let first = try await fixture.question()
            let later = Data("saved later".utf8)
            try await fixture.makeConflict(later, basedOn: "v2", theirs: "v3")
            #expect(try await fixture.save(later, basedOn: "v2") == nil)

            let questions = try await fixture.questions()

            #expect(questions.count == 2 && Set(questions.map(\.revision)).count == 2)
            #expect(try Set(questions.compactMap(\.keptCopy?.digest)) == [digest(mine), digest(later)])
            #expect(await fixture.answer(first, .keepBoth) == .accepted)
            #expect(try await fixture.question().keptCopy?.digest == digest(later))
            #expect(fixture.copies == 2)
        }

        // MARK: - The edit is always in a file on the server

        private static let edited = Data("mine, edited in the copy".utf8)

        /// The question is about the edited copy then, and macOS offers the first edit again.
        @Test(arguments: [QuestionChoice.keepServers, .keepMine], [false, true])
        func anEditWhoseCopyWasEditedIsKeptAgain(choice: QuestionChoice, restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            try await fixture.editCopy(Self.edited)
            #expect(await fixture.answer(question, choice) == .changed)
            if restarts {
                fixture = try UnknownItemFixture(restarting: fixture)
            }

            try await fixture.saveUntilAnswered(mine)

            #expect(fixture.serverHolds(mine) && fixture.serverHolds(Self.edited) && fixture.serverHolds(theirs))
            #expect(try await Set(fixture.questions().compactMap(\.keptCopy?.digest)) == [digest(mine), digest(Self.edited)])
        }

        /// The last listing says that the item has the edit, but somebody replaced it since.
        /// - Parameter algorithm: Other clients can send SHA-1.
        @Test(arguments: ["SHA256", "SHA1"])
        func anEditTheItemNoLongerHasIsKept(algorithm: String) async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            fixture.server[path]?.etag = "v2"
            #expect(try await isRepeated(fixture.save(mine)))
            fixture.server[path]?.contents = mine
            fixture.server[path]?.checksum = algorithm == "SHA1"
                ? "SHA1:" + Insecure.SHA1.hash(data: mine).map { String(format: "%02x", $0) }.joined()
                : fixture.server.requests(method: "PUT").last?.headers["OC-Checksum"]
            try await fixture.recordItems()
            fixture.server[path]?.etag = "v3"
            fixture.server[path]?.contents = newer
            fixture.server[path]?.checksum = nil

            try await fixture.saveUntilAnswered(mine)

            #expect(fixture.serverHolds(mine) && fixture.serverHolds(newer))
        }

        /// The item had the edit, then another version, and then somebody put the first one back.
        @Test func aVersionThatIsBackIsTheEditAgain() async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            fixture.server[path]?.etag = "v2"
            #expect(try await isRepeated(fixture.save(mine)))
            fixture.server[path]?.contents = mine
            fixture.server[path]?.checksum = fixture.server.requests(method: "PUT").last?.headers["OC-Checksum"]
            let withMine = try #require(fixture.server[path])
            try await fixture.recordItems()
            fixture.server[path]?.etag = "v3"
            fixture.server[path]?.contents = newer
            fixture.server[path]?.checksum = nil
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
            #expect(try await fixture.save(mine) != nil)
            fixture.server.answer(with: nil)
            fixture.server[path] = withMine

            try await fixture.saveUntilAnswered(mine)

            #expect(fixture.copies == 0)
        }

        @Test func anEditedCopyCanBeKept() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            try await fixture.editCopy(Self.edited)
            fixture.server[copyPath]?.checksum = nil
            #expect(try await fixture.answer(fixture.question(), .keepMine) == .changed)

            let next = try await fixture.question()
            #expect(try next.keptCopy?.digest == digest(Self.edited))
            #expect(await fixture.answer(next, .keepMine) == .accepted)
            #expect(try await fixture.save(Self.edited, basedOn: "v2") == nil)

            #expect(try await fixture.question().keptCopy?.progress == .replaced)
            #expect(fixture.server[path]?.contents == Self.edited)
        }

        @Test func aCopyThatCannotBeReadIsNoNewQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            try await fixture.editCopy(Self.edited)
            fixture.server[copyPath]?.checksum = nil
            fixture.server.answer { $0.method == "GET" ? .init(status: 503) : nil }

            #expect(await fixture.answer(question, .keepServers) == .failed)

            #expect(try await fixture.question().revision == question.revision)
            #expect(try await fixture.question().keptCopy?.digest == digest(mine))
        }

        /// - Parameter isCancelled: Otherwise the server fails.
        @Test(arguments: [false, true])
        func anItemThatCannotBeComparedNowIsNotAnswered(isCancelled: Bool) async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            let sameSize = Data(mine.reversed())
            fixture.server[path]?.etag = "v2"
            fixture.server[path]?.contents = sameSize
            #expect(try await isRepeated(fixture.save(mine)))
            try await fixture.recordItems()
            let uploads = fixture.uploads
            let running = OSAllocatedUnfairLock<Progress?>(uncheckedState: nil)
            if isCancelled {
                fixture.server.run { request in
                    if request.method == "GET" { running.withLockUnchecked { $0?.cancel() } }
                }
            } else {
                fixture.server.answer { $0.method == "GET" ? .init(status: 503) : nil }
            }

            let error = try await fixture.change([.contents], contents: mine, version: "v1") { progress in running.withLockUnchecked { $0 = progress } }

            #expect(isCancelled ? (error as? CocoaError)?.code == .userCancelled : isRepeated(error))
            #expect(fixture.uploads == uploads && fixture.copies == 0)
            fixture.server.run(beforeAnswer: nil)
            fixture.server.answer(with: nil)
            #expect(try await fixture.save(mine) == nil)
            #expect(fixture.copies == 1 && fixture.server[path]?.contents == sameSize)
        }

        /// A copy too many is better than an edit that is only on this Mac.
        @Test func anItemThatMayNotBeReadDoesNotHoldTheEdit() async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            fixture.server[path]?.etag = "v2"
            fixture.server[path]?.contents = Data(mine.reversed())
            #expect(try await isRepeated(fixture.save(mine)))
            try await fixture.recordItems()
            fixture.server.answer { $0.method == "GET" ? DAVServerMock.davError(403, "Forbidden") : nil }

            #expect(try await fixture.save(mine) == nil)

            #expect(fixture.copy?.contents == mine)
            #expect(try await fixture.question().situation == .changedOnBothSides)
        }

        @Test func aComparedVersionIsNotDownloadedAgain() async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            fixture.server[path]?.etag = "v2"
            fixture.server[path]?.contents = Data(mine.reversed())
            #expect(try await isRepeated(fixture.save(mine)))
            try await fixture.recordItems()
            fixture.server.answer { $0.method == "PUT" ? .init(status: 503) : nil }
            let downloads = fixture.server.requests(method: "GET").count

            for _ in 0 ..< 3 { #expect(try await isRepeated(fixture.save(mine))) }

            #expect(fixture.server.requests(method: "GET").count == downloads + 1)
        }

        /// Two copies of one file, whose questions are asked again at the same time.
        @Test func twoQuestionsOfOneItemNeverHaveTheSameRevision() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let later = Data("saved later".utf8)
            try await fixture.makeConflict(later, basedOn: "v2", theirs: "v3")
            #expect(try await fixture.save(later, basedOn: "v2") == nil)
            let records = try await fixture.questions().compactMap { try fixture.manager.versionQuestion(ofItem: reportID, revision: $0.revision) }
            try #require(records.count == 2)
            let date = Date(timeIntervalSinceNow: 60)

            for record in records {
                #expect(try fixture.manager.replace(record, with: record.asked(again: "v4"), at: date))
            }

            #expect(try await Set(fixture.questions().map(\.revision)).count == 2)
        }

        // MARK: - Answers about a conflict

        @Test func keepingBothOnlyEndsTheQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            let requests = fixture.server.requests.count

            #expect(await fixture.answer(question, .keepBoth) == .accepted)

            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.server.requests.count == requests)
            #expect(fixture.server[path]?.contents == theirs && fixture.copy?.contents == mine)
            #expect(await fixture.answer(question, .keepBoth) == .changed)
        }

        @Test(arguments: [false, true])
        func keepingTheServersEndsOnceTheCopyIsInTheTrash(restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            if restarts {
                fixture = try UnknownItemFixture(restarting: fixture)
            }
            let question = try await fixture.question()
            let copy = try #require(fixture.copy)

            #expect(await fixture.answer(question, .keepServers) == .accepted)
            #expect(try await fixture.question().revision == question.revision, "Until the app has put it there.")
            #expect(try await fixture.trash(copy.ocId, name: "Report (conflicted copy).txt", version: copy.etag) == nil)

            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.server.trashedContents == [mine])
            #expect(fixture.server[path]?.contents == theirs)
        }

        private static let discarding = [QuestionChoice.keepServers, .keepMine]

        @Test(arguments: discarding, [path, copyPath])
        func aVersionThatChangedSinceIsAskedAbout(choice: QuestionChoice, changedPath: String) async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            fixture.server[changedPath]?.etag = "newer"
            fixture.server[changedPath]?.contents = newer
            fixture.server[changedPath]?.checksum = nil

            #expect(await fixture.answer(question, choice) == .changed)

            let next = try await fixture.question()
            #expect(next.revision > question.revision)
            #expect(next.keptCopy?.progress == .asked)
            #expect(await fixture.answer(question, choice) == .changed, "The old revision does nothing.")
            #expect(await fixture.answer(next, choice) == .accepted)
        }

        @Test(arguments: discarding, [path, copyPath])
        func aVersionThatIsGoneEndsTheQuestion(choice: QuestionChoice, gonePath: String) async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            fixture.server[gonePath] = nil

            #expect(await fixture.answer(question, choice) == .changed)

            #expect(try await fixture.questions().isEmpty)
        }

        @Test func theUsersVersionInTheItemEndsTheQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            fixture.server[path]?.etag = "newer"
            fixture.server[path]?.contents = mine
            fixture.server[path]?.checksum = fixture.copy?.checksum

            #expect(await fixture.answer(question, .keepServers) == .changed)

            #expect(try await fixture.questions().isEmpty)
        }

        @Test(arguments: discarding)
        func withoutTheServerTheQuestionStays(choice: QuestionChoice) async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            fixture.goOffline()

            let answer = await fixture.answerWithError(question, choice)

            #expect(answer.result == .failed && answer.error != nil)
            #expect(try await fixture.question().revision == question.revision)
        }

        @Test func aChoiceOfAnotherQuestionIsRefused() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            for choice in [QuestionChoice.tryAgain, .cancel, .keep, .deleteAnyway] {
                #expect(try await fixture.answer(fixture.question(), choice) == .failed)
            }
        }

        // MARK: - What ends it, and what does not

        @Test(arguments: [path, copyPath], [false, true])
        func deletingAVersionHereEndsTheQuestion(deletedPath: String, usesTrash: Bool) async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let deleted = try #require(fixture.server[deletedPath])

            let error = usesTrash
                ? try await fixture.trash(deleted.ocId, name: (deletedPath as NSString).lastPathComponent, version: deleted.etag)
                : await fixture.delete(deleted.ocId, baseVersion: Data(deleted.etag.utf8))

            #expect(error == nil)
            #expect(try await fixture.questions().isEmpty)
        }

        @Test(arguments: [path, copyPath])
        func deletingAVersionOnTheServerEndsTheQuestion(deletedPath: String) async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            try await fixture.scan()
            #expect(try await fixture.questions().count == 1)
            fixture.server[deletedPath] = nil
            fixture.server["Folder"]?.etag = "folder-2"
            fixture.server[""]?.etag = "root-2"

            try await fixture.scan()

            #expect(try await fixture.questions().isEmpty)
        }

        @Test func deletingTheFolderEndsTheQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            #expect(await fixture.delete(folderID, baseVersion: Data("folder-1".utf8)) == nil)
            #expect(try await fixture.questions().isEmpty)
        }

        @Test func trashingAFolderWithTheCopyEndsTheQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            fixture.server["Other"] = .init(number: 44, directory: true, etag: "other-1")
            fixture.server.move(copyPath, to: "Other/Mine.txt")
            try await fixture.recordItems()
            let listing = await Enumerator.readServerUrl(
                fixture.server.account.davFilesUrl + "/Other", account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock()
            )
            try #require(listing.error == nil)
            #expect(try await fixture.question().keptCopy?.path == "Other/Mine.txt")

            #expect(try await fixture.trash(UnknownItemFixture.identifier(44), name: "Other", version: "other-1") == nil)

            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.server[path]?.contents == theirs)
        }

        @Test func aNewNameDoesNotEndTheQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            #expect(try await fixture.change([.filename], name: "Plan.txt", version: "v2") == nil)
            fixture.server.move(copyPath, to: "Folder/Mine.txt")
            fixture.server["Folder"]?.etag = "folder-2"
            fixture.server[""]?.etag = "root-2"
            try await fixture.scan()

            let now = try await fixture.question()

            #expect(now.revision == question.revision)
            #expect(now.name == "Plan.txt" && now.keptCopy?.name == "Mine.txt")
            #expect(await fixture.answer(now, .keepServers) == .accepted)
        }

        @Test func theEndOfOtherFailuresDoesNotEndTheQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            for operation in [SyncOperation(kind: .modify, item: .init(reportID)), SyncOperation(kind: .fetch, item: .init("other"))] {
                fixture.provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: operation)
                fixture.provider.failureLog.record(nil, of: operation)
            }
            fixture.manager.noteBackingStore(Data("one".utf8))
            fixture.manager.noteBackingStore(Data("two".utf8))

            #expect(try fixture.manager.openFailures().totalCount == 0)
            #expect(try await fixture.questions().count == 1)
        }

        @Test func theQuestionAboutAnItemInTheTrashHasTheNameMacOSShows() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            var report = try #require(fixture.manager.itemMetadata(ocId: reportID))
            report.serverUrl = fixture.manager.account.trashUrl
            report.fileName = "Report.txt.d1798741929"
            report.trashbinFileName = "Report.txt"
            fixture.manager.addItemMetadata(report)

            #expect(try await fixture.question().name == "Report.txt")
        }

        /// A held change of the item is another question.
        @Test func aHeldChangeOfTheItemIsAskedBesides() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "MOVE" ? DAVServerMock.davError(403, "Forbidden") : nil }
            #expect(try await fixture.change([.filename], name: "Plan.txt", version: "v2") != nil)
            let held = try #require(try await fixture.questions().first { $0.situation == .notPermitted })
            #expect(try await fixture.questions().count == 2)

            #expect(await fixture.answer(held, .tryAgain) == .accepted)
            fixture.server.answer(with: nil)
            #expect(try await fixture.change([.filename], name: "Plan.txt", version: "v2") == nil)

            #expect(try await fixture.question().situation == .changedOnBothSides)
        }

        @Test func aRemovedAccountLeavesNoNames() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            #expect(fixture.provider.failureLog.erase(databaseAt: nil))
            #expect(try fixture.manager.questions().isEmpty)
            let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            #expect(throws: (any Error).self) { try fixture.manager.askAboutRefusedDeletion(of: row) }
        }

        // MARK: - Keep Mine

        private func startKeepingMine(_ fixture: UnknownItemFixture) async throws -> PendingQuestion {
            #expect(try await fixture.answer(fixture.question(), .keepMine) == .accepted)
            return try await fixture.question()
        }

        /// The server does not list a checksum of its version, so the engine downloads it.
        @Test func keepingMineBeginsWithBothContents() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }

            let copy = try #require(try await startKeepingMine(fixture).keptCopy)

            #expect(copy.progress == .replacing)
            #expect(try copy.replacedDigest == digest(theirs))
            #expect(try copy.digest == digest(mine))
            #expect(fixture.server[path]?.contents == theirs && fixture.copy?.contents == mine)
        }

        @Test func aVersionThatCannotBeReadIsNotReplaced() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            fixture.server.answer { $0.method == "GET" ? .init(status: 503) : nil }

            #expect(await fixture.answer(question, .keepMine) == .failed)

            #expect(try await fixture.question().keptCopy?.progress == .asked)
        }

        /// - Parameter interruption: The process ends after the upload was recorded and before the question is, or before the upload.
        @Test(arguments: [nil, "upload", "answer"])
        func theConfirmedUploadLeavesOnlyTheCopy(interruption: String?) async throws {
            var fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await startKeepingMine(fixture)
            if interruption == "answer" {
                try fixture.refuseToStore("UPDATE")
                #expect(try await isRepeated(fixture.save(mine, basedOn: "v2")))
                #expect(try await fixture.question().keptCopy?.progress == .replacing)
                try fixture.storeAgain()
                fixture.server[path]?.checksum = nil
                fixture.server[copyPath]?.checksum = nil
            }
            if interruption != nil {
                fixture = try UnknownItemFixture(restarting: fixture)
            }

            for _ in 0 ..< 3 {
                if try await fixture.save(mine, basedOn: "v2") == nil { break }
                try await fixture.recordItems()
            }

            let replaced = try await fixture.question()
            #expect(replaced.keptCopy?.progress == .replaced)
            #expect(replaced.revision == question.revision)
            #expect(fixture.server[path]?.contents == mine && fixture.server[path]?.ocId == reportID)
            #expect(fixture.copies == 1)
            #expect(try fixture.manager.openFailures().totalCount == 0)
            let copy = try #require(fixture.copy)
            #expect(try await fixture.trash(copy.ocId, name: "Report (conflicted copy).txt", version: copy.etag) == nil)
            #expect(try await fixture.questions().isEmpty)
        }

        /// The user answers while the engine finishes the call that made the copy.
        @Test func aCopyIsNotTakenForTheUploadOfTheItem() async throws {
            let fixture = try await UnknownItemFixture.recorded()
            defer { fixture.finish() }
            try await fixture.makeConflict()
            let answers = OSAllocatedUnfairLock(initialState: [QuestionAnswer]())
            fixture.server.run { request in
                if request.method == "PUT" { await fixture.forgetCapabilities() }
                guard request.path.hasSuffix("/cloud/capabilities"), let question = try? await fixture.questions().first else { return }
                let answer = await fixture.answer(question, .keepMine)
                answers.withLock { $0.append(answer) }
            }

            #expect(try await fixture.save(mine) == nil)
            fixture.server.run(beforeAnswer: nil)

            try #require(!answers.withLock { $0 }.isEmpty, "The question was stored before the call ended.")
            #expect(try await fixture.question().keptCopy?.progress != .replaced)
            #expect(fixture.server[path]?.contents == theirs)
        }

        @Test func anAnswerDoesNotRunBesideACallOnTheItem() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()
            for busy in [reportID, try #require(fixture.copy).ocId] {
                try #require(fixture.manager.transfers.beginItemModification(ocId: busy))
                #expect(await fixture.answer(question, .keepMine) == .failed)
                fixture.manager.transfers.endItemModification(ocId: busy)
            }
            #expect(try await fixture.question().keptCopy?.progress == .asked)
            #expect(await fixture.answer(question, .keepMine) == .accepted)
        }

        @Test func ofTwoAnswersAtOnceOneCounts() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await fixture.question()

            async let first = fixture.answer(question, .keepMine)
            async let second = fixture.answer(question, .keepMine)
            let answers = await [first, second]

            #expect(answers.count { $0 == .accepted } == 1)
            let now = try await fixture.question()
            #expect(now.keptCopy?.progress == .replacing && now.revision == question.revision)
        }

        /// The user lost the right to change the item.
        @Test func anUploadThatIsRefusedForGoodCanBeGivenUp() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            _ = try await startKeepingMine(fixture)
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(403, "Forbidden") : nil }
            #expect(try await fixture.save(mine, basedOn: "v2") != nil)

            let question = try #require(try await fixture.questions().first { $0.keptCopy != nil })

            #expect(question.keptCopy?.progress == .refused)
            #expect(await fixture.answer(question, .keepBoth) == .accepted)
            #expect(try await fixture.questions().map(\.situation) == [.notPermitted])
            #expect(fixture.server[path]?.contents == theirs && fixture.copy?.contents == mine)
        }

        /// The edit is held for that, and not because the server refuses it.
        @Test func anUploadIsNotCalledRefusedWhenTheItemWasDeleted() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            _ = try await startKeepingMine(fixture)
            fixture.server[path] = nil
            #expect(try await fixture.save(mine, basedOn: "v2") != nil)
            try #require(try await fixture.questions().contains { $0.situation == .fileDeletedThere })

            #expect(try await fixture.questions().compactMap(\.keptCopy?.progress) == [.replacing])
        }

        /// The item changed on the server before the upload.
        @Test(arguments: [false, true])
        func aVersionNobodySavedIsNotReplaced(restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await startKeepingMine(fixture)
            fixture.server[path]?.etag = "v3"
            fixture.server[path]?.contents = newer
            if restarts {
                fixture = try UnknownItemFixture(restarting: fixture)
            }

            #expect(try await isRepeated(fixture.save(mine, basedOn: "v2")))
            try await fixture.recordItems()
            #expect(try await fixture.save(mine, basedOn: "v2") == nil)

            #expect(fixture.server[path]?.contents == newer)
            #expect(fixture.copy?.contents == mine && fixture.copies == 1)
            let next = try await fixture.question()
            #expect(next.revision > question.revision && next.keptCopy?.progress == .asked)
            #expect(await fixture.answer(next, .keepServers) == .accepted, "It names the version the server has now.")
        }

        @Test func anotherEditOfTheItemAsksAgain() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await startKeepingMine(fixture)

            #expect(try await fixture.save(Data("another edit".utf8), basedOn: "v2") == nil)

            let next = try await fixture.question()
            #expect(next.revision > question.revision && next.keptCopy?.progress == .asked)
        }

        @Test func theAppCanReturnToTheQuestion() async throws {
            let fixture = try await UnknownItemFixture.withQuestion()
            defer { fixture.finish() }
            let question = try await startKeepingMine(fixture)
            #expect(await fixture.answer(question, .keepServers) == .changed, "The item may have the user's version already.")

            #expect(await fixture.answer(question, .askAgain) == .accepted)

            let next = try await fixture.question()
            #expect(next.revision > question.revision && next.keptCopy?.progress == .asked && next.keptCopy?.replacedDigest == nil)
        }

        // MARK: - Deleted here, changed there

        private func changedOnServer() async throws -> UnknownItemFixture {
            let fixture = try await UnknownItemFixture.recorded()
            fixture.server[path]?.etag = "v2"
            fixture.server[path]?.contents = theirs
            fixture.server["Folder"]?.etag = "folder-2"
            return fixture
        }

        private func isRejected(_ error: (any Error)?) -> Bool { (error as? NSFileProviderError)?.code == .deletionRejected }

        @Test(arguments: [false, true], [QuestionChoice.keep, .deleteAnyway])
        func aRefusedDeletionIsAQuestion(usesTrash: Bool, choice: QuestionChoice) async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            func delete(_ version: String) async throws -> (any Error)? {
                usesTrash ? try await fixture.trash(reportID, name: "Report.txt", version: version) : await fixture.delete(baseVersion: Data(version.utf8))
            }

            let error = try await delete("v1")
            #expect(usesTrash ? error == nil : isRejected(error))

            let question = try await fixture.question()
            #expect(question.itemIdentifier == reportID && question.situation == .deletedHereChangedThere && question.keptCopy == nil)
            #expect(question.name == "Report.txt" && question.path == path)
            #expect(try fixture.manager.openFailures().totalCount == 0)
            #expect(await fixture.answer(question, choice) == .accepted)
            if choice == .deleteAnyway {
                #expect(try await fixture.question().revision == question.revision, "Until macOS deletes it.")
                #expect(try await delete("v2") == nil)
            }
            #expect(try await fixture.questions().isEmpty)
            #expect((fixture.server[path] == nil) == (choice == .deleteAnyway))
        }

        @Test func anItemThatChangedOnceMoreIsNotDeleted() async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            #expect(await isRejected(fixture.delete()))
            let question = try await fixture.question()
            fixture.server[path]?.etag = "v3"

            #expect(await fixture.answer(question, .deleteAnyway) == .changed)
            let second = try await fixture.question()
            #expect(second.revision > question.revision)
            #expect(await fixture.answer(second, .deleteAnyway) == .accepted)
            fixture.server[path]?.etag = "v4"
            #expect(await isRejected(fixture.delete(baseVersion: Data("v3".utf8))))

            #expect(try await fixture.question().revision > second.revision)
            #expect(fixture.server[path] != nil)
        }

        @Test func withoutTheServerNothingIsDeleted() async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            #expect(await isRejected(fixture.delete()))
            let question = try await fixture.question()
            fixture.goOffline()
            #expect(await fixture.answer(question, .deleteAnyway) == .failed)
            #expect(try await fixture.question().revision == question.revision)
        }

        @Test(arguments: [path, "Folder"])
        func aQuestionThatCannotBeStoredRepeatsTheDeletion(deletedPath: String) async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            let isFolder = deletedPath == "Folder"
            func delete() async -> (any Error)? {
                await fixture.delete(isFolder ? folderID : reportID, baseVersion: Data((isFolder ? "folder-1" : "v1").utf8))
            }
            try fixture.refuseToStore("INSERT")
            for _ in 0 ..< 2 { #expect(await isRepeated(delete())) }
            try fixture.storeAgain()

            #expect(await isRejected(delete()))

            #expect(try await fixture.question().itemIdentifier == (isFolder ? folderID : reportID))
            #expect(fixture.server.requests(method: "DELETE").isEmpty)
        }

        @Test func aFolderIsOneQuestion() async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            #expect(await isRejected(fixture.delete()))

            #expect(await isRejected(fixture.delete(folderID, baseVersion: Data("folder-1".utf8))))

            let question = try await fixture.question()
            #expect(question.itemIdentifier == folderID && question.path == "Folder")
            #expect(await fixture.answer(question, .deleteAnyway) == .accepted)
            #expect(await fixture.delete(folderID, baseVersion: Data("folder-2".utf8)) == nil)
            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.server["Folder"] == nil)
        }

        enum Unsent: CaseIterable { case failedEdit, heldEdit, newFile }

        /// The folder would go to the server's trash without them.
        @Test(arguments: Unsent.allCases, [false, true])
        func aFolderWithSomethingNotUploadedIsAskedAboutAgain(unsent: Unsent, isChanged: Bool) async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            #expect(await isRejected(fixture.delete(folderID, baseVersion: Data("folder-1".utf8))))
            let question = try #require(try await fixture.questions().first { $0.itemIdentifier == folderID })
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(unsent == .heldEdit ? 403 : 507, "Refused") : nil }
            if unsent == .newFile {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try mine.write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
                    _ = fixture.provider.createItem(
                        basedOn: ItemTemplate("new", "New.txt", in: .init(folderID), contentType: .plainText), fields: .contents, contents: url, request: NSFileProviderRequest()
                    ) { _, _, _, error in answer(error) }
                }
                #expect(error != nil)
            } else {
                #expect(try await fixture.save(mine, basedOn: "v2") != nil)
            }
            fixture.server.answer(with: nil)
            if isChanged {
                fixture.server["Folder"]?.etag = "folder-3"
            }

            #expect(await fixture.answer(question, .deleteAnyway) == .changed)

            let second = try #require(try await fixture.questions().first { $0.itemIdentifier == folderID })
            #expect(second.situation == .folderHoldsUnsentChanges && second.revision > question.revision)
            #expect(fixture.server["Folder"] != nil)
            #expect(await fixture.answer(second, .deleteAnyway) == .accepted)
            #expect(await fixture.answer(second, .keep) == .accepted)
        }

        /// The change in it was uploaded, which also gave the folder another version.
        @Test func aFolderWhoseChangesWereUploadedIsNotSaidToHoldAny() async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            #expect(await isRejected(fixture.delete(folderID, baseVersion: Data("folder-1".utf8))))
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
            #expect(try await fixture.save(mine, basedOn: "v2") != nil)
            fixture.server.answer(with: nil)
            #expect(try await fixture.answer(fixture.question(), .deleteAnyway) == .changed)
            #expect(try await fixture.question().situation == .folderHoldsUnsentChanges)
            try await fixture.saveUntilAnswered(mine, basedOn: "v2")
            fixture.server["Folder"]?.etag = "folder-3"
            let question = try #require(try await fixture.questions().first { $0.itemIdentifier == folderID })

            #expect(await fixture.answer(question, .deleteAnyway) == .changed)

            #expect(try await fixture.questions().first { $0.itemIdentifier == folderID }?.situation == .deletedHereChangedThere)
        }

        /// A download that failed holds nothing of the user, and neither does a change elsewhere.
        @Test func onlyChangesInTheFolderAreNamed() async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            #expect(await isRejected(fixture.delete(folderID, baseVersion: Data("folder-1".utf8))))
            try await fixture.manager.database.writer.write { db in
                for (id, operation, path) in [(reportID, SyncOperationKind.fetch, path), ("elsewhere", .create, "Folder 2/New.txt")] {
                    try OpenFailureRecord(itemIdentifier: id, operation: operation.rawValue, name: "x", path: path, kind: SyncFailureKind.temporary.rawValue, date: 0).insert(db)
                }
            }

            #expect(try await fixture.answer(fixture.question(), .deleteAnyway) == .accepted)
        }

        @Test func aDeletionRefusedForAnotherReasonIsNoQuestion() async throws {
            let forbidden = try await UnknownItemFixture.recorded()
            defer { forbidden.finish() }
            forbidden.server[path]?.permissions = "RGNVW"
            #expect(await isRejected(forbidden.delete()))
            #expect(try await forbidden.questions().isEmpty)

            // Without a trash on the server, nobody can compare what this Mac uploaded into the folder.
            let undecided = try await UnknownItemFixture.recorded(offersTrash: false)
            defer { undecided.finish() }
            undecided.server["Folder"]?.etag = "folder-2"
            #expect(await isRejected(undecided.delete(folderID, baseVersion: Data("folder-1".utf8))))
            #expect(try await undecided.questions().isEmpty)
        }

        /// It came back, and then the user or the server deleted it.
        @Test func deletingTheItemThatCameBackEndsTheQuestion() async throws {
            let fixture = try await changedOnServer()
            defer { fixture.finish() }
            #expect(await isRejected(fixture.delete()))
            #expect(await fixture.delete(baseVersion: Data("v2".utf8)) == nil)
            #expect(try await fixture.questions().isEmpty)
        }
    }
}
