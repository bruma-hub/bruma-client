//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import os
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let otherID = UnknownItemFixture.identifier(45)
private let trash = NSFileProviderItemIdentifier.trashContainer.rawValue
private let mine = Data("edited here".utf8)

/// A change as macOS offers it.
private struct Change: CustomTestStringConvertible {
    var id = reportID
    var name = "Report.txt"
    var parent = folderID
    var contents: Data? = mine
    var version = "v1"
    var fields: NSFileProviderItemFields = [.contents]
    /// Offered as a new item.
    var creation: NSFileProviderCreateItemOptions?
    var contentType = UTType.plainText
    /// macOS always says it. With it, the next attempt of the same contents uses the same folder of chunks.
    var modifiedAt: Date?

    static let edit = Change()
    static let newFile = Change(id: "new", name: "New.txt", creation: [])

    var testDescription: String { creation == nil ? "edit" : "new file" }
    var path: String { "Folder/" + name }

    func with(_ change: (inout Change) -> Void) -> Change {
        var copy = self
        change(&copy)
        return copy
    }

    var renamed: Change { with { $0.name = "Renamed.txt"; $0.fields.insert(.filename) } }
    var moved: Change { with { $0.parent = otherID; $0.fields.insert(.parentItemIdentifier) } }
    var trashed: Change { with { $0.parent = trash; $0.fields.insert(.parentItemIdentifier) } }
    var editedAgain: Change { with { $0.contents = Data("edited once more".utf8) } }
    var withoutContents: Change { with { $0.contents = nil; $0.fields = .lastUsedDate } }
}

private typealias Answered = (item: String?, name: String?, parent: String?, pending: NSFileProviderItemFields, error: (any Error)?)

