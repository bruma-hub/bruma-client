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
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let copyID = UnknownItemFixture.identifier(9500)
private let reportPath = "Folder/Report.txt"
private let forbidden = DAVServerMock.davError(403, "Forbidden")
private let refusedName = DAVServerMock.Reply(
    status: 400, headers: ["Content-Type": "application/xml"],
    body: Data(#"<?xml version="1.0"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>OCA\DAV\Connector\Sabre\Exception\InvalidPath</s:exception><s:message>This name is reserved.</s:message></d:error>"#.utf8)
)

private struct Offer {
    var operation = SyncOperationKind.create
    var name = "New.txt"
    var parent = folderID
    var contents: Data? = Data("contents".utf8)
    var version = "v1"
    var fields: NSFileProviderItemFields = [.contents, .filename]

    static let creation = Offer()
    static let edit = Offer(operation: .modify, name: "Report.txt", fields: [.contents])
    static let rename = Offer(operation: .modify, name: "Renamed.txt", contents: nil, fields: [.filename])

    var identifier: String { operation == .create ? "template" : reportID }

    /// macOS sends the date with what it repeats.
    var again: Offer {
        var offer = self
        offer.fields.insert(.lastUsedDate)
        return offer
    }

    func with(_ change: (inout Offer) -> Void) -> Offer {
        var offer = self
        change(&offer)
        return offer
    }
}

private extension UnknownItemFixture {
    static func withFiles(offersTrash: Bool = false) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: offersTrash)
        fixture.server["Other"] = .init(number: 44, directory: true, etag: "other-1")
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/Folder/Report.txt") }
        _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
        return fixture
    }

    /// The server refuses everything that writes.
    func refuse(with reply: DAVServerMock.Reply = forbidden) {
        server.answer { ["PUT", "MOVE", "MKCOL"].contains($0.method) ? reply : nil }
    }

    func offer(_ offer: Offer, started: @escaping (Progress) -> Void = { _ in }) async throws -> (identifier: String?, pending: NSFileProviderItemFields, error: (any Error)?) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try offer.contents?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let template = ItemTemplate(offer.identifier, offer.name, in: .init(offer.parent), contentType: .plainText)
        let contents = offer.contents == nil ? nil : url
        return await Self.waitForAnswer { answer in
            if offer.operation == .create {
                _ = provider.createItem(basedOn: template, fields: offer.fields, contents: contents, request: NSFileProviderRequest()) { item, pending, _, error in
                    answer((item?.itemIdentifier.rawValue, pending, error))
                }
            } else {
                started(provider.modifyItem(
                    template, baseVersion: .init(contentVersion: Data(offer.version.utf8), metadataVersion: Data()), changedFields: offer.fields, contents: contents,
                    request: NSFileProviderRequest()
                ) { item, pending, _, error in answer((item?.itemIdentifier.rawValue, pending, error)) })
            }
        }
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

    func answer(_ question: PendingQuestion, _ choice: QuestionChoice = .tryAgain, revision: Int? = nil) async -> (result: QuestionAnswer, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            provider.answerQuestion(withIdentifier: question.itemIdentifier, revision: revision ?? question.revision, choice: choice) { answer(($0, $1)) }
        }
    }

    /// The user allowed to upload the edit of a file that was deleted on the server, and the server had no room for it.
    static func withWaitingCopy() async throws -> UnknownItemFixture {
        let fixture = try await withFiles()
        fixture.server["Folder/Report.txt"] = nil
        #expect(try await isHeld(fixture.offer(.edit).error))
        #expect(try await fixture.answer(fixture.question(), .uploadAgain).result == .accepted)
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
        #expect(try await (fixture.offer(.edit).error as? NSFileProviderError)?.code == .insufficientQuota)
        fixture.server.answer(with: nil)
        try #require(fixture.manager.itemMetadata(ocId: reportID)?.isPendingConflictCopy == true)
        return fixture
    }

    /// Its upload got no usable answer.
    static func withUnconfirmedUpload() async throws -> UnknownItemFixture {
        let fixture = try await withWaitingCopy()
        fixture.server.answer { $0.method == "PUT" ? .init(status: 504) : nil }
        #expect(try await isHeld(fixture.offer(.edit).error))
        fixture.server.answer(with: nil)
        try #require(fixture.manager.itemMetadata(ocId: reportID)?.requiresExplicitConflictCopyRecovery == true)
        return fixture
    }

    func tryAgain() async throws -> (identifier: String?, pending: NSFileProviderItemFields, error: (any Error)?) {
        #expect(try await answer(question()).result == .accepted)
        return try await offer(.edit.again)
    }

    /// The process ends before macOS is answered: whatever comes after the upload was recorded is not written.
    func endingBeforeTheAnswer(_ offer: Offer) async throws -> UnknownItemFixture {
        try await manager.database.writer.write {
            try $0.execute(sql: "CREATE TRIGGER ended BEFORE DELETE ON openFailure BEGIN SELECT RAISE(ABORT, 'ended'); END")
        }
        #expect(try await self.offer(offer).error == nil)
        let next = try UnknownItemFixture(restarting: self)
        try await next.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER ended") }
        return next
    }

    var uploads: Int { server.requests(method: "PUT").count }
}