private extension UnknownItemFixture {
    /// `Folder/Report.txt` is here, and `Folder` and `Other` are.
    static func withReport(chunkSize: Int? = nil) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: true, chunkSize: chunkSize)
        fixture.server.setListsTrash()
        fixture.server["Other"] = .init(number: 45, directory: true, etag: "other-1")
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: folderID, downloaded: nil, visitedDirectory: true), (ocId: reportID, downloaded: true, visitedDirectory: nil)])
        fixture.show(inTrash: false)
        _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
        // A call that ends must not count as one that waits for a silent server, also on a busy Mac.
        fixture.provider.cancelPatience = .seconds(60)
        return fixture
    }

    func show(inTrash: Bool) {
        provider.locateItem = { URL(filePath: "/CloudStorage/Test/\(inTrash ? ".Trash/" : "")\($0.rawValue)") }
    }

    func restarted() throws -> UnknownItemFixture {
        let next = try UnknownItemFixture(restarting: self)
        next.show(inTrash: false)
        next.provider.cancelPatience = provider.cancelPatience
        return next
    }

    func offer(_ change: Change) async throws -> Answered {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try change.contents?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let template = ItemTemplate(change.id, change.name, in: .init(change.parent), contentType: change.contentType, modifiedAt: change.modifiedAt)
        let contents = change.contents == nil ? nil : url
        return await Self.waitForAnswer { answer in
            let completion: @Sendable (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void = { item, pending, _, error in
                answer((item?.itemIdentifier.rawValue, item?.filename, item?.parentItemIdentifier.rawValue, pending, error))
            }
            if let options = change.creation {
                _ = provider.createItem(basedOn: template, fields: change.fields, contents: contents, options: options, request: NSFileProviderRequest(), completionHandler: completion)
            } else {
                _ = provider.modifyItem(
                    template, baseVersion: .init(contentVersion: Data(change.version.utf8), metadataVersion: Data()), changedFields: change.fields, contents: contents,
                    request: NSFileProviderRequest(), completionHandler: completion
                )
            }
        }
    }

    func actions() async throws -> PendingActions {
        let actions: PendingActions? = await Self.waitForAnswer { answer in provider.getPendingActions { answer($0) } }
        return try #require(actions)
    }

    func onlyHere() async throws -> [String] { try await actions().cancelledUploads.map(\.name) }

    func cancel(_ id: String, _ operation: SyncOperationKind = .modify) async -> (result: OperationCancellation, error: (any Error)?) {
        await Self.waitForAnswer { answer in provider.cancelOperation(withIdentifier: id, operation: operation) { answer(($0, $1)) } }
    }

    /// Fails instead of waiting without end.
    func cancelInTime(_ id: String, _ operation: SyncOperationKind = .modify) async throws -> OperationCancellation? {
        let results = AsyncStream<OperationCancellation>.makeStream()
        provider.cancelOperation(withIdentifier: id, operation: operation) { result, _ in results.continuation.yield(result) }
        return try await nextTestValue(from: results.stream)
    }

    /// The server holds the requests with this method until `end`, which carries them out. One at a time.
    func silence(_ method: String) -> (asked: AsyncStream<Void>, end: @Sendable () -> Void) {
        let asked = AsyncStream<Void>.makeStream()
        let ended = AsyncStream<Void>.makeStream()
        server.run { request in
            guard request.method == method else { return }
            asked.continuation.yield()
            for await _ in ended.stream {}
        }
        return (asked.stream, { ended.continuation.finish() })
    }

    /// The server does not answer, macOS offers the change, and the user cancels it.
    func offerOfflineAndCancel(_ change: Change) async throws {
        server.answer { _ in .offline }
        #expect(try await offer(change).error != nil)
        #expect(await cancel(change.id).result == .cancelled)
        server.answer(with: nil)
        server.forgetRequests()
    }

    func upload(_ id: String, revision: Int? = nil) async throws -> QuestionAnswer {
        let known = try await actions().cancelledUploads.first { $0.itemIdentifier == id }?.revision
        return await Self.waitForAnswer { answer in
            provider.answerQuestion(withIdentifier: id, revision: revision ?? known ?? 0, choice: .upload) { result, _ in answer(result) }
        }
    }

    /// Cancels as soon as the server gets a request with this method, before it answers, and answers only after the user pressed cancel.
    func offer(_ change: Change, cancelledAt method: String, path: String = "/", onDeletion: (@Sendable () -> Void)? = nil) async throws -> (answer: Answered, cancellation: OperationCancellation) {
        let results = AsyncStream<OperationCancellation>.makeStream()
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        let provider = provider
        server.run { request in
            if request.method == "DELETE" { onDeletion?() }
            guard request.method == method, request.path.contains(path), !isCancelled.withLock({ isCancelled in
                defer { isCancelled = true }
                return isCancelled
            }) else { return }
            Task { results.continuation.yield(await self.cancel(change.id).result) }
            // The mark is stored before anything is stopped.
            while (try? self.count("SELECT count(*) FROM pendingDecision WHERE state >= 3")) == 0, provider.runningOperations.isRunning(change.id) {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let answer = try await offer(change)
        server.run(beforeAnswer: nil)
        return try await (answer, #require(nextTestValue(from: results.stream)))
    }

    func count(_ sql: String) throws -> Int { try manager.database.writer.read { try Int.fetchOne($0, sql: sql) ?? 0 } }

    /// As if every mark and failure were an hour older.
    func passAnHour() async throws {
        try await manager.database.writer.write { db in
            try db.execute(sql: "UPDATE pendingDecision SET date = date - 3600")
            try db.execute(sql: "UPDATE openFailure SET date = date - 3600")
        }
    }

    /// The server is done with a request that got no answer.
    func arrive(_ change: Change, sentWith request: DAVServerMock.Request, asItem number: Int? = nil) {
        server[change.path] = .init(number: number ?? (change.creation == nil ? 42 : 77), etag: "late", contents: change.contents ?? Data(), checksum: request.headers["OC-Checksum"])
    }

    var writes: [String] { server.requests.map(\.method).filter { !["GET", "PROPFIND", "SEARCH"].contains($0) } }

    var failures: [SyncFailureKind] { get throws { try manager.openFailures().failures.filter { $0.operation != .scan }.map(\.kind) } }

    /// Only the canceled upload, and nothing else to do.
    func expectOnlyHere(_ names: [String]) async throws {
        let actions = try await actions()
        #expect(actions.cancelledUploads.map(\.name) == names)
        #expect(actions.questions.isEmpty)
        #expect(actions.operations.isEmpty)
        #expect(try failures.isEmpty)
    }

    /// macOS asks what changed on the server.
    func search() async throws {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(timeIntervalSinceNow: -60), storeIdentity: manager.storeIdentity))
        _ = try await observer.identifiers()
    }
}

private func isHeld(_ error: (any Error)?) -> Bool { (error as? NSFileProviderError)?.code == .cannotSynchronize }

private func isRepeated(_ error: (any Error)?) -> Bool { (error as? CocoaError)?.code == .fileWriteUnknown || (error as? NSFileProviderError)?.code == .serverUnreachable }

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Suite("Canceled uploads", .timeLimit(.minutes(10)))
    struct CancelledUploadTests {
        private static let files = [Change.newFile, .edit]

        // MARK: - Canceling

        @Test(arguments: files, [false, true])
        fileprivate func aWaitingUploadStaysOnlyHere(change: Change, restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { _ in .offline }
            #expect(try await isRepeated(fixture.offer(change).error))
            let waiting = try await fixture.actions().operations
            #expect(waiting.map(\.itemIdentifier) == [change.id])
            #expect(waiting.map(\.purpose) == [.upload] && waiting.map(\.canBeCancelled) == [true] && waiting.first?.waitingSince != nil)

            #expect(await fixture.cancel(change.id).result == .cancelled)

            try await fixture.expectOnlyHere([change.name])
            #expect(try await fixture.actions().cancelledUploads.first?.path == change.path)
            if restarts { fixture = try fixture.restarted() }
            fixture.server.answer(with: nil)
            let requests = fixture.server.requests.count
            #expect(try await isHeld(fixture.offer(change).error))
            #expect(fixture.server.requests.count == requests, "Held without asking the server.")
            try await fixture.expectOnlyHere([change.name])
            #expect(await fixture.cancel(change.id).result == .cancelled, "It is canceled already.")
        }

        /// A change without contents has no upload to cancel, and its failure can be older than all the app is sent.
        @Test func aChangeWhoseFailureTheCutListLeavesOutIsNotTakenForFinished() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.manager.database.writer.write { db in
                for number in 0 ... FilesDatabaseManager.longestFailureList {
                    try OpenFailureRecord(
                        itemIdentifier: "\(number)", operation: SyncOperationKind.modify.rawValue, name: "\(number)", path: nil,
                        kind: SyncFailureKind.temporary.rawValue, date: Double(number), putsInTrash: false
                    ).insert(db)
                }
            }

            let answer = await fixture.cancel("0")

            #expect(answer.result == .failed)
            #expect((answer.error as? CocoaError)?.code == .featureUnsupported)
        }

        @Test(arguments: files)
        fileprivate func cancellingBeforeAnythingIsSentSendsNothing(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }

            let (answer, cancellation) = try await fixture.offer(change, cancelledAt: "PROPFIND")

            #expect(cancellation == .cancelled)
            #expect(isHeld(answer.error))
            #expect(fixture.writes.isEmpty)
            try await fixture.expectOnlyHere([change.name])
        }

        /// The body is large, and the server has only a part of it.
        @Test(arguments: files)
        fileprivate func aRunningUploadIsStopped(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            let change = change.with { $0.contents = Data(repeating: 1, count: 3 * 1024 * 1024) }
            fixture.server.answer { $0.method == "PUT" ? .unanswered : nil }

            let (answer, cancellation) = try await fixture.offer(change, cancelledAt: "PUT")

            #expect(cancellation == .cancelled)
            #expect(isHeld(answer.error))
            #expect(fixture.server[change.path]?.contents != change.contents)
            try await fixture.expectOnlyHere([change.name])
            #expect(try fixture.count("SELECT count(*) FROM pendingCreateUpload") == 0)

            // Nothing holds the item, and nothing of the stopped upload is taken for a part of this one.
            fixture.server.answer(with: nil)
            #expect(try await fixture.upload(change.id) == .accepted)
            #expect(try await fixture.offer(change).error == nil)
            #expect(fixture.server[change.path]?.contents == change.contents)
        }

        /// All of it was sent, so the server's answer decides.
        @Test(arguments: files)
        fileprivate func whatTheServerTookIsFinished(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }

            let (answer, cancellation) = try await fixture.offer(change, cancelledAt: "PUT")

            #expect(cancellation == .alreadyFinished)
            #expect(answer.error == nil)
            #expect(fixture.server[change.path]?.contents == mine)
            try await fixture.expectOnlyHere([])
            #expect(try fixture.count("SELECT count(*) FROM unsentEdit") == 0)
        }

        /// What became of a request that was sent completely and got no answer.
        enum Lost: CaseIterable { case arrived, notArrived, unknown }

        private func losesAnswer(of change: Change, as lost: Lost, in fixture: UnknownItemFixture) {
            fixture.server.answer { request in
                guard request.method == "PUT" else { return nil }
                return lost == .arrived ? .lost : .init(status: 504)
            }
        }

        @Test(arguments: files, Lost.allCases)
        fileprivate func anUploadWithoutAnAnswerIsLookedFor(change: Change, lost: Lost) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            losesAnswer(of: change, as: lost, in: fixture)

            let (answer, cancellation) = try await fixture.offer(change, cancelledAt: "PUT")

            #expect(cancellation == .unconfirmed)
            #expect(isRepeated(answer.error), "macOS offers it again, and that offer looks.")
            #expect(try await fixture.onlyHere().isEmpty, "The server may have it.")
            #expect(try await fixture.actions().operations.map(\.itemIdentifier) == [change.id])
            fixture.server.answer { lost == .unknown && $0.method != "PUT" ? .offline : nil }

            let next = try await fixture.offer(change).error

            #expect(fixture.server.requests(method: "PUT").count == 1, "Nothing is sent again.")
            switch lost {
                case .arrived:
                    #expect(next == nil)
                    #expect(fixture.server[change.path]?.contents == mine)
                    try await fixture.expectOnlyHere([])
                case .notArrived:
                    #expect(isRepeated(next), "It can still arrive.")
                    #expect(try await fixture.onlyHere().isEmpty)
                    try await fixture.passAnHour()
                    #expect(try await isHeld(fixture.offer(change).error))
                    #expect(fixture.server.requests(method: "PUT").count == 1)
                    try await fixture.expectOnlyHere([change.name])
                case .unknown:
                    #expect(isHeld(next))
                    #expect(try await fixture.onlyHere().isEmpty)
                    #expect(try await fixture.actions().questions.map(\.situation) == [.unconfirmedUpload])
                    #expect(try fixture.failures == [.unconfirmedUpload])
            }
        }

        /// It failed that way before the user cancels, so it is not running.
        @Test(arguments: files, [Lost.arrived, .notArrived])
        fileprivate func aWaitingUploadThatMayHaveArrivedIsLookedFor(change: Change, lost: Lost) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            losesAnswer(of: change, as: lost, in: fixture)
            #expect(try await isRepeated(fixture.offer(change).error))

            #expect(await fixture.cancel(change.id).result == .unconfirmed)

            #expect(try await fixture.onlyHere().isEmpty)
            fixture.server.answer(with: nil)
            if lost == .notArrived {
                #expect(try await isRepeated(fixture.offer(change).error))
                try await fixture.passAnHour()
            }
            #expect(try await (fixture.offer(change).error == nil) == (lost == .arrived))
            #expect(fixture.server.requests(method: "PUT").count == 1)
            try await fixture.expectOnlyHere(lost == .arrived ? [] : [change.name])
        }

        /// The edit went up beside the version of somebody else.
        @Test(arguments: [Lost.arrived, .notArrived])
        func aConflictedCopyThatMayHaveArrivedIsLookedFor(lost: Lost) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server["Folder/Report.txt"] = .init(number: 42, etag: "v2", contents: Data("somebody else".utf8))
            fixture.server.answer { $0.method == "PUT" && $0.path.contains("conflicted") ? (lost == .arrived ? .lost : .init(status: 504)) : nil }
            func copies() -> Int { fixture.server.requests(method: "PUT").count { $0.path.contains("conflicted") } }
            func offerAndSearch() async throws -> (any Error)? {
                let error = try await fixture.offer(.edit).error
                if isRepeated(error) { try await fixture.search() }
                return error
            }
            for _ in 0 ..< 5 where copies() == 0 { #expect(try await isRepeated(offerAndSearch())) }
            try #require(copies() == 1)

            #expect(await fixture.cancel(reportID).result == .unconfirmed)
            fixture.server.answer(with: nil)
            if lost == .notArrived {
                #expect(try await isRepeated(offerAndSearch()), "It can still arrive.")
                #expect(try await fixture.onlyHere().isEmpty)
                try await fixture.passAnHour()
            }
            var error = try await offerAndSearch()
            for _ in 0 ..< 4 where isRepeated(error) { error = try await offerAndSearch() }

            #expect((error == nil) == (lost == .arrived))
            #expect(copies() == 1)
            #expect(try await fixture.onlyHere() == (lost == .arrived ? [] : ["Report.txt"]))
            #expect(fixture.server["Folder/Report.txt"]?.contents == Data("somebody else".utf8))
        }

        /// The copy is on the server, and what was saved since got no answer.
        @Test(arguments: [false, true])
        func newerContentsOfAConflictedCopyAreLookedFor(arrivesLate: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let first = Data("accepted".utf8)
            // The server gave the copy an identifier of its own.
            let copy = 47
            fixture.server["Folder/Report.txt"] = .init(number: copy, etag: "copy", contents: first)
            var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            row.status = Status.uploadConflictCopy.rawValue
            row.session = try UploadRecovery.conflictCopyVerification(digest: Data(SHA256.hash(data: first)).base64EncodedString(), ocId: UnknownItemFixture.identifier(copy)).makeSessionIdentifier()
            fixture.manager.addItemMetadata(row)
            let change = Change.edit.with { $0.contents = large; $0.modifiedAt = Date(timeIntervalSinceReferenceDate: 0) }
            fixture.server.answer { $0.method == "MOVE" ? .init(status: 504) : nil }
            #expect(try await isRepeated(fixture.offer(change).error))
            let sent = try #require(fixture.server.requests(method: "MOVE").first)
            #expect(await fixture.cancel(reportID).result == .unconfirmed)
            fixture.server.answer(with: nil)

            #expect(try await isRepeated(fixture.offer(change).error), "It can still arrive.")
            #expect(try await fixture.onlyHere().isEmpty)
            #expect(fixture.server.chunkFolders.count == 1)
            if arrivesLate {
                fixture.arrive(change, sentWith: sent, asItem: copy)
            } else {
                try await fixture.passAnHour()
            }
            let error = try await fixture.offer(change).error

            #expect((error == nil) == arrivesLate)
            #expect(try await fixture.onlyHere() == (arrivesLate ? [] : ["Report.txt"]))
        }

        @Test(arguments: files)
        fileprivate func whatArrivesLateIsFinished(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            losesAnswer(of: change, as: .notArrived, in: fixture)
            let (_, cancellation) = try await fixture.offer(change, cancelledAt: "PUT")
            #expect(cancellation == .unconfirmed)
            fixture.server.answer(with: nil)
            #expect(try await isRepeated(fixture.offer(change).error))

            try fixture.arrive(change, sentWith: #require(fixture.server.requests(method: "PUT").first))

            #expect(try await fixture.offer(change).error == nil)
            #expect(fixture.server.requests(method: "PUT").count == 1)
            try await fixture.expectOnlyHere([])
        }

        /// The sweep of acknowledged creations would take the evidence that a canceled one may have arrived.
        @Test func theAttemptOfACancelledNewFileIsNotSwept() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            losesAnswer(of: .newFile, as: .notArrived, in: fixture)
            #expect(try await isRepeated(fixture.offer(.newFile).error))
            #expect(await fixture.cancel("new").result == .unconfirmed)

            #expect(try fixture.count("SELECT count(*) FROM pendingCreateUpload") == 1)
            #expect(fixture.manager.pendingCreateUploadAttemptIdentifiers().isEmpty)
        }

        /// Nobody looks where a new file was sent to, so nothing tells.
        @Test func aNewFileThatWasRenamedSinceItMayHaveArrivedIsAQuestion() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            losesAnswer(of: .newFile, as: .arrived, in: fixture)
            #expect(try await isRepeated(fixture.offer(.newFile).error))
            #expect(await fixture.cancel("new").result == .unconfirmed)
            fixture.server.answer(with: nil)

            #expect(try await isHeld(fixture.offer(.newFile.renamed).error))

            #expect(try await fixture.onlyHere().isEmpty)
            #expect(try await fixture.actions().questions.map(\.situation) == [.unconfirmedUpload])
            #expect(fixture.server.requests(method: "PUT").count == 1)
        }

        @Test func anEditThatArrivedKeepsItsNewNamePending() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            losesAnswer(of: .edit, as: .arrived, in: fixture)
            #expect(try await isRepeated(fixture.offer(.edit).error))
            #expect(await fixture.cancel(reportID).result == .unconfirmed)
            fixture.server.answer(with: nil)

            let answer = try await fixture.offer(.edit.renamed)

            #expect(answer.error == nil)
            #expect(answer.pending == .filename)
            #expect(fixture.server["Folder/Report.txt"]?.contents == mine)
        }

        @Test(arguments: files)
        fileprivate func whatIsUploadedCannotBeCancelled(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            #expect(try await fixture.offer(change).error == nil)

            #expect(await fixture.cancel(change.id).result == .alreadyFinished)

            try await fixture.expectOnlyHere([])
            #expect(try fixture.count("SELECT count(*) FROM pendingDecision") == 0)
        }

        @Test func aHeldChangeIsNotInTheQueue() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(403, "Forbidden") : nil }
            #expect(try await isHeld(fixture.offer(.edit).error))

            #expect(try await fixture.actions().operations.isEmpty)
            #expect(await (fixture.cancel(reportID).error as? CocoaError)?.code == .featureUnsupported)
            #expect(try await fixture.actions().questions.count == 1)
        }

        // MARK: - Chunks

        private let large = Data("0123456789abcdefghijABCDEFGHIJ".utf8)

        /// Asked by name: the temporary folder of a Mac can take half a minute to list.
        private func hasChunksOnThisMac(ofUploadsTo server: DAVServerMock) throws -> Bool {
            let uploads = server.requests(method: "MKCOL").map { ($0.path as NSString).lastPathComponent }
            try #require(!uploads.isEmpty)
            return uploads.contains { FileManager.default.fileExists(atPath: FileManager.default.temporaryDirectory.appendingPathComponent($0).path) }
        }

        @Test(arguments: files)
        fileprivate func aCancelledUploadLeavesNoChunks(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let change = change.with { $0.contents = large }
            fixture.server.answer { $0.method == "PUT" && $0.path.hasSuffix("/2") ? .unanswered : nil }

            let (answer, cancellation) = try await fixture.offer(change, cancelledAt: "PUT", path: "/2")

            #expect(cancellation == .cancelled)
            #expect(isHeld(answer.error))
            #expect(fixture.server.requests(method: "MOVE").isEmpty)
            #expect(fixture.server.chunkFolders.isEmpty)
            #expect(try fixture.count("SELECT count(*) FROM remoteFileChunk") == 0)
            #expect(try !hasChunksOnThisMac(ofUploadsTo: fixture.server))
            try await fixture.expectOnlyHere([change.name])

            fixture.server.answer(with: nil)
            #expect(try await fixture.upload(change.id) == .accepted)
            #expect(try await fixture.offer(change).error == nil)
            #expect(fixture.server[change.path]?.contents == large)
        }

        /// Listed with Upload, it could be offered again before macOS has the answer to this offer.
        @Test(arguments: files)
        fileprivate func itIsCancelledOnlyAfterItsChunksAreDeleted(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let change = change.with { $0.contents = large }
            fixture.server.answer { $0.method == "PUT" && $0.path.hasSuffix("/2") ? .unanswered : nil }
            let storedAtDeletions = OSAllocatedUnfairLock(initialState: [Int?]())

            let (_, cancellation) = try await fixture.offer(change, cancelledAt: "PUT", path: "/2", onDeletion: {
                let stored = try? fixture.count("SELECT count(*) FROM pendingDecision WHERE state = 4")
                storedAtDeletions.withLock { $0.append(stored) }
            })

            #expect(cancellation == .cancelled)
            let stored = storedAtDeletions.withLock { $0 }
            #expect(!stored.isEmpty && stored.allSatisfy { $0 == 0 }, "\(stored)")
        }

        /// It failed in the middle, and waits with a part on the server.
        @Test(arguments: files)
        fileprivate func aWaitingUploadLeavesNoChunksEither(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let change = change.with { $0.contents = large }
            fixture.server.answer { $0.method == "PUT" && $0.path.hasSuffix("/2") ? .init(status: 503) : nil }
            #expect(try await isRepeated(fixture.offer(change).error))
            fixture.server.answer(with: nil)
            try #require(fixture.server.chunkFolders.count == 1)

            #expect(await fixture.cancel(change.id).result == .cancelled)

            #expect(fixture.server.chunkFolders.isEmpty)
            #expect(try fixture.count("SELECT count(*) FROM remoteFileChunk") == 0)
        }

        @Test(arguments: files)
        fileprivate func anUploadThatIsPutTogetherIsFinished(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let change = change.with { $0.contents = large }

            let (answer, cancellation) = try await fixture.offer(change, cancelledAt: "MOVE", path: ".file")

            #expect(cancellation == .alreadyFinished)
            #expect(answer.error == nil)
            #expect(fixture.server[change.path]?.contents == large)
            try await fixture.expectOnlyHere([])
        }

        /// The first contents are on the server, and only the ones saved since are kept back. Nobody else changed the file, so Upload replaces it.
        @Test(arguments: files, [false, true])
        fileprivate func contentsSavedAfterWhatArrivedAreOnlyHere(change: Change, isChunked: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: isChunked ? 10 : nil)
            defer { fixture.finish() }
            let change = change.with { $0.contents = large }
            let method = isChunked ? "MOVE" : "PUT"
            fixture.server.answer { $0.method == method ? .lost : nil }
            let (_, cancellation) = try await fixture.offer(change, cancelledAt: method)
            #expect(cancellation == .unconfirmed)
            fixture.server.answer(with: nil)
            fixture.server.forgetRequests()

            #expect(try await isHeld(fixture.offer(change.editedAgain).error))

            #expect(fixture.writes.isEmpty)
            #expect(fixture.server[change.path]?.contents == large)
            try await fixture.expectOnlyHere([change.name])
            // Offered again, it is still held, and what arrived is still known.
            #expect(try await isHeld(fixture.offer(change.editedAgain).error))

            #expect(try await fixture.upload(change.id) == .accepted)
            #expect(try await fixture.offer(change.editedAgain).error == nil)
            #expect(fixture.server[change.path]?.contents == change.editedAgain.contents)
            #expect(try await fixture.actions().questions.isEmpty)
            #expect(fixture.server.files(in: "Folder").count == (change.creation == nil ? 1 : 2))
        }

        /// The server may still be putting them together, so they stay where they are.
        @Test(arguments: files)
        fileprivate func anAssemblyWithoutAnAnswerKeepsItsChunks(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let change = change.with { $0.contents = large }
            fixture.server.answer { $0.method == "MOVE" && $0.path.hasSuffix(".file") ? .init(status: 504) : nil }

            let (_, cancellation) = try await fixture.offer(change, cancelledAt: "MOVE", path: ".file")
            #expect(cancellation == .unconfirmed)
            fixture.server.answer(with: nil)

            #expect(try await isRepeated(fixture.offer(change).error))
            #expect(fixture.server.chunkFolders.count == 1)
            #expect(try await fixture.onlyHere().isEmpty)

            try fixture.arrive(change, sentWith: #require(fixture.server.requests(method: "MOVE").first))
            #expect(try await fixture.offer(change).error == nil)
            try await fixture.expectOnlyHere([])
        }

        /// The same while the next attempt fills the folder again.
        @Test(arguments: files)
        fileprivate func stoppingARepeatKeepsTheChunksOfAnAssembly(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let change = change.with {
                $0.contents = large
                $0.modifiedAt = Date(timeIntervalSinceReferenceDate: 0)
            }
            fixture.server.answer { $0.method == "MOVE" && $0.path.hasSuffix(".file") ? .init(status: 504) : nil }
            #expect(try await isRepeated(fixture.offer(change).error))
            fixture.server.answer { $0.method == "PUT" && $0.path.hasSuffix("/2") ? .unanswered : nil }

            let (_, cancellation) = try await fixture.offer(change, cancelledAt: "PUT", path: "/2")

            #expect(cancellation == .unconfirmed)
            #expect(fixture.server.chunkFolders.count == 1)
        }

        /// Removed later, they would take the ones of the next upload with them.
        @Test(arguments: files)
        fileprivate func theAnswerComesAfterTheChunksAreGone(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let change = change.with {
                $0.contents = large
                $0.modifiedAt = Date(timeIntervalSinceReferenceDate: 0)
            }
            fixture.server.answer { $0.method == "MOVE" && $0.path.hasSuffix(".file") ? .init(status: 504) : nil }
            let (_, cancellation) = try await fixture.offer(change, cancelledAt: "MOVE", path: ".file")
            #expect(cancellation == .unconfirmed)
            fixture.server.answer(with: nil)
            try await fixture.passAnHour()
            fixture.server.run { request in
                if request.method == "DELETE" { try? await Task.sleep(for: .milliseconds(200)) }
            }

            #expect(try await isHeld(fixture.offer(change).error))

            #expect(fixture.server.chunkFolders.isEmpty)
        }

        /// The process ended while the chunks went up, after the mark was stored.
        @Test(arguments: files)
        fileprivate func aCrashWhileCancellingLeavesNoChunks(change: Change) async throws {
            var fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            let change = change.with { $0.contents = large }
            fixture.server.answer { $0.method == "PUT" && $0.path.hasSuffix("/2") ? .init(status: 503) : nil }
            #expect(try await isRepeated(fixture.offer(change).error))
            fixture.server.answer(with: nil)
            try #require(fixture.server.chunkFolders.count == 1)
            _ = try fixture.manager.beginCancellation(ofItem: change.id)
            fixture = try fixture.restarted()

            #expect(try await isHeld(fixture.offer(change).error))

            #expect(fixture.server.chunkFolders.isEmpty)
            #expect(try fixture.count("SELECT count(*) FROM remoteFileChunk") == 0)
        }

        // MARK: - A crash

        /// The mark is stored and the process ends before the upload is stopped or macOS is answered.
        @Test(arguments: files, [false, true])
        fileprivate func aCrashWhileCancellingLosesNothing(change: Change, hasArrived: Bool) async throws {
            var fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            losesAnswer(of: change, as: hasArrived ? .arrived : .notArrived, in: fixture)
            let (_, cancellation) = try await fixture.offer(change, cancelledAt: "PUT")
            #expect(cancellation == .unconfirmed)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DELETE FROM openFailure") }

            fixture = try fixture.restarted()
            fixture.server.answer(with: nil)

            let actions = try await fixture.actions()
            #expect(actions.operations.map(\.itemIdentifier) == [change.id], "Something always lists it.")
            #expect(actions.operations.allSatisfy { $0.waitingSince != nil }, "Nothing runs in a new process.")
            if !hasArrived {
                #expect(try await isRepeated(fixture.offer(change).error))
                try await fixture.passAnHour()
            }
            #expect(try await (fixture.offer(change).error == nil) == hasArrived)
            #expect(fixture.server.requests(method: "PUT").count == 1)
            try await fixture.expectOnlyHere(hasArrived ? [] : [change.name])
        }

        /// Nothing was sent yet, so nothing has to be looked for.
        @Test(arguments: files)
        fileprivate func aCrashBeforeAnythingWasSentLeavesItCancelled(change: Change) async throws {
            var fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(change)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "UPDATE pendingDecision SET state = 3") }
            fixture = try fixture.restarted()
            let requests = fixture.server.requests.count

            #expect(try await isHeld(fixture.offer(change).error))

            #expect(fixture.server.requests.count == requests)
            try await fixture.expectOnlyHere([change.name])
        }

        @Test func aMarkThatCannotBeStoredStopsNothing() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { _ in .offline }
            #expect(try await fixture.offer(.edit).error != nil)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON pendingDecision BEGIN SELECT RAISE(ABORT, 'refused'); END") }

            let answer = await fixture.cancel(reportID)

            #expect(answer.result == .failed && answer.error != nil)
            #expect(try fixture.failures == [.serverUnreachable])
            fixture.server.answer(with: nil)
            #expect(try await fixture.offer(.edit).error == nil)
        }

        // MARK: - A new file whose answer was lost

        /// Listed before macOS offers the file again, the server's copy would be a second item with the name.
        @Test(arguments: [false, true], [false, true])
        func aNewFileWhoseAnswerWasLostStaysOneItem(changes: Bool, savedAgain: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .lost : nil }
            #expect(try await isRepeated(fixture.offer(.newFile).error))
            fixture.server.answer(with: nil)
            let created = try #require(fixture.server["Folder/New.txt"])

            let listed = try await fixture.listFolder(changes: changes)

            #expect(!listed.contains(created.ocId))
            #expect(fixture.manager.itemMetadata(ocId: created.ocId) == nil)
            let change = savedAgain ? Change.newFile.editedAgain : .newFile
            let answer = try await fixture.offer(change)
            #expect(answer.error == nil)
            #expect(answer.name == "New.txt")
            #expect(fixture.server.files(in: "Folder").keys.sorted() == ["New.txt", "Report.txt"])
            #expect(fixture.server["Folder/New.txt"]?.contents == change.contents)
        }

        @Test func aNewFileMacOSOffersAsPerhapsExistingTakesTheServersCopy() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .lost : nil }
            #expect(try await isRepeated(fixture.offer(.newFile).error))
            fixture.server.answer(with: nil)
            let created = try #require(fixture.server["Folder/New.txt"])

            let answer = try await fixture.offer(Change.newFile.with { $0.creation = .mayAlreadyExist })

            #expect(answer.error == nil)
            #expect(answer.item == created.ocId)
            #expect(fixture.server.requests(method: "PUT").count == 1)
        }

        @Test(arguments: [false, true])
        func somebodyElsesFileAtThatNameIsListed(changes: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .init(status: 504) : nil }
            #expect(try await isRepeated(fixture.offer(.newFile).error))
            fixture.server.answer(with: nil)
            let other = DAVServerMock.Entry(number: 77, etag: "other", contents: Data("somebody else".utf8))
            fixture.server["Folder/New.txt"] = other

            _ = try await fixture.listFolder(changes: changes)

            #expect(fixture.manager.itemMetadata(ocId: other.ocId) != nil)
        }

        /// The user deleted the new file, so nothing on this Mac stands for the server's copy.
        @Test func theCopyOfADeletedNewFileIsListed() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .lost : nil }
            #expect(try await isRepeated(fixture.offer(.newFile).error))
            fixture.server.answer(with: nil)
            let created = try #require(fixture.server["Folder/New.txt"])
            try fixture.manager.endEdit(ofDeletedItem: "new")

            _ = try await fixture.listFolder()

            #expect(fixture.manager.itemMetadata(ocId: created.ocId) != nil)
        }

        // MARK: - An answer macOS lost

        /// macOS offers the creation again, and the extension can have been replaced meanwhile.
        @Test(arguments: [false, true], [false, true])
        func aNewFileOfferedAgainAfterItSucceededIsTheSameItem(isChunked: Bool, restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withReport(chunkSize: isChunked ? 10 : nil)
            defer { fixture.finish() }
            let change = isChunked ? Change.newFile.with { $0.contents = large } : .newFile
            let first = try await fixture.offer(change)
            try #require(first.error == nil)
            // No sweep takes it: a new process can sweep before macOS repeats the creation.
            #expect(fixture.manager.pendingCreateUpload(itemIdentifier: change.id)?.isFinished == true)
            #expect(fixture.manager.pendingCreateUploadAttemptIdentifiers().isEmpty)
            if restarts { fixture = try fixture.restarted() }
            fixture.server.forgetRequests()

            let again = try await fixture.offer(change)

            #expect(again.error == nil)
            #expect(again.item == first.item)
            #expect(again.name == "New.txt")
            #expect(fixture.writes.isEmpty)
            #expect(fixture.server.files(in: "Folder").keys.sorted() == ["New.txt", "Report.txt"])
        }

        @Test func aFileListedWithoutAChecksumIsRecognizedByItsVersion() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            let first = try await fixture.offer(.newFile)
            try #require(first.error == nil)
            fixture.server["Folder/New.txt"]?.checksum = nil
            fixture.server.forgetRequests()

            let again = try await fixture.offer(.newFile)

            #expect(again.error == nil)
            #expect(again.item == first.item)
            #expect(fixture.writes.isEmpty)
        }

        fileprivate enum SinceThen: CaseIterable { case otherSize, writtenAgain, anotherFile }

        /// A checksum the server did not update must not pass somebody else's version off as the one sent.
        @Test(arguments: SinceThen.allCases)
        fileprivate func aNewFileChangedSinceItWasSentIsNotTakenForDone(since: SinceThen) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try #require(try await fixture.offer(.newFile).error == nil)
            var there = try #require(fixture.server["Folder/New.txt"])
            switch since {
                case .otherSize: there.contents = Data("something longer".utf8)
                case .writtenAgain: there.etag = "theirs"
                case .anotherFile: there.number = 77
            }
            fixture.server["Folder/New.txt"] = there
            fixture.server.forgetRequests()

            let again = try await fixture.offer(.newFile)

            #expect((again.error as? NSFileProviderError)?.code == .filenameCollision)
            #expect(fixture.writes.isEmpty)
            #expect(fixture.server["Folder/New.txt"]?.contents == there.contents)
        }

        /// Saved again before macOS offered it again: both versions are kept.
        @Test(arguments: [Data("edited hero".utf8), Data("edited once more".utf8)])
        func otherContentsOfferedAfterItSucceededAreNotTakenForDone(newer: Data) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            let first = Change.newFile
            try #require(try await fixture.offer(first).error == nil)
            fixture.server.forgetRequests()

            let again = try await fixture.offer(first.with { $0.contents = newer })

            #expect((again.error as? NSFileProviderError)?.code == .filenameCollision)
            #expect(fixture.writes.isEmpty)
            #expect(fixture.server["Folder/New.txt"]?.contents == first.contents)
        }

        fileprivate enum LocalWork: CaseIterable { case edit, deletion, rename, runningChange }

        /// macOS can be told of the server's item before it offers the creation again, and something is done to that one.
        @Test(arguments: LocalWork.allCases)
        fileprivate func anItemWithLocalWorkIsNotTakenOver(work: LocalWork) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            let identifier = try #require(try await fixture.offer(.newFile).item)
            let version = try #require(fixture.server["Folder/New.txt"]?.etag)
            let listed = Change(id: identifier, name: "New.txt", version: version)
            fixture.server.answer { _ in .offline }
            switch work {
                case .edit: try #require(try await fixture.offer(listed).error != nil)
                case .deletion:
                    try #require(await fixture.delete(identifier, baseVersion: Data(version.utf8)) != nil)
                    try #require(try fixture.count("SELECT count(*) FROM openFailure") == 1)
                case .rename:
                    try #require(try await fixture.offer(listed.with { ($0.name, $0.contents, $0.fields) = ("Renamed.txt", nil, .filename) }).error != nil)
                    try #require(try fixture.count("SELECT count(*) FROM openFailure") == 1)
                case .runningChange: try #require(fixture.manager.transfers.beginItemModification(ocId: identifier))
            }
            defer { fixture.manager.transfers.endItemModification(ocId: identifier) }
            fixture.server.answer(with: nil)
            fixture.server.forgetRequests()

            let again = try await fixture.offer(.newFile)

            #expect((again.error as? NSFileProviderError)?.code == .filenameCollision)
            #expect(fixture.writes.isEmpty)
        }

        /// The server answered the first attempt, so nothing of it is still on its way.
        @Test func cancelingARepeatedOfferWithOtherContentsEndsAtTheNextLook() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try #require(try await fixture.offer(.newFile).error == nil)
            let newer = Change.newFile.editedAgain
            fixture.server.answer { _ in .offline }
            try #require(try await fixture.offer(newer).error != nil)
            _ = await fixture.cancel(newer.id)
            fixture.server.answer(with: nil)
            fixture.server.forgetRequests()

            let answer = try await fixture.offer(newer)

            #expect(isHeld(answer.error))
            #expect(fixture.writes.isEmpty)
            try await fixture.expectOnlyHere(["New.txt"])
        }

        @Test func aRefusedOfferUnderAnotherNameLeavesTheSuccessKnown() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            let first = try await fixture.offer(.newFile)
            try #require(first.error == nil)
            fixture.server.answer { $0.method == "PUT" ? .init(status: 403) : nil }
            try #require(try await fixture.offer(Change.newFile.with { $0.name = "Renamed.txt" }).error != nil)
            fixture.server.answer(with: nil)
            fixture.server.forgetRequests()

            let again = try await fixture.offer(.newFile)

            #expect(again.error == nil)
            #expect(again.item == first.item)
            #expect(fixture.writes.isEmpty)
        }

        // MARK: - A silent server

        /// The call cannot end while it looks for the destination, sends the contents or puts the chunks together.
        @Test(arguments: files, ["PROPFIND", "PUT", "MOVE"])
        fileprivate func cancellingDoesNotWaitForASilentServer(change: Change, method: String) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: method == "MOVE" ? 10 : nil)
            defer { fixture.finish() }
            fixture.provider.cancelPatience = .milliseconds(100)
            let change = method == "MOVE" ? change.with { $0.contents = large } : change
            let silence = fixture.silence(method)
            defer { silence.end() }
            let offering = Task { try await fixture.offer(change) }
            _ = try await nextTestValue(from: silence.asked)
            let isSent = method != "PROPFIND"

            #expect(try await fixture.cancelInTime(change.id) == (isSent ? .unconfirmed : .cancelled))

            if !isSent {
                #expect(try await fixture.actions().operations.isEmpty, "Only on this Mac, also while the call runs.")
            }
            silence.end()
            let answer = try await offering.value
            if isSent {
                #expect(answer.error == nil)
                #expect(fixture.server[change.path]?.contents == change.contents)
                try await fixture.expectOnlyHere([])
            } else {
                #expect(isHeld(answer.error))
                #expect(fixture.writes.isEmpty)
                try await fixture.expectOnlyHere([change.name])
            }
        }

        @Test(arguments: files)
        fileprivate func cancellingDoesNotWaitToDiscardChunks(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport(chunkSize: 10)
            defer { fixture.finish() }
            fixture.provider.cancelPatience = .milliseconds(100)
            let change = change.with { $0.contents = large }
            fixture.server.answer { $0.method == "PUT" && $0.path.hasSuffix("/2") ? .init(status: 503) : nil }
            #expect(try await isRepeated(fixture.offer(change).error))
            fixture.server.answer(with: nil)
            try #require(fixture.server.chunkFolders.count == 1)
            let silence = fixture.silence("DELETE")
            defer { silence.end() }

            #expect(try await fixture.cancelInTime(change.id) == .cancelled)

            try await fixture.expectOnlyHere([change.name])
        }

        /// The call from before is still running, and how it ends must not take the Upload back.
        @Test(arguments: files)
        fileprivate func uploadCanBeAskedForWhileTheCanceledCallRuns(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.provider.cancelPatience = .milliseconds(100)
            let silence = fixture.silence("PROPFIND")
            defer { silence.end() }
            let offering = Task { try await fixture.offer(change) }
            _ = try await nextTestValue(from: silence.asked)
            #expect(try await fixture.cancelInTime(change.id) == .cancelled)

            #expect(try await fixture.upload(change.id) == .accepted)
            silence.end()
            #expect(try await isRepeated(offering.value.error))
            fixture.server.run(beforeAnswer: nil)

            #expect(try await fixture.offer(change).error == nil)
            #expect(fixture.server[change.path]?.contents == mine)
        }

        // MARK: - It stays canceled

        @Test(arguments: files, ["editedAgain", "renamed", "moved", "withoutContents", "without contents to the Trash"])
        fileprivate func aCancelledUploadStaysCancelledWhenItChanges(change: Change, event: String) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(change)
            if change.creation != nil, event.hasPrefix("without") { return }
            let next = switch event {
                case "editedAgain": change.editedAgain
                case "renamed": change.renamed
                case "moved": change.moved
                case "withoutContents": change.withoutContents
                default: change.trashed.with { $0.contents = nil; $0.fields = .parentItemIdentifier }
            }

            #expect(try await isHeld(fixture.offer(next).error))

            #expect(fixture.writes.isEmpty)
            try await fixture.expectOnlyHere([next.name])
            let path = try await fixture.actions().cancelledUploads.first?.path
            // Without contents to the Trash, which macOS never sent: it has no path there.
            #expect(path == (event.hasSuffix("Trash") ? nil : (event == "moved" ? "Other/" : "Folder/") + next.name))
            #expect(fixture.manager.hasUnsentEdit(change.id))
        }

        /// Signed out for a moment, macOS gets another answer.
        @Test(arguments: files)
        fileprivate func anAnswerBeforeItWasLookedAtLeavesItCancelled(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(change)
            let account = fixture.provider.ncAccount
            fixture.provider.ncAccount = nil
            #expect(try await (fixture.offer(change).error as? NSFileProviderError)?.code == .notAuthenticated)
            #expect(try await fixture.onlyHere() == [change.name])
            fixture.provider.ncAccount = account

            #expect(try await isHeld(fixture.offer(change).error))

            try await fixture.expectOnlyHere([change.name])
        }

        /// Everything that ends a question or a failure, or settles what an earlier build left.
        @Test(arguments: ["deleted there", "download gone", "deletions reported", "question ended", "permission ended", "permission used", "start", "macOS asked", "questions settled", "answers"])
        func nothingButTheUserEndsIt(event: String) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            let manager = fixture.manager
            fixture.provider.requestContents = { _ in }
            switch event {
                case "deleted there":
                    fixture.server["Folder/Report.txt"] = nil
                    for _ in 0 ..< 3 { try await fixture.search() }
                case "download gone": try manager.record(.itemGone, to: .init(kind: .fetch, item: .init(reportID)), at: Date())
                case "deletions reported": try await manager.database.writer.write { try manager.removeFailures(ofItems: [reportID], in: $0) }
                case "question ended": try manager.endQuestion(ofItem: reportID)
                case "permission ended": try manager.endPermission(ofItem: reportID)
                case "permission used": try manager.usePermission(ofItem: reportID)
                case "start": await fixture.provider.requestEditsLeftWaiting()
                case "macOS asked": await fixture.provider.forgetItemsDeletedHere()
                case "questions settled": await fixture.provider.settleQuestionsAboutDeletions()
                default:
                    let revision = try #require(try await fixture.actions().cancelledUploads.first?.revision)
                    for choice in [QuestionChoice.tryAgain, .cancel, .uploadAgain, .discard] {
                        _ = try? manager.answerQuestion(ofItem: reportID, revision: revision, choice: choice)
                    }
            }

            #expect(try await fixture.onlyHere() == ["Report.txt"])
            #expect(try await isHeld(fixture.offer(.edit).error))
            #expect(fixture.writes.isEmpty)
        }

        @Test func aCancelledEditIsNotRemovedFromThisMac() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            let folder = try #require(fixture.manager.itemMetadata(ocId: folderID))
            try #require(fixture.manager.evictableDescendantFileIdentifiers(directoryMetadata: folder).map(\.rawValue) == [reportID])

            try await fixture.offerOfflineAndCancel(.edit)

            #expect(fixture.manager.evictableDescendantFileIdentifiers(directoryMetadata: folder).isEmpty)
            #expect(!fixture.manager.hasEvictableDescendantFile(directoryMetadata: folder))
            #expect(try fixture.manager.holdsUnsentChanges(inFolder: folderID), "Delete Anyway asks once more.")
        }

        // MARK: - Trash and deletion

        @Test func theDownloadOfAnUnsentEditIsNotRemoved() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { _ in .offline }
            #expect(try await fixture.offer(.edit).error != nil)
            let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            _ = try fixture.manager.set(keepDownloaded: true, for: row)
            let (replies, reply) = AsyncStream<Int>.makeStream()

            _ = fixture.provider.performAction(identifier: .evict, onItemsWithIdentifiers: [.init(reportID)]) { error in
                reply.yield((error as NSError?)?.code ?? 0)
                reply.finish()
            }

            #expect(try await nextTestValue(from: replies) == NSFileProviderError.Code.unsyncedEdits.rawValue)
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.keepDownloaded == true)
        }

        @Test func aCancelledNewFileGoesToTheTrash() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.newFile)
            fixture.show(inTrash: true)

            #expect(try await (fixture.offer(.newFile.trashed).error as? NSFileProviderError)?.code == .excludedFromSync)

            #expect(fixture.writes.isEmpty)
            try await fixture.expectOnlyHere([])
            #expect(!fixture.manager.hasUnsentEdit("new"))
        }

        /// The server's file goes to its trash without the edit, which macOS keeps in the Trash of this Mac.
        @Test func aCancelledEditGoesToTheTrashOfThisMacOnly() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            fixture.show(inTrash: true)

            let answer = try await fixture.offer(.edit.trashed)

            #expect(answer.error == nil && answer.parent == trash)
            #expect(answer.pending == .contents, "macOS keeps the edit and offers it again.")
            #expect(fixture.writes == ["DELETE"])
            #expect(fixture.server.trashedContents == [Data("server".utf8)])
            #expect(try await isHeld(fixture.offer(.edit.with { $0.parent = trash }).error))
            try await fixture.expectOnlyHere(["Report.txt"])

            fixture.show(inTrash: false)
            let takenOut = Change.edit.with { $0.fields.insert(.parentItemIdentifier) }
            #expect(try await isHeld(fixture.offer(takenOut).error))
            #expect(fixture.writes == ["DELETE"])
            try await fixture.expectOnlyHere(["Report.txt"])

            #expect(try await fixture.upload(reportID) == .accepted)
            #expect(try await fixture.offer(takenOut).error == nil)
            #expect(fixture.server["Folder/Report.txt"]?.contents == mine)
            try await fixture.expectOnlyHere([])
        }

        @Test func aCancelledEditWaitsInTheTrashWithoutTheServer() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            fixture.show(inTrash: true)
            fixture.server.answer { _ in .offline }

            #expect(try await isRepeated(fixture.offer(.edit.trashed).error))

            #expect(try await fixture.onlyHere() == ["Report.txt"])
            let waiting = try await fixture.actions().operations
            #expect(waiting.map(\.purpose) == [.deletion] && waiting.map(\.canBeCancelled) == [false], "macOS would take the server's version over the edit.")
            fixture.server.answer(with: nil)
            #expect(try await fixture.offer(.edit.trashed).pending == .contents)
            try await fixture.expectOnlyHere(["Report.txt"])
        }

        @Test func aCancelledEditOfAChangedFileDeletesNothing() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            fixture.server["Folder/Report.txt"] = .init(number: 42, etag: "v2", contents: Data("somebody else".utf8))
            fixture.show(inTrash: true)

            #expect(try await isHeld(fixture.offer(.edit.trashed).error))

            #expect(fixture.writes.isEmpty)
            try await fixture.expectOnlyHere(["Report.txt"])
        }

        @Test func aCancelledEditOfADeletedFileIsDiscarded() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            fixture.server["Folder/Report.txt"] = nil
            fixture.show(inTrash: true)

            #expect(try await (fixture.offer(.edit.trashed).error as? NSFileProviderError)?.code == .excludedFromSync)

            #expect(fixture.writes.isEmpty)
            try await fixture.expectOnlyHere([])
        }

        @Test func aCancelledNewFileThatIsDeletedEnds() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.newFile)
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }

            await fixture.provider.forgetItemsDeletedHere()

            try await fixture.expectOnlyHere([])
            #expect(fixture.writes.isEmpty)
        }

        @Test(arguments: [false, true])
        func aCancelledEditThatIsDeletedEnds(isRefused: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            if isRefused { fixture.server["Folder/Report.txt"] = .init(number: 42, etag: "v2", contents: Data("somebody else".utf8)) }

            let error = await fixture.delete()

            #expect((error as? NSFileProviderError)?.code == (isRefused ? .deletionRejected : nil))
            #expect((fixture.server["Folder/Report.txt"] == nil) != isRefused)
            #expect(try await fixture.onlyHere().isEmpty)
            #expect(!fixture.manager.hasUnsentEdit(reportID))
        }

        // MARK: - The server changes the file

        @Test(arguments: ["changed", "deleted", "folder deleted"], [false, true])
        func nothingIsAskedBeforeUpload(there: String, isReported: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            if there == "changed" {
                fixture.server["Folder/Report.txt"] = .init(number: 42, etag: "v2", contents: Data("somebody else".utf8))
            } else {
                fixture.server["Folder/Report.txt"] = nil
                if there == "folder deleted" { fixture.server["Folder"] = nil }
            }
            if isReported { for _ in 0 ..< 3 { try await fixture.search() } }

            #expect(try await isHeld(fixture.offer(.edit).error))
            #expect(try await fixture.actions().questions.isEmpty)
            #expect(try await fixture.onlyHere() == ["Report.txt"])

            #expect(try await fixture.upload(reportID) == .accepted)
            var error = try await fixture.offer(.edit).error
            for _ in 0 ..< 4 where isRepeated(error) {
                try await fixture.search()
                error = try await fixture.offer(.edit).error
            }
            let situations = try await fixture.actions().questions.map(\.situation)
            if there == "changed" {
                #expect(error == nil)
                #expect(situations == [.changedOnBothSides])
                #expect(fixture.server["Folder/Report.txt"]?.contents == Data("somebody else".utf8))
                #expect(fixture.server["Folder/Report (conflicted copy).txt"]?.contents == mine)
            } else {
                #expect(isHeld(error))
                #expect(situations == [there == "deleted" ? .fileDeletedThere : .folderDeletedThere])
                #expect(fixture.server.acceptedPuts == 0)
            }
        }

        /// macOS offers it as a new file after it took the deletion.
        @Test func anEditOfferedAsANewFileIsStillCancelled() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            fixture.server["Folder/Report.txt"] = nil

            #expect(try await isHeld(fixture.offer(.edit.with { $0.creation = .deletionConflicted }).error))

            #expect(fixture.writes.isEmpty)
            try await fixture.expectOnlyHere(["Report.txt"])
        }

        // MARK: - Upload

        @Test(arguments: files, [false, true])
        fileprivate func uploadingSendsItOnce(change: Change, restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(change)
            let revision = try #require(try await fixture.actions().cancelledUploads.first?.revision)

            #expect(try await fixture.upload(change.id, revision: revision - 1) == .changed)
            #expect(try await fixture.upload(change.id) == .accepted)
            if restarts { fixture = try fixture.restarted() }
            #expect(try await fixture.onlyHere() == [change.name], "Listed until macOS offers it.")
            #expect(try await fixture.upload(change.id) == .accepted, "Pressed again.")
            #expect(try await isHeld(fixture.offer(change.with { $0.creation = nil }.withoutContents).error), "Not the edit.")
            #expect(try await fixture.offer(change).error == nil)

            #expect(fixture.server.requests(method: "PUT").count == 1)
            #expect(fixture.server[change.path]?.contents == mine)
            try await fixture.expectOnlyHere([])
            #expect(try await fixture.upload(change.id, revision: revision) == .changed)
        }

        @Test func anUploadThatFailsAfterTheAnswerWaitsAsUsual() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            #expect(try await fixture.upload(reportID) == .accepted)
            fixture.server.answer { _ in .offline }

            #expect(try await isRepeated(fixture.offer(.edit).error))

            #expect(try await fixture.onlyHere().isEmpty)
            #expect(try fixture.failures == [.serverUnreachable])
            #expect(await fixture.cancel(reportID).result == .cancelled)
            try await fixture.expectOnlyHere(["Report.txt"])
        }

        /// Whichever comes last counts, and the edit is always in one list or on the server.
        @Test func cancellingAndUploadingAtTheSameTime() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            for _ in 0 ..< 10 {
                async let cancelled = fixture.cancel(reportID)
                async let uploaded = fixture.upload(reportID)
                _ = try await (cancelled, uploaded)
                #expect(try await fixture.onlyHere() == ["Report.txt"])
            }
            #expect(try await fixture.upload(reportID) == .accepted)

            async let cancelled = fixture.cancel(reportID)
            async let answer = fixture.offer(.edit)
            let (cancellation, error) = try await (cancelled.result, answer.error)

            #expect(try await fixture.onlyHere().isEmpty == (cancellation == .alreadyFinished))
            #expect((fixture.server["Folder/Report.txt"]?.contents == mine) == (error == nil))
            #expect((error == nil) == (cancellation == .alreadyFinished))
        }

        /// The attempt failed after the mark was stored and before it was stopped. Nothing else knows the name of a new file.
        @Test func aNewFileThatFailedMeanwhileHasItsName() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            let change = OfferedChange(
                operation: .init(kind: .create, item: .init("new"), parent: .init(folderID), name: "New.txt", bringsContents: true), baseVersion: nil,
                contents: URL(filePath: "/dev/null"), progress: Progress(), server: ServerAccess(fixture.server.kit)
            )
            try fixture.manager.noteUnsentEdit(of: change)
            #expect(try fixture.manager.beginCancellation(ofItem: "new") == .begun)
            _ = await fixture.provider.conclude(change, with: NSFileProviderError(.serverUnreachable), in: fixture.manager)

            #expect(try fixture.manager.settleCancellation(ofItem: "new") == .cancelled)

            #expect(try await fixture.actions().cancelledUploads.map(\.path) == ["Folder/New.txt"])
        }

        // MARK: - macOS and the account start over

        /// The items come back under other identifiers.
        @Test(arguments: files)
        fileprivate func anImportLeavesItCancelled(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            try await fixture.offerOfflineAndCancel(change)

            fixture.manager.noteBackingStore(Data("second".utf8))
            #expect(try await fixture.onlyHere() == [change.name])
            let imported = change.with { $0.id = "imported"; $0.creation = .mayAlreadyExist }
            #expect(try await isHeld(fixture.offer(imported).error))
            let other = Change.newFile.with { $0.id = "other"; $0.name = "Other.txt"; $0.creation = .mayAlreadyExist }
            #expect(try await fixture.offer(other).error == nil, "Only the canceled one is held.")
            #expect(fixture.manager.finishImport())

            #expect(try await fixture.actions().cancelledUploads.map(\.itemIdentifier) == ["imported"])
            #expect(try await isHeld(fixture.offer(imported).error))
            #expect(try await fixture.upload("imported") == .accepted)
            #expect(try await fixture.offer(imported).error == nil)
            #expect(fixture.server.requests(method: "PUT").contains { $0.body == mine && $0.path.contains(change.creation == nil ? "Report (conflicted" : "New.txt") })
        }

        /// With -1 the server is not reached.
        @Test(arguments: ["MKCOL", "PUT", "MOVE"], [507, 403, 423, 503, -1])
        func aLargeUploadIsRefusedForTheSameReasonAsASmallOne(method: String, status: Int) async throws {
            func error(chunkSize: Int?) async throws -> NSError? {
                let fixture = try await UnknownItemFixture.withReport(chunkSize: chunkSize)
                defer { fixture.finish() }
                let refused = chunkSize == nil ? "PUT" : method
                let place = chunkSize == nil ? "/dav/files/" : "/dav/uploads/"
                fixture.server.answer { request in
                    guard request.method == refused, request.path.contains(place) else { return nil }
                    return status < 0 ? .offline : DAVServerMock.davError(status, "Refused")
                }
                return try await fixture.offer(.newFile).error as NSError?
            }

            let small = try #require(await error(chunkSize: nil))
            let large = try #require(await error(chunkSize: 4))

            #expect(large.domain == small.domain && large.code == small.code)
            if status == 507 { #expect((large as? NSFileProviderError)?.code == .insufficientQuota) }
        }

        /// macOS lacks the old identifier before it offers the item again, which is no deletion.
        @Test(arguments: files)
        fileprivate func anImportIsNotTakenForADeletion(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            try await fixture.offerOfflineAndCancel(change)
            fixture.manager.noteBackingStore(Data("second".utf8))

            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }
            await fixture.provider.forgetItemsDeletedHere()

            #expect(try await fixture.onlyHere() == [change.name])
            let imported = change.with { $0.id = "imported"; $0.creation = .mayAlreadyExist }
            #expect(try await isHeld(fixture.offer(imported).error))
            #expect(fixture.writes.isEmpty)
        }

        /// The user canceled it, so it is not sent only because macOS starts over before the server was asked.
        @Test(arguments: files, Lost.allCases)
        fileprivate func anImportLooksForWhatMayHaveArrived(change: Change, lost: Lost) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            losesAnswer(of: change, as: lost, in: fixture)
            #expect(try await isRepeated(fixture.offer(change).error))
            #expect(await fixture.cancel(change.id).result == .unconfirmed)

            fixture.manager.noteBackingStore(Data("second".utf8))
            #expect(try await fixture.onlyHere().isEmpty, "It is not known yet.")
            fixture.server.forgetRequests()
            fixture.server.answer { _ in lost == .unknown ? .offline : nil }
            let imported = change.with { $0.id = "imported"; $0.creation = .mayAlreadyExist }
            if lost == .notArrived {
                #expect(try await isRepeated(fixture.offer(imported).error))
                #expect(try await fixture.onlyHere().isEmpty)
                try await fixture.passAnHour()
            }
            let error = try await fixture.offer(imported).error

            #expect((error == nil) == (lost == .arrived))
            #expect(fixture.writes.isEmpty)
            #expect(try await fixture.onlyHere() == (lost == .notArrived ? [change.name] : []))
            #expect(try await fixture.actions().questions.map(\.situation) == (lost == .unknown ? [.unconfirmedUpload] : []))
        }

        /// An end of an import can arrive for a backing store which changed without one.
        @Test(arguments: files, [true, false])
        fileprivate func theEndOfAnImportKeepsACancelledUploadMacOSStillHas(change: Change, isKnownToMacOS: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            try await fixture.offerOfflineAndCancel(change)
            fixture.manager.noteBackingStore(Data("second".utf8))
            if !isKnownToMacOS { fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) } }

            await withCheckedContinuation { finished in fixture.provider.importDidFinish { finished.resume() } }

            #expect(try await fixture.onlyHere() == (isKnownToMacOS ? [change.name] : []))
            if isKnownToMacOS {
                #expect(try await isHeld(fixture.offer(change).error))
                #expect(fixture.writes.isEmpty)
            }
        }

        @Test(arguments: files)
        fileprivate func aCancelledUploadCanBeReleasedWhileMacOSHasNotOfferedTheItemsAgain(change: Change) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            try await fixture.offerOfflineAndCancel(change)
            fixture.manager.noteBackingStore(Data("second".utf8))

            #expect(try await fixture.upload(change.id) == .accepted)
            #expect(try await fixture.offer(change).error == nil)

            #expect(fixture.server.requests(method: "PUT").contains { $0.body == mine })
            try await fixture.expectOnlyHere([])
        }

        /// The user has not answered, or not been asked twice: the change stays held.
        @Test(arguments: files, [false, true])
        fileprivate func aHeldChangeStaysHeldWithANewBackingStore(change: Change, isImported: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(403, "Forbidden") : nil }
            #expect(try await fixture.offer(change).error != nil)
            #expect(try await fixture.actions().questions.count == 1)
            fixture.server.answer(with: nil)
            fixture.server.forgetRequests()

            fixture.manager.noteBackingStore(Data("second".utf8))
            #expect(try await fixture.actions().questions.map(\.itemIdentifier) == [change.id])
            let offered = isImported ? change.with { $0.id = "imported"; $0.creation = .mayAlreadyExist } : change
            #expect(try await fixture.offer(offered).error != nil)

            #expect(fixture.writes.isEmpty)
            #expect(try await fixture.actions().questions.map(\.itemIdentifier) == [offered.id])
        }

        @Test func whatAnImportDoesNotOfferIsGone() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            try await fixture.offerOfflineAndCancel(.newFile)
            fixture.manager.noteBackingStore(Data("second".utf8))

            #expect(fixture.manager.finishImport())

            try await fixture.expectOnlyHere([])
        }

        /// macOS keeps the file, and if the folder could not be removed after all, it is still canceled.
        @Test(arguments: files)
        fileprivate func aRemovedAccountLeavesItCancelledWithoutItsName(change: Change) async throws {
            var fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(change)

            try fixture.manager.eraseFailures()

            #expect(try fixture.count("SELECT count(*) FROM pendingDecision WHERE name <> '' OR path IS NOT NULL") == 0)
            fixture = try fixture.restarted()
            #expect(try await isHeld(fixture.offer(change).error))
            try await fixture.expectOnlyHere([change.name])
            #expect(fixture.writes.isEmpty)
        }

        // MARK: - The account

        /// Canceled on purpose, so nothing failed.
        @Test func theAppIsNotToldOfAFailure() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            try await fixture.offerOfflineAndCancel(.edit)
            let proxy = SyncStatusCapturingAppProxy()
            fixture.provider.app = proxy

            _ = try await fixture.offer(.edit)

            #expect(proxy.reportedSyncStatuses.last == "SYNC_FINISHED")
        }
    }

    /// Deletions that wait, and the rest of the queue.
    @Suite("The queue", .timeLimit(.minutes(10)))
    struct QueueTests {
        enum Deletion: CaseIterable {
            case rm, trash

            var operation: SyncOperationKind { self == .rm ? .delete : .modify }
        }

        private static let trashing = Change.edit.trashed.with { $0.contents = nil; $0.fields = .parentItemIdentifier }

        private func delete(_ deletion: Deletion, in fixture: UnknownItemFixture) async throws -> Answered {
            fixture.show(inTrash: deletion == .trash)
            if deletion == .trash { return try await fixture.offer(Self.trashing) }
            return await (nil, nil, nil, [], fixture.delete())
        }

        private func expectItIsBack(_ answer: Answered, _ deletion: Deletion) {
            if deletion == .rm {
                #expect((answer.error as? NSFileProviderError)?.code == .deletionRejected)
            } else {
                #expect(answer.error == nil && answer.name == "Report.txt" && answer.parent == folderID)
            }
        }

        @Test(arguments: Deletion.allCases, [false, true])
        func aWaitingDeletionIsCancelled(deletion: Deletion, restarts: Bool) async throws {
            var fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { _ in .offline }
            #expect(try await delete(deletion, in: fixture).error != nil)
            let waiting = try await fixture.actions().operations
            #expect(waiting.map(\.purpose) == [.deletion] && waiting.map(\.canBeCancelled) == [true])
            #expect(waiting.map(\.name) == ["Report.txt"])

            #expect(await fixture.cancel(reportID, deletion.operation).result == .cancelled)

            #expect(try await fixture.actions().operations.map(\.canBeCancelled) == [false], "It waits until macOS brings the item back.")
            #expect(try await fixture.onlyHere().isEmpty)
            if restarts { fixture = try fixture.restarted() }
            // Also without the server.
            fixture.server.answer { _ in .offline }
            try await expectItIsBack(delete(deletion, in: fixture), deletion)
            // Ends only after the answer, on purpose.
            while try fixture.count("SELECT COUNT(*) FROM pendingDecision") > 0 { try await Task.sleep(for: .milliseconds(5)) }
            fixture.server.answer(with: nil)
            #expect(fixture.writes.isEmpty)
            #expect(fixture.server["Folder/Report.txt"] != nil)
            #expect(try fixture.failures.isEmpty)
            #expect(try await fixture.actions().operations.isEmpty)

            // The user means it the next time.
            #expect(try await delete(deletion, in: fixture).error == nil)
            #expect(fixture.server["Folder/Report.txt"] == nil)
        }

        /// As after the database was replaced: the item must be looked up before it can be given back.
        @Test(arguments: Deletion.allCases, [false, true])
        func aCancelledDeletionOfAnUnknownItemIsNotCarriedOut(deletion: Deletion, isUnreachableFirst: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { _ in .offline }
            #expect(try await delete(deletion, in: fixture).error != nil)
            #expect(await fixture.cancel(reportID, deletion.operation).result == .cancelled)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DELETE FROM itemMetadata WHERE ocId = ?", arguments: [reportID]) }
            if isUnreachableFirst {
                let error = try await delete(deletion, in: fixture).error
                #expect(error != nil && (error as? NSFileProviderError)?.code != .noSuchItem, "macOS would delete the item.")
            }
            fixture.server.answer(with: nil)

            try await expectItIsBack(delete(deletion, in: fixture), deletion)

            #expect(fixture.writes.isEmpty)
            #expect(fixture.server["Folder/Report.txt"] != nil)
            #expect(try fixture.failures.isEmpty)
        }

        @Test func aCancelledDeletionOfAnItemTheServerNoLongerHasEnds() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { _ in .offline }
            #expect(try await delete(.rm, in: fixture).error != nil)
            #expect(await fixture.cancel(reportID, .delete).result == .cancelled)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DELETE FROM itemMetadata WHERE ocId = ?", arguments: [reportID]) }
            fixture.server.answer(with: nil)
            fixture.server["Folder/Report.txt"] = nil

            #expect(try await delete(.rm, in: fixture).error == nil)

            #expect(fixture.writes.isEmpty)
            // The mark ends after macOS has the answer. The time limit of the suite ends the wait.
            while try fixture.count("SELECT COUNT(*) FROM pendingDecision") > 0 { try await Task.sleep(for: .milliseconds(5)) }
        }

        /// macOS can ask for the queue as soon as it has the answer.
        @Test(arguments: [false, true])
        func anAnsweredDeletionDoesNotRun(isCancelled: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            if isCancelled {
                fixture.server.answer { _ in .offline }
                #expect(try await delete(.rm, in: fixture).error != nil)
                #expect(await fixture.cancel(reportID, .delete).result == .cancelled)
            }
            let provider = fixture.provider
            let isRunning: Bool = await UnknownItemFixture.waitForAnswer { answer in
                _ = provider.deleteItem(identifier: .init(reportID), baseVersion: .init(), request: NSFileProviderRequest()) { _ in
                    answer(provider.runningOperations.isRunning(reportID))
                }
            }
            #expect(!isRunning)
        }

        enum Lost: CaseIterable { case carriedOut, notCarriedOut, unknown }

        @Test(arguments: Deletion.allCases, Lost.allCases)
        func aDeletionWithoutAnAnswerIsLookedFor(deletion: Deletion, lost: Lost) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "DELETE" ? (lost == .carriedOut ? .lost : .init(status: 504)) : nil }
            #expect(try await delete(deletion, in: fixture).error != nil)
            // Refused at once the next time, which says nothing about the first.
            fixture.server.answer { _ in .offline }
            #expect(try await delete(deletion, in: fixture).error != nil)
            if lost != .unknown { fixture.server.answer(with: nil) }

            let cancellation = await fixture.cancel(reportID, deletion.operation)

            #expect(cancellation.result == (lost == .carriedOut ? .alreadyFinished : .unconfirmed))
            fixture.server.answer(with: nil)
            let answer = try await delete(deletion, in: fixture)
            if lost != .carriedOut {
                expectItIsBack(answer, deletion)
                #expect(fixture.server["Folder/Report.txt"] != nil)
            } else {
                #expect(answer.error == nil)
                #expect(fixture.server["Folder/Report.txt"] == nil)
            }
            #expect(try fixture.failures.isEmpty)
        }

        @Test(arguments: Deletion.allCases)
        func cancellingADeletionDoesNotWaitForASilentServer(deletion: Deletion) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "DELETE" ? .init(status: 504) : nil }
            #expect(try await delete(deletion, in: fixture).error != nil)
            fixture.server.answer(with: nil)
            fixture.provider.cancelPatience = .milliseconds(100)
            let silence = fixture.silence("PROPFIND")
            defer { silence.end() }

            #expect(try await fixture.cancelInTime(reportID, deletion.operation) == .unconfirmed)

            silence.end()
            try await expectItIsBack(delete(deletion, in: fixture), deletion)
            #expect(fixture.server["Folder/Report.txt"] != nil)
            #expect(fixture.server.requests(method: "DELETE").count == 1, "Nothing more is sent.")
        }

        @Test(arguments: Deletion.allCases)
        func aDeletionWithoutAnAnswerIsCancelledAnHourLater(deletion: Deletion) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "DELETE" ? .init(status: 504) : nil }
            #expect(try await delete(deletion, in: fixture).error != nil)
            fixture.server.answer(with: nil)
            try await fixture.passAnHour()

            #expect(await fixture.cancel(reportID, deletion.operation).result == .cancelled)

            try await expectItIsBack(delete(deletion, in: fixture), deletion)
        }

        @Test func onlyADeletionThatWaitsIsCancelled() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            #expect(await fixture.cancel(reportID, .delete).result == .alreadyFinished)
            #expect(await fixture.delete() == nil)
            #expect(await fixture.cancel(reportID, .delete).result == .alreadyFinished)
            #expect(try fixture.count("SELECT count(*) FROM pendingDecision") == 0)
        }

        /// The user changes the item that is back, so nothing refuses its next deletion.
        @Test func aChangeOfTheItemEndsACancelledDeletion() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { _ in .offline }
            _ = await fixture.delete()
            #expect(await fixture.cancel(reportID, .delete).result == .cancelled)
            fixture.server.answer(with: nil)

            #expect(try await fixture.offer(.edit).error == nil)

            #expect(fixture.server["Folder/Report.txt"]?.contents == mine)
            #expect(try fixture.count("SELECT count(*) FROM pendingDecision") == 0)
        }

        // MARK: - What the user decided survives a new backing store

        /// The backing store can be another one while macOS offers nothing again, and then macOS carries on with the deletion it had.
        @Test(arguments: Deletion.allCases, [false, true])
        func aCancelledDeletionSurvivesANewBackingStore(deletion: Deletion, ends: Bool) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            fixture.server.answer { _ in .offline }
            #expect(try await delete(deletion, in: fixture).error != nil)
            #expect(await fixture.cancel(reportID, deletion.operation).result == .cancelled)
            fixture.server.answer(with: nil)

            fixture.manager.noteBackingStore(Data("second".utf8))
            if ends { #expect(fixture.manager.finishImport()) }
            try await expectItIsBack(delete(deletion, in: fixture), deletion)

            #expect(fixture.writes.isEmpty)
            #expect(fixture.server["Folder/Report.txt"] != nil)
        }

        /// After an import macOS has no deletion to repeat, so the item has to be reported to come back.
        @Test func theItemOfACancelledDeletionIsReportedAgainAfterANewBackingStore() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("first".utf8))
            fixture.server.answer { _ in .offline }
            _ = await fixture.delete()
            #expect(await fixture.cancel(reportID, .delete).result == .cancelled)
            let report = try #require(fixture.manager.itemMetadata(ocId: reportID))
            #expect(fixture.manager.markReported([report]))
            let anchor = Date()

            fixture.manager.noteBackingStore(Data("second".utf8))

            let changes = try #require(fixture.manager.pendingWorkingSetChanges(since: anchor))
            #expect(changes.updated.map(\.ocId).contains(reportID))
        }

        @Test func aTrashedItemIsCancelledUnderTheNameMacOSShows() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            var trashed = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "Gone.d1798741929", account: fixture.manager.account)
            trashed.serverUrl = fixture.manager.account.trashUrl
            trashed.trashbinFileName = "Gone"
            fixture.manager.addItemMetadata(trashed)
            try await fixture.manager.database.writer.write { try UnsentEditRecord(itemIdentifier: "gone", offer: "offer").insert($0) }

            #expect(try fixture.manager.beginCancellation(ofItem: "gone") == .begun)

            let names = try await fixture.manager.database.writer.read { try String.fetchAll($0, sql: "SELECT name FROM pendingDecision") }
            #expect(names == ["Gone"])
        }

        /// A repair can have lost the mark of a deletion macOS still has.
        @Test(arguments: Deletion.allCases, [true, false])
        func aDeletionIsRefusedOnceWhileACancellationMayBeLost(deletion: Deletion, isImporting: Bool) async throws {
            var fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            awaitImport(isImporting: isImporting, in: fixture)
            fixture.provider.config.mayHaveLostCancelledDeletions = true
            defer { fixture.provider.config.mayHaveLostCancelledDeletions = false }

            try await expectItIsBack(delete(deletion, in: fixture), deletion)
            #expect(fixture.writes.isEmpty)
            // Noted only after the answer, on purpose.
            while !fixture.provider.config.wasGivenBack(reportID) { try await Task.sleep(for: .milliseconds(5)) }

            // Also in another process.
            fixture = try fixture.restarted()
            #expect(fixture.manager.isAwaitingImport)
            #expect(try await delete(deletion, in: fixture).error == nil)
            #expect(fixture.server["Folder/Report.txt"] == nil)
        }

        @Test(arguments: Deletion.allCases)
        func theEndOfTheImportEndsTheRefusals(deletion: Deletion) async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            awaitImport(isImporting: true, in: fixture)
            fixture.provider.config.mayHaveLostCancelledDeletions = true
            defer { fixture.provider.config.mayHaveLostCancelledDeletions = false }

            await withCheckedContinuation { finished in fixture.provider.importDidFinish { finished.resume() } }

            #expect(!fixture.provider.config.mayHaveLostCancelledDeletions)
            #expect(try await delete(deletion, in: fixture).error == nil)
            #expect(fixture.server["Folder/Report.txt"] == nil)
        }

        /// Cancelling such a move is not possible either: the server's version could replace the edit.
        @Test func aMoveToTheTrashWithAnUnsentEditIsNotGivenBack() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            awaitImport(isImporting: true, in: fixture)
            fixture.provider.config.mayHaveLostCancelledDeletions = true
            defer { fixture.provider.config.mayHaveLostCancelledDeletions = false }
            try fixture.manager.noteUnsentEdit(of: .init(
                operation: .init(kind: .modify, item: .init(reportID)), baseVersion: nil, contents: URL(filePath: "/dev/null"), progress: Progress(), server: ServerAccess(fixture.server.kit)
            ))

            _ = try await delete(.trash, in: fixture)

            #expect(fixture.server["Folder/Report.txt"] == nil)
        }

        private func awaitImport(isImporting: Bool, in fixture: UnknownItemFixture) {
            fixture.manager.noteBackingStore(Data("first".utf8))
            if isImporting {
                fixture.manager.noteBackingStore(Data("second".utf8))
            } else {
                _ = try? fixture.manager.awaitImport()
            }
        }

        @Test func eachRowSaysWhetherItCanBeCancelled() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { _ in .offline }
            _ = try await fixture.offer(.newFile)
            _ = try await fixture.offer(Change(id: "folder", name: "New folder", contents: nil, fields: .filename, creation: [], contentType: .folder))
            _ = try await fixture.offer(.edit.with { $0.contents = nil; $0.fields = .filename; $0.name = "Renamed.txt" })
            _ = await fixture.delete(otherID, baseVersion: Data("other-1".utf8))

            let operations = try await fixture.actions().operations

            let rows = Dictionary(uniqueKeysWithValues: operations.map { ($0.name, ($0.purpose, $0.canBeCancelled)) })
            #expect(rows["New.txt"]?.0 == .upload && rows["New.txt"]?.1 == true)
            #expect(rows["New folder"]?.0 == .change && rows["New folder"]?.1 == false)
            #expect(rows["Renamed.txt"]?.0 == .change && rows["Renamed.txt"]?.1 == false)
            #expect(rows["Other"]?.0 == .deletion && rows["Other"]?.1 == true)
            #expect(operations.count == 4)
            #expect(await (fixture.cancel("folder", .create).error as? CocoaError)?.code == .featureUnsupported)
            #expect(await (fixture.cancel(reportID).error as? CocoaError)?.code == .featureUnsupported)
        }

        @Test func aRunningUploadIsInTheQueueOnce() async throws {
            let fixture = try await UnknownItemFixture.withReport()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .init(status: 503) : nil }
            #expect(try await fixture.offer(.edit).error != nil)
            fixture.server.answer(with: nil)
            let during = OSAllocatedUnfairLock<[QueuedOperation]>(initialState: [])
            let provider = fixture.provider
            fixture.server.run { request in
                guard request.method == "PUT" else { return }
                provider.getPendingActions { actions in during.withLock { $0 = actions?.operations ?? [] } }
            }

            #expect(try await fixture.offer(.edit).error == nil)

            let running = during.withLock { $0 }
            #expect(running.map(\.itemIdentifier) == [reportID])
            #expect(running.map(\.purpose) == [.upload] && running.map(\.canBeCancelled) == [true])
            #expect(running.allSatisfy { $0.waitingSince == nil && $0.name == "Report.txt" && $0.path == "Folder/Report.txt" })
            #expect(try await fixture.actions().operations.isEmpty)
        }
    }
}