private func isHeld(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .cannotSynchronize
}

private func isRepeated(_ error: (any Error)?) -> Bool {
    (error as? CocoaError)?.code == .fileWriteUnknown || (error as? NSFileProviderError)?.code == .serverUnreachable
}

private final class ChangeEventProxy: SyncStatusCapturingAppProxy, @unchecked Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)

    override func reportOpenFailuresChanged(forDomainIdentifier _: String) { count.withLock { $0 += 1 } }

    /// Lets what happened before arrive.
    func drain() async throws {
        var seen = -1
        while count.withLock({ $0 }) != seen {
            seen = count.withLock { $0 }
            try await Task.sleep(for: .milliseconds(300))
        }
        count.withLock { $0 = 0 }
    }

    func isToldOfAChange() async throws -> Bool {
        for _ in 0 ..< 2400 where count.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(25)) }
        return count.withLock { $0 } > 0
    }
}

/// Changes the server refuses for good. The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Suite("Held changes")
    struct HeldEditTests {
        private static let offers = [Offer.creation, .edit, .rename]

        @Test(arguments: offers)
        fileprivate func aRefusedChangeIsAQuestion(offer: Offer) async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()

            #expect(try await isHeld(fixture.offer(offer).error))

            let question = try await fixture.question()
            #expect(question.itemIdentifier == offer.identifier)
            #expect(question.situation == .notPermitted)
            #expect(question.name == offer.name)
            #expect(question.path == "Folder/" + offer.name)
            #expect(abs(question.date.timeIntervalSinceNow) < 60)
            #expect(try fixture.manager.openFailures().failures.map(\.itemIdentifier) == [offer.identifier], "It is still not synced.")
        }

        @Test(arguments: offers, [false, true])
        fileprivate func anUnchangedOneIsAnsweredWithoutTheServer(offer: Offer, restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse(with: refusedName)
            let first = try await fixture.offer(offer).error
            let question = try await fixture.question()
            #expect(question.situation == .permanent)
            if restarts {
                fixture = try UnknownItemFixture(restarting: fixture)
            }
            fixture.server.answer(with: nil)
            let requests = fixture.server.requests.count

            let second = try await fixture.offer(offer.again).error

            #expect(fixture.server.requests.count == requests)
            #expect(isHeld(second))
            #expect(second?.localizedDescription == "This name is reserved.")
            #expect(second?.localizedDescription == first?.localizedDescription)
            #expect(try await fixture.question().revision == question.revision)
            #expect(try fixture.manager.openFailures().totalCount == 1)
        }

        private static let changes: [(Offer, Offer)] = [
            (.creation, .creation.with { $0.contents = Data("other".utf8) }), (.edit, .edit.with { $0.contents = Data("other".utf8) }),
            (.creation, .creation.with { $0.name = "Other.txt" }), (.rename, .rename.with { $0.name = "Other.txt" }),
            (.creation, .creation.with { $0.parent = NSFileProviderItemIdentifier.rootContainer.rawValue }),
            (.edit, .edit.with { $0.version = "v2" })
        ]

        @Test(arguments: changes)
        fileprivate func aChangedOneAsksTheServer(first: Offer, changed: Offer) async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(first)
            let question = try await fixture.question()
            let requests = fixture.server.requests.count

            #expect(try await isHeld(fixture.offer(changed).error))

            #expect(fixture.server.requests.count > requests)
            let next = try await fixture.question()
            #expect(next.revision > question.revision)
            #expect(await fixture.answer(next, revision: question.revision).result == .changed)

            fixture.server.answer(with: nil)
            #expect(try await isHeld(fixture.offer(changed.again).error), "The old answer allowed nothing.")
        }

        @Test func aChangeThatSucceedsEndsTheQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)
            fixture.server.answer(with: nil)

            #expect(try await fixture.offer(.creation.with { $0.contents = Data("other".utf8) }).error == nil)

            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        // MARK: - Answers

        @Test(arguments: offers, [false, true])
        fileprivate func tryingAgainSendsItOnce(offer: Offer, restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(offer)
            let answer = try await fixture.answer(fixture.question())
            #expect(answer.result == .accepted && answer.error == nil)
            if restarts {
                fixture = try UnknownItemFixture(restarting: fixture)
            }
            #expect(try await fixture.questions().count == 1, "It ends when it was carried out.")
            fixture.server.answer(with: nil)
            func writes() -> Int { fixture.server.requests.count { ["PUT", "MOVE"].contains($0.method) } }
            let before = writes()

            #expect(try await fixture.offer(offer.again).error == nil)

            #expect(writes() == before + 1)
            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 0)
            #expect(fixture.server["Folder/" + offer.name] != nil)
        }

        @Test func aPermissionCountsOnce() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)
            let question = try await fixture.question()
            #expect(await fixture.answer(question).result == .accepted)
            let uploads = fixture.uploads

            #expect(try await isHeld(fixture.offer(.creation.again).error))
            #expect(fixture.uploads == uploads + 1)
            #expect(try await isHeld(fixture.offer(.creation.again).error))

            #expect(fixture.uploads == uploads + 1)
            #expect(try await fixture.question().revision > question.revision)
        }

        /// macOS repeats it by itself then, so nothing is left to decide.
        @Test func aPassingFailureAfterTheAnswerIsNoQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)
            #expect(try await fixture.answer(fixture.question()).result == .accepted)
            fixture.server.answer { _ in .offline }

            #expect(try await isRepeated(fixture.offer(.creation.again).error))
            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 1)

            fixture.server.answer(with: nil)
            #expect(try await fixture.offer(.creation.again).error == nil)
        }

        @Test func anImpossibleAnswerIsRefused() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)

            let answer = try await fixture.answer(fixture.question(), .cancel)

            #expect(answer.result == .failed)
            #expect(answer.error != nil)
            #expect(try await fixture.questions().count == 1)
        }

        @Test func anAnswerWithoutAQuestionDoesNothing() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)
            let question = try await fixture.question()
            fixture.server.answer(with: nil)
            _ = try await fixture.offer(.creation.with { $0.contents = Data("other".utf8) })

            #expect(await fixture.answer(question).result == .changed)
        }

        // MARK: - Storage

        @Test(arguments: offers)
        fileprivate func aQuestionThatCannotBeStoredHoldsNothing(offer: Offer) async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON pendingDecision BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
            fixture.refuse()

            #expect(try await isRepeated(fixture.offer(offer).error))
            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.temporary])

            try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER refuse") }
            #expect(try await isHeld(fixture.offer(offer).error))
            #expect(try await fixture.questions().count == 1)
        }

        /// A question without its failure would let the app say that everything is synced.
        @Test func aQuestionIsNeverStoredWithoutItsFailure() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON openFailure BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
            fixture.refuse()

            #expect(try await isRepeated(fixture.offer(.creation).error))
            #expect(try await fixture.questions().isEmpty)
        }

        /// Otherwise a second attempt could follow the first one.
        @Test func aPermissionThatCannotBeUsedUpAllowsNothing() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)
            #expect(try await fixture.answer(fixture.question()).result == .accepted)
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON pendingDecision BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
            let requests = fixture.server.requests.count

            #expect(try await isRepeated(fixture.offer(.creation.again).error))

            #expect(fixture.server.requests.count == requests)
        }

        @Test func withoutADatabaseTheQuestionsAreUnknown() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.provider.dbManager = nil
            let actions: PendingActions? = await UnknownItemFixture.waitForAnswer { answer in fixture.provider.getPendingActions { answer($0) } }
            #expect(actions == nil)
            let answer: QuestionAnswer = await UnknownItemFixture.waitForAnswer { answer in
                fixture.provider.answerQuestion(withIdentifier: "template", revision: 1, choice: .tryAgain) { result, _ in answer(result) }
            }
            #expect(answer == .failed)
        }

        /// The questions name files.
        @Test(arguments: [false, true])
        func aRemovedAccountLeavesNoQuestions(isSignedOut: Bool) async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)

            if isSignedOut {
                try FilesDatabaseManager.eraseFailures(at: #require(fixture.manager.databaseURL))
            } else {
                #expect(fixture.provider.failureLog.erase(databaseAt: nil))
                #expect(try await isRepeated(fixture.offer(.creation.with { $0.name = "Late.txt" }).error))
            }

            let count = try await fixture.manager.database.writer.read { try PendingDecisionRecord.fetchCount($0) }
            #expect(count == 0)
        }

        // MARK: - The end

        @Test func aDeletedItemLeavesNoQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.edit)
            fixture.server.answer(with: nil)

            #expect(await fixture.delete(reportID) == nil)

            #expect(try await fixture.questions().isEmpty)
        }

        /// macOS does not tell that a new item is gone.
        @Test func aNewItemDeletedHereLeavesNoQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)
            await fixture.provider.forgetItemsDeletedHere()
            #expect(try await fixture.questions().count == 1)

            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }
            await fixture.provider.forgetItemsDeletedHere()

            #expect(try await fixture.questions().isEmpty)
        }

        @Test func aNewItemInTheTrashLeavesNoQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.creation)

            let error = try await fixture.offer(.creation.with { $0.parent = NSFileProviderItemIdentifier.trashContainer.rawValue }).error

            #expect((error as? NSFileProviderError)?.code == .excludedFromSync)
            #expect(try await fixture.questions().isEmpty)
        }

        /// The server lost the file, and the user puts the refused edit in the Trash.
        @Test func aDiscardedEditLeavesNoQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles(offersTrash: true)
            defer { fixture.finish() }
            fixture.refuse()
            _ = try await fixture.offer(.edit)
            fixture.server.answer(with: nil)
            fixture.server.setListsTrash()
            fixture.server["Folder/Report.txt"] = nil
            fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/.Trash/Report.txt") }

            let error = try await fixture.offer(.edit.with {
                $0.parent = NSFileProviderItemIdentifier.trashContainer.rawValue
                $0.fields = [.contents, .parentItemIdentifier]
            }).error

            #expect((error as? NSFileProviderError)?.code == .excludedFromSync)
            #expect(try await fixture.questions().isEmpty)
        }

        @Test func anItemHasOneQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            for offer in [Offer.edit, .rename, .edit.with { $0.contents = Data("other".utf8) }] {
                _ = try await fixture.offer(offer)
            }
            #expect(try await fixture.questions().count == 1)
        }

        /// macOS sends the edit again with the next thing that brings contents.
        @Test(arguments: [false, true])
        func aCallWithoutContentsLeavesTheQuestionAboutAnEdit(isAnswered: Bool) async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse()
            #expect(try await isHeld(fixture.offer(.edit).error))
            let question = try await fixture.question()
            if isAnswered {
                #expect(await fixture.answer(question).result == .accepted)
            }
            fixture.server.answer(with: nil)
            let requests = fixture.server.requests.count

            for _ in 0 ..< 2 { #expect(try await isHeld(fixture.offer(.rename).error)) }

            #expect(fixture.server.requests.count == requests)
            #expect(try await fixture.question().revision == question.revision)
            #expect(try await isHeld(fixture.offer(.edit.again).error) == !isAnswered)
            #expect((fixture.server[reportPath]?.contents == Offer.edit.contents) == isAnswered)
        }

        /// The user puts the file with the edit in the Trash, and macOS does not send the edit.
        @Test func trashingWithoutContentsEndsTheQuestionOnlyWhenItSucceeds() async throws {
            let fixture = try await UnknownItemFixture.withFiles(offersTrash: true)
            defer { fixture.finish() }
            fixture.server.setListsTrash()
            fixture.refuse()
            #expect(try await isHeld(fixture.offer(.edit).error))
            let question = try await fixture.question()
            fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/.Trash/Report.txt") }
            let trashing = Offer.rename.with {
                $0.name = "Report.txt"
                $0.parent = NSFileProviderItemIdentifier.trashContainer.rawValue
                $0.fields = [.parentItemIdentifier]
            }
            fixture.server.answer { $0.method == "DELETE" ? .offline : nil }

            #expect(try await isRepeated(fixture.offer(trashing).error))
            #expect(try await fixture.question().revision == question.revision)

            fixture.server.answer(with: nil)
            #expect(try await fixture.offer(trashing).error == nil)
            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.server[reportPath] == nil)
        }

        // MARK: - No questions

        @Test func whatWaitsOrOnlyReadsIsNoQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles()
            defer { fixture.finish() }
            fixture.refuse(with: DAVServerMock.davError(507, "InsufficientStorage"))
            #expect(try await fixture.offer(.creation).error != nil)
            fixture.server.answer { _ in forbidden }
            #expect(await isHeld(fixture.fetch().error))
            #expect(await fixture.delete() != nil)
            #expect(try fixture.manager.openFailures().totalCount == 3)
            #expect(try await fixture.questions().isEmpty)
        }

        @Test func anEditInTheTrashIsNoQuestion() async throws {
            let fixture = try await UnknownItemFixture.withFiles(offersTrash: true)
            defer { fixture.finish() }
            fixture.server.setListsTrash()
            var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            row.serverUrl = fixture.server.account.trashUrl
            row.trashbinFileName = "Report.txt"
            fixture.manager.addItemMetadata(row)
            fixture.provider.locateItem = { _ in URL(filePath: "/CloudStorage/Test/.Trash/Report.txt") }

            #expect(try await isHeld(fixture.offer(.edit.with { $0.parent = NSFileProviderItemIdentifier.trashContainer.rawValue }).error))

            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.inTrash])
            #expect(try await fixture.questions().isEmpty)
        }

        @Test func theAppIsToldOfQuestions() async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            let app = ChangeEventProxy()
            fixture.provider.app = app
            let question = try await fixture.question()
            try await app.drain()
            #expect(await fixture.answer(question, .cancel).result == .accepted)
            #expect(try await app.isToldOfAChange())
        }

        // MARK: - An upload nobody confirmed

        @Test func anUnconfirmedUploadIsAQuestionOfItsOwn() async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            #expect(try await fixture.question().situation == .unconfirmedUpload)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.unconfirmedUpload])
            let requests = fixture.server.requests.count

            #expect(try await isHeld(fixture.offer(.edit.again).error))
            #expect(fixture.server.requests.count == requests)
        }

        @Test(arguments: [false, true])
        func anUploadTheServerHasIsCompleted(restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            fixture.server["Folder/Report.txt"] = .init(number: 9500, etag: "copy", contents: Offer.edit.contents!)
            if restarts {
                fixture = try UnknownItemFixture(restarting: fixture)
            }
            let uploads = fixture.uploads

            let answer = try await fixture.tryAgain()

            #expect(answer.error == nil)
            #expect(answer.identifier == copyID)
            #expect(fixture.uploads == uploads)
            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        @Test func anUploadTheServerLacksIsSentOnce() async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            // Another file, of the same size.
            fixture.server["Folder/Other.txt"] = .init(number: 43, etag: "o", contents: Data("CONTENTS".utf8))
            let uploads = fixture.uploads

            #expect(try await fixture.tryAgain().error == nil)

            #expect(fixture.uploads == uploads + 1)
            #expect(fixture.server.requests(method: "PUT").last?.headers["If-None-Match"] == "*")
            #expect(fixture.server["Folder/Report.txt"]?.contents == Offer.edit.contents)
            #expect(try await fixture.questions().isEmpty)
        }

        enum Doubt: CaseIterable { case serverDoesNotAnswer, otherContentsInPlace, renamed, unreadable, anotherFolder }

        @Test(arguments: Doubt.allCases)
        func anUploadThatStaysUnknownIsNotSent(doubt: Doubt) async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            let contents = Offer.edit.contents!
            switch doubt {
                case .serverDoesNotAnswer: fixture.server.answer { _ in .offline }
                case .otherContentsInPlace: fixture.server["Folder/Report.txt"] = .init(number: 9500, etag: "copy", contents: Data("edited since".utf8))
                case .renamed: fixture.server["Folder/Renamed.txt"] = .init(number: 9500, etag: "copy", contents: contents)
                case .unreadable:
                    fixture.server["Folder/Renamed.txt"] = .init(number: 9500, etag: "copy", contents: contents)
                    fixture.server.answer { $0.method == "GET" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
                case .anotherFolder: fixture.server["Folder"]?.number = 77
            }
            let question = try await fixture.question()
            let uploads = fixture.uploads

            #expect(try await isHeld(fixture.tryAgain().error))

            #expect(fixture.uploads == uploads)
            let next = try await fixture.question()
            #expect(next.situation == .unconfirmedUpload)
            #expect(next.revision == question.revision)
            #expect(next.date > question.date)
            let requests = fixture.server.requests.count
            #expect(try await isHeld(fixture.offer(.edit.again).error))
            #expect(fixture.server.requests.count == requests, "The permission counted once.")
        }

        /// The server named the copy but not its version.
        @Test(arguments: [false, true])
        func aNamedUploadIsLookedForInTheWholeAccount(isMoved: Bool) async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            _ = try #require(fixture.manager.uploads.recordUploadFailure(row, errorDescription: "", staleLockToken: nil, recovery: .conflictCopyVerification(digest: nil, ocId: copyID)))
            if isMoved {
                fixture.server["Other/Moved.txt"] = .init(number: 9500, etag: "copy", contents: Offer.edit.contents!)
            }
            let uploads = fixture.uploads

            #expect(try await isHeld(fixture.tryAgain().error) == isMoved)

            #expect(fixture.uploads == uploads + (isMoved ? 0 : 1))
        }

        /// With and without a question.
        @Test(arguments: [true, false])
        func aRecordedUploadIsNotSentAgainAfterARestart(hasQuestion: Bool) async throws {
            var fixture = try await hasQuestion ? UnknownItemFixture.withUnconfirmedUpload() : .withWaitingCopy()
            defer { fixture.finish() }
            if hasQuestion {
                #expect(try await fixture.answer(fixture.question()).result == .accepted)
            }
            fixture = try await fixture.endingBeforeTheAnswer(.edit.again)
            let ocId = try #require(fixture.server["Folder/Report.txt"]).ocId
            let uploads = fixture.uploads

            let answer = try await fixture.offer(.edit.again)

            #expect(answer.error == nil)
            #expect(answer.identifier == ocId)
            #expect(answer.pending.isEmpty)
            #expect(fixture.uploads == uploads)
            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        // MARK: - What became of a recorded upload

        /// The upload arrived, and the process ended before macOS was answered.
        private static func withLostAnswer() async throws -> UnknownItemFixture {
            try await UnknownItemFixture.withWaitingCopy().endingBeforeTheAnswer(.edit.again)
        }

        /// - Parameter listsChecksum: Otherwise only its contents tell.
        @Test(arguments: [true, false])
        func anUploadWithAnotherVersionButTheSameContentsIsTheEdit(listsChecksum: Bool) async throws {
            let fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            let uploads = fixture.uploads
            fixture.server[reportPath]?.etag = "renamed-or-locked"
            if !listsChecksum {
                fixture.server[reportPath]?.checksum = nil
            }

            let answer = try await fixture.offer(.edit.again)

            #expect(answer.error == nil && answer.identifier == fixture.server[reportPath]?.ocId)
            #expect(fixture.uploads == uploads)
        }

        /// One request looks for the former item and one for the uploaded file. Nothing is downloaded, also if the server lists no checksum.
        @Test func anUnchangedUploadIsNotDownloaded() async throws {
            let fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            fixture.server[reportPath]?.checksum = nil
            let downloads = fixture.server.requests(method: "GET").count
            let reads = fixture.server.requests(method: "PROPFIND").count

            #expect(try await fixture.offer(.edit.again).error == nil)

            #expect(fixture.server.requests(method: "GET").count == downloads)
            #expect(fixture.server.requests(method: "PROPFIND").count == reads + 2)
        }

        /// - Parameter isListed: Whether a search for changes found it before macOS repeated the edit.
        @Test(arguments: [false, true], [false, true])
        func anEditWhoseUploadWasReplacedIsKept(isListed: Bool, isAnotherFile: Bool) async throws {
            var fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            let other = Data("saved by a colleague".utf8)
            if isAnotherFile {
                fixture.server[reportPath] = .init(number: 77, etag: "other-1", contents: other)
            } else {
                fixture.server[reportPath]?.etag = "other-1"
                fixture.server[reportPath]?.contents = other
                fixture.server[reportPath]?.checksum = nil
            }
            fixture.server["Folder"]?.etag = "folder-2"
            if isListed {
                try await fixture.recordItems()
            }

            fixture = try await fixture.endingBeforeTheAnswer(.edit.again)
            let uploads = fixture.uploads
            let answer = try await fixture.offer(.edit.again)

            #expect(answer.error == nil)
            #expect(fixture.uploads == uploads, "The second attempt was recorded too.")
            #expect(fixture.server[reportPath]?.contents == other)
            let copy = try #require(fixture.server["Folder/Report (conflicted copy).txt"])
            #expect(copy.contents == Offer.edit.contents && answer.identifier == copy.ocId)
            let question = try await fixture.question()
            #expect(question.situation == .changedOnBothSides && question.keptCopy?.itemIdentifier == copy.ocId)
        }

        /// Somebody saves through a temporary file, so the file in place of the upload is gone before it is recorded here.
        @Test func aReplacementThatIsGoneAgainIsNotTakenForTheEdit() async throws {
            let fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            fixture.server[reportPath] = .init(number: 77, etag: "other-1", contents: Data("saved by a colleague".utf8))
            fixture.server.run { [server = fixture.server] in
                if $0.method == "SEARCH", String(decoding: $0.body, as: UTF8.self).contains(">77<") { server[reportPath] = nil }
            }

            let answer = try await fixture.offer(.edit.again)

            #expect(fixture.server[reportPath] == nil)
            #expect(isRepeated(answer.error))
            #expect(try await isHeld(fixture.offer(.edit.again).error), "Now the upload was deleted.")
        }

        /// The server refuses every download of the other contents.
        @Test func anEditWhoseUploadCannotBeReadIsKept() async throws {
            let fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            fixture.server[reportPath]?.etag = "other-1"
            fixture.server[reportPath]?.contents = Data("saved by a colleague".utf8)
            fixture.server[reportPath]?.checksum = nil
            fixture.server.answer { $0.method == "GET" && $0.path.hasSuffix("/Report.txt") ? forbidden : nil }

            #expect(try await fixture.offer(.edit.again).error == nil)

            #expect(fixture.server["Folder/Report (conflicted copy).txt"]?.contents == Offer.edit.contents)
            #expect(fixture.server[reportPath]?.contents == Data("saved by a colleague".utf8))
        }

        /// Between the upload of the copy and the answer to macOS.
        @Test func aCopySomebodySavedOverIsNotTheEdit() async throws {
            let fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            let copyPath = "Folder/Report (conflicted copy).txt"
            fixture.server[reportPath] = .init(number: 77, etag: "other-1", contents: Data("saved by a colleague".utf8))
            fixture.server.run { [server = fixture.server] _ in
                guard let copy = server[copyPath], copy.etag != "saved-over" else { return }
                server[copyPath]?.etag = "saved-over"
                server[copyPath]?.contents = Data("also saved".utf8)
                server[copyPath]?.checksum = nil
            }

            #expect(try await isRepeated(fixture.offer(.edit.again).error))
            #expect(try await fixture.offer(.edit.again).error == nil)

            #expect(fixture.server[copyPath]?.contents == Data("also saved".utf8))
            #expect(fixture.server["Folder/Report (conflicted copy 2).txt"]?.contents == Offer.edit.contents)
            #expect(fixture.server.files(in: "Folder").count == 3)
            #expect(try await fixture.questions().count == 2)
        }

        /// The user deleted it here meanwhile, so it stays in the Trash of this Mac.
        @Test(arguments: [true, false])
        func aDiscardedEditWhoseUploadIsGoneIsNotUploaded(isReplaced: Bool) async throws {
            let fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            fixture.server[reportPath] = isReplaced ? .init(number: 77, etag: "other-1", contents: Data("saved by a colleague".utf8)) : nil
            let uploads = fixture.uploads

            let answer = try await fixture.offer(.edit.again.with { $0.parent = NSFileProviderItemIdentifier.trashContainer.rawValue })

            #expect((answer.error as? NSFileProviderError)?.code == .excludedFromSync)
            #expect(fixture.uploads == uploads)
            #expect(try await fixture.questions().isEmpty)
        }

        @Test(arguments: [(false, false), (false, true), (true, false)])
        func anEditWhoseUploadWasDeletedIsHeld(isFolder: Bool, isListed: Bool) async throws {
            let fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            fixture.server[reportPath] = nil
            if isFolder {
                fixture.server["Folder"] = nil
            } else if isListed {
                fixture.server["Folder"]?.etag = "folder-2"
                try await fixture.recordItems()
            }
            let uploads = fixture.uploads

            #expect(try await isHeld(fixture.offer(.edit.again).error))

            #expect(fixture.uploads == uploads)
            let question = try await fixture.question()
            #expect(question.situation == (isFolder ? .folderDeletedThere : .fileDeletedThere))
            #expect(try await isHeld(fixture.offer(.edit.again).error))
            #expect(try await fixture.question().revision == question.revision)

            #expect(await fixture.answer(question, .uploadAgain).result == .accepted)
            let answer = try await fixture.offer(.edit.again)
            #expect(fixture.server[reportPath]?.contents == Offer.edit.contents)
            #expect(answer.error == nil && answer.identifier == fixture.server[reportPath]?.ocId)
            #expect(fixture.uploads == uploads + 1)
            #expect(try await fixture.questions().isEmpty)
        }

        @Test func anUploadNobodyCanLookForIsRepeated() async throws {
            let fixture = try await Self.withLostAnswer()
            defer { fixture.finish() }
            let uploads = fixture.uploads
            fixture.server.answer { $0.method == "PROPFIND" && $0.path.hasSuffix("Report.txt") ? .init(status: 503) : nil }

            #expect(try await isRepeated(fixture.offer(.edit.again).error))
            #expect(fixture.uploads == uploads)

            fixture.server.answer(with: nil)
            #expect(try await fixture.offer(.edit.again).error == nil)
            #expect(fixture.uploads == uploads)
        }

        @Test func aNewNameOfARecordedUploadStaysPending() async throws {
            var fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            #expect(try await fixture.answer(fixture.question()).result == .accepted)
            fixture = try await fixture.endingBeforeTheAnswer(.edit.again)
            let uploads = fixture.uploads

            let answer = try await fixture.offer(.edit.with {
                $0.name = "Renamed.txt"
                $0.fields = [.contents, .filename]
            })

            #expect(answer.error == nil)
            #expect(answer.pending == .filename)
            #expect(fixture.uploads == uploads)
        }

        /// It is another edit, so the server does not have it.
        @Test func aNewerEditOfARecordedUploadIsNotTakenForIt() async throws {
            var fixture = try await UnknownItemFixture.withWaitingCopy()
            defer { fixture.finish() }
            fixture = try await fixture.endingBeforeTheAnswer(.edit)

            let answer = try await fixture.offer(.edit.with { $0.contents = Data("newer".utf8) })

            #expect(answer.error != nil || answer.identifier != fixture.server["Folder/Report.txt"]?.ocId)
            #expect(fixture.server["Folder/Report.txt"]?.contents == Offer.edit.contents)
        }

        /// The process ends while the server has the request.
        @Test(arguments: [false, true])
        func anInterruptedSecondUploadNeedsANewAnswer(arrives: Bool) async throws {
            var fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            #expect(try await fixture.answer(fixture.question()).result == .accepted)
            fixture.server.answer { $0.method == "PUT" ? .unanswered : nil }
            let uploads = fixture.uploads
            let edit = Task { [fixture] in try await fixture.offer(.edit.again) }
            for _ in 0 ..< 6000 where fixture.uploads == uploads { try await Task.sleep(for: .milliseconds(10)) }
            try #require(fixture.uploads == uploads + 1)
            let interrupted = fixture
            fixture = try UnknownItemFixture(restarting: fixture)
            fixture.server.answer(with: nil)

            #expect(try await isHeld(fixture.offer(.edit.again).error))
            #expect(fixture.uploads == uploads + 1)
            #expect(try await fixture.question().situation == .unconfirmedUpload)

            if arrives {
                fixture.server["Folder/Report.txt"] = .init(number: 9500, etag: "copy", contents: Offer.edit.contents!)
            }
            // The call that hangs would have ended with its process.
            interrupted.manager.transfers.endItemModification(ocId: reportID)
            let answer = try await fixture.tryAgain()
            #expect(answer.error == nil, "One answer is enough.")
            #expect(answer.identifier == fixture.server["Folder/Report.txt"]?.ocId)
            #expect(fixture.uploads == uploads + (arrives ? 1 : 2))
            #expect(try await fixture.questions().isEmpty)
            edit.cancel()
        }

        enum Interruption: CaseIterable { case busy, cancelled }

        /// Nothing was found out and nothing sent.
        @Test(arguments: Interruption.allCases)
        func aLookThatDoesNotEndKeepsThePermission(interruption: Interruption) async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            #expect(try await fixture.answer(fixture.question()).result == .accepted)
            let uploads = fixture.uploads

            switch interruption {
                case .busy:
                    try #require(fixture.manager.transfers.beginItemModification(ocId: reportID))
                    #expect(try await isRepeated(fixture.offer(.edit.again).error))
                    fixture.manager.transfers.endItemModification(ocId: reportID)
                case .cancelled:
                    let progress = OSAllocatedUnfairLock<Progress?>(initialState: nil)
                    fixture.server.run { request in
                        if request.method == "PROPFIND" { progress.withLock { $0 }?.cancel() }
                    }
                    let error = try await fixture.offer(.edit.again) { offered in progress.withLock { $0 = offered } }.error
                    #expect((error as? CocoaError)?.code == .userCancelled)
                    fixture.server.run(beforeAnswer: nil)
            }
            #expect(fixture.uploads == uploads)
            #expect(try await fixture.questions().count == 1)

            #expect(try await fixture.offer(.edit.again).error == nil, "macOS repeats it, and the answer still counts.")
            #expect(fixture.uploads == uploads + 1)
        }

        @Test func aPermissionToLookThatCannotBeUsedUpSendsNothing() async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            #expect(try await fixture.answer(fixture.question()).result == .accepted)
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER refuse BEFORE UPDATE ON pendingDecision BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
            let uploads = fixture.uploads

            #expect(try await isRepeated(fixture.offer(.edit.again).error))

            #expect(fixture.uploads == uploads)
        }

        /// The server was still assembling it when the engine looked.
        @Test(arguments: [true, false])
        func anUploadThatArrivesAfterTheLookIsNotSentTwice(isSame: Bool) async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            let contents = isSame ? Offer.edit.contents! : Data("somebody else".utf8)
            fixture.server.run { [server = fixture.server] request in
                if request.method == "PUT", server["Folder/Report.txt"] == nil {
                    server["Folder/Report.txt"] = .init(number: 9500, etag: "copy", contents: contents)
                }
            }

            var answer = try await fixture.tryAgain()
            for _ in 0 ..< 4 where answer.error != nil {
                #expect(isRepeated(answer.error))
                try await fixture.recordItems()
                answer = try await fixture.offer(.edit)
            }

            #expect(answer.error == nil)
            #expect(fixture.server["Folder/Report.txt"]?.contents == contents)
            let copies = ["Folder/Report.txt", "Folder/Report (conflicted copy).txt"].compactMap { fixture.server[$0]?.contents }
            #expect(copies == (isSame ? [contents] : [contents, Offer.edit.contents!]))
        }

        enum FailedComparison: CaseIterable { case refused, unlisted, cancelled }

        /// The same, but the file cannot be compared at first.
        @Test(arguments: FailedComparison.allCases)
        func anUploadThatCannotBeComparedIsNotSentUnderAnotherName(failure: FailedComparison) async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            let path = "Folder/Report.txt"
            let progress = OSAllocatedUnfairLock<Progress?>(initialState: nil)
            let hasFailed = OSAllocatedUnfairLock(initialState: false)
            let hasArrived = OSAllocatedUnfairLock(initialState: false)
            fixture.server.run { [server = fixture.server] request in
                if request.method == "PUT", server[path] == nil {
                    server[path] = .init(number: 9500, etag: "copy", contents: Offer.edit.contents!)
                    hasArrived.withLock { $0 = true }
                }
                if failure == .cancelled, request.method == "GET", request.path.hasSuffix(path), !hasFailed.withLock({ $0 }) {
                    hasFailed.withLock { $0 = true }
                    progress.withLock { $0 }?.cancel()
                }
            }
            fixture.server.answer { request in
                let isRequest = request.method == (failure == .unlisted ? "PROPFIND" : "GET") && request.path.hasSuffix(path)
                guard failure != .cancelled, isRequest, hasArrived.withLock({ $0 }), !hasFailed.withLock({ $0 }) else { return nil }
                hasFailed.withLock { $0 = true }
                return DAVServerMock.davError(503, "ServiceUnavailable")
            }

            #expect(try await fixture.answer(fixture.question()).result == .accepted)
            var answer = try await fixture.offer(.edit.again) { offered in progress.withLock { $0 = offered } }
            #expect(hasFailed.withLock { $0 })
            #expect(answer.error != nil && !isHeld(answer.error))
            for _ in 0 ..< 4 where answer.error != nil {
                try await fixture.recordItems()
                answer = try await fixture.offer(.edit)
            }

            #expect(answer.error == nil)
            #expect(answer.identifier == copyID)
            #expect(fixture.server["Folder/Report (conflicted copy).txt"] == nil)
        }

        /// Somebody edits the copy between its discovery and the next attempt.
        @Test func aCopyThatChangesBeforeItIsConfirmedKeepsBothVersions() async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            fixture.server.run { [server = fixture.server] request in
                if request.method == "PUT", server["Folder/Report.txt"] == nil {
                    server["Folder/Report.txt"] = .init(number: 9500, etag: "copy", contents: Offer.edit.contents!)
                }
            }
            #expect(try await isRepeated(fixture.tryAgain().error))
            let theirs = Data("somebody else".utf8)
            fixture.server["Folder/Report.txt"] = .init(number: 9500, etag: "copy-2", contents: theirs)

            var answer = try await fixture.offer(.edit)
            for _ in 0 ..< 4 where answer.error != nil {
                #expect(isRepeated(answer.error))
                try await fixture.recordItems()
                answer = try await fixture.offer(.edit)
            }

            #expect(answer.error == nil)
            #expect(fixture.server["Folder/Report.txt"]?.contents == theirs)
            #expect(fixture.server["Folder/Report (conflicted copy).txt"]?.contents == Offer.edit.contents)
        }

        /// The permission was for the earlier contents.
        @Test func aNewerEditOfAnUnconfirmedUploadIsNotSent() async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            let question = try await fixture.question()
            #expect(await fixture.answer(question).result == .accepted)
            let uploads = fixture.uploads

            #expect(try await isHeld(fixture.offer(.edit.with { $0.contents = Data("newer".utf8) }).error))

            #expect(fixture.uploads == uploads)
            #expect(try await fixture.question().revision > question.revision)
        }

        /// The server has neither the edit nor an answer that says so, so the app must not call it synced.
        @Test func aCancelledQuestionLeavesTheFailure() async throws {
            let fixture = try await UnknownItemFixture.withUnconfirmedUpload()
            defer { fixture.finish() }
            let question = try await fixture.question()
            let requests = fixture.server.requests.count

            #expect(await fixture.answer(question, .cancel).result == .accepted)

            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.server.requests.count == requests)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == [.unconfirmedUpload])
            #expect(try fixture.manager.uploads.workingSetPendingUploads()?.map(\.ocId) == [reportID])

            #expect(try await isHeld(fixture.offer(.edit.again).error))
            #expect(try await fixture.question().revision > question.revision, "Offered again, it is listed again.")
        }
    }
}
