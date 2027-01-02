//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import NextcloudKit
@testable import TestInterface
import os
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let notesID = UnknownItemFixture.identifier(43)
private let innerID = UnknownItemFixture.identifier(46)
private let deepID = UnknownItemFixture.identifier(47)
private let mine = Data("edited here".utf8)

/// A change as macOS offers it.
private struct Change {
    var id = reportID
    var name = "Report.txt"
    var parent = folderID
    var contents: Data? = mine
    var version = "v1"
    var fields: NSFileProviderItemFields = [.contents]
    /// Offered as a new item.
    var creation: NSFileProviderCreateItemOptions?
    var contentType = UTType.plainText

    static let report = Change()
    static let notes = Change(id: notesID, name: "Notes.txt")
    static let deep = Change(id: deepID, name: "Deep.txt", parent: innerID)
    static let newFile = Change(id: "new", name: "New.txt", creation: [])

    func with(_ change: (inout Change) throws -> Void) rethrows -> Change {
        var copy = self
        try change(&copy)
        return copy
    }

    /// macOS sends the date with what it repeats.
    var again: Change { with { $0.fields.insert(.lastUsedDate) } }
    /// The user put it in the Trash.
    var trashed: Change {
        with {
            $0.parent = NSFileProviderItemIdentifier.trashContainer.rawValue
            $0.fields = [.contents, .parentItemIdentifier]
        }
    }
}

private typealias Answered = (item: String?, name: String?, parent: String?, error: (any Error)?)

private extension UnknownItemFixture {
    /// `Folder` with `Report.txt`, `Notes.txt`, `Unedited.txt` and `Inner/Deep.txt`, all here.
    static func withEditedFiles() async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: true)
        fixture.server.setListsTrash()
        fixture.server.setChangesFolders()
        fixture.server["Folder/Notes.txt"] = .init(number: 43, etag: "v1", contents: Data("notes".utf8))
        fixture.server["Folder/Unedited.txt"] = .init(number: 44, etag: "v1", contents: Data("unedited".utf8))
        fixture.server["Other"] = .init(number: 45, directory: true, etag: "other-1")
        fixture.server["Folder/Inner"] = .init(number: 46, directory: true, etag: "inner-1")
        fixture.server["Folder/Inner/Deep.txt"] = .init(number: 47, etag: "v1", contents: Data("deep".utf8))
        for path in ["", "/Folder", "/Folder/Inner", "/Other"] {
            let listing = await Enumerator.readServerUrl(
                fixture.server.account.davFilesUrl + path, account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock()
            )
            try #require(listing.error == nil)
        }
        fixture.setUp()
        return fixture
    }

    private func setUp() {
        manager.setMaterializationStates([folderID, innerID].map { (ocId: $0, downloaded: nil, visitedDirectory: true) }
            + [reportID, notesID, deepID, UnknownItemFixture.identifier(44)].map { (ocId: $0, downloaded: true, visitedDirectory: nil) })
        show(inTrash: false)
    }

    func show(inTrash: Bool) {
        provider.locateItem = { identifier in URL(filePath: "/CloudStorage/Test/\(inTrash ? ".Trash/" : "")\(identifier.rawValue)") }
    }

    func restarted() throws -> UnknownItemFixture {
        let next = try UnknownItemFixture(restarting: self)
        next.show(inTrash: false)
        return next
    }

    /// macOS interrupts the call at its first request.
    func offerAndCancel(_ change: Change) async throws -> (any Error)? {
        let call = OSAllocatedUnfairLock<Progress?>(uncheckedState: nil)
        server.run { _ in
            while call.withLock({ $0 }) == nil { await Task.yield() }
            call.withLock { $0 }?.cancel()
        }
        defer { server.run(beforeAnswer: nil) }
        return try await offer(change) { progress in call.withLock { $0 = progress } }.error
    }

    func offer(_ change: Change, started: @escaping (Progress) -> Void = { _ in }) async throws -> Answered {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try change.contents?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let template = ItemTemplate(change.id, change.name, in: .init(change.parent), contentType: change.contentType)
        let contents = change.contents == nil ? nil : url
        return await Self.waitForAnswer { answer in
            let completion: @Sendable (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void = { item, _, _, error in
                answer((item?.itemIdentifier.rawValue, item?.filename, item?.parentItemIdentifier.rawValue, error))
            }
            if let options = change.creation {
                started(provider.createItem(basedOn: template, fields: change.fields, contents: contents, options: options, request: NSFileProviderRequest(), completionHandler: completion))
            } else {
                started(provider.modifyItem(
                    template, baseVersion: .init(contentVersion: Data(change.version.utf8), metadataVersion: Data()), changedFields: change.fields, contents: contents,
                    request: NSFileProviderRequest(), completionHandler: completion
                ))
            }
        }
    }

    /// macOS repeats what passes.
    func offerUntilSettled(_ change: Change, listing: Bool = true) async throws -> Answered {
        var answer = try await offer(change)
        for _ in 0 ..< 5 where isRepeated(answer.error) {
            if listing { try await search() }
            answer = try await offer(change)
        }
        return answer
    }

    /// Somebody deletes it, and it goes to the server's trash.
    func deleteOnServer(_ path: String) async throws {
        let (_, _, error) = await server.kit.delete(remotePath: server.account.davFilesUrl + "/" + path, account: server.account, options: .init(), taskHandler: { _ in })
        try #require(error == .success)
    }

    func restoreOnServer() async throws {
        let account = server.account
        let trash = await server.kit.listingTrashAsync(showHiddenFiles: true, account: account.ncKitAccount)
        for name in trash.items?.map(\.fileName) ?? [] {
            let restored = await server.kit.restoreFromTrash(filename: name, account: account, options: .init(), taskHandler: { _ in })
            try #require(restored.error == .success)
        }
    }

    /// macOS asks what changed on the server.
    @discardableResult func search() async throws -> [String] {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(timeIntervalSinceNow: -60), storeIdentity: manager.storeIdentity))
        return try await observer.identifiers()
    }

    /// What macOS hears since the last time.
    func changes(after anchor: NSFileProviderSyncAnchor?) async throws -> (parents: [String: String], anchor: NSFileProviderSyncAnchor?) {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: anchor ?? Enumerator.syncAnchor(at: Date(timeIntervalSinceNow: -60), storeIdentity: manager.storeIdentity))
        return (Dictionary(observer.changedItems.map { ($0.itemIdentifier.rawValue, $0.parentItemIdentifier.rawValue) }, uniquingKeysWith: { $1 }), observer.finishes.last?.anchor)
    }

    func questions() async throws -> [PendingQuestion] {
        let actions: PendingActions? = await Self.waitForAnswer { answer in provider.getPendingActions { answer($0) } }
        return try #require(actions).questions
    }

    func question(about id: String = reportID) async throws -> PendingQuestion {
        try #require(try await questions().first { $0.itemIdentifier == id })
    }

    func answer(_ choice: QuestionChoice, about id: String = reportID, revision: Int? = nil) async throws -> (result: QuestionAnswer, error: (any Error)?) {
        let question = try await question(about: id)
        return await Self.waitForAnswer { answer in
            provider.answerQuestion(withIdentifier: id, revision: revision ?? question.revision, choice: choice) { answer(($0, $1)) }
        }
    }

    func allowUpload(of change: Change = .report) async throws -> Answered {
        let answer = try await answer(.uploadAgain, about: change.id)
        #expect(answer.result == .accepted && answer.error == nil)
        return try await offer(change.again)
    }

    var writes: [String] {
        server.requests.map(\.method).filter { !["GET", "PROPFIND", "SEARCH"].contains($0) }
    }

    /// Every file the server has in its folders, by path.
    var files: [String: Data] {
        let paths = ["Folder/Report.txt", "Folder/Report (conflicted copy).txt", "Folder/Report 2.txt", "Folder/Notes.txt", "Folder/Inner/Deep.txt", "Folder/New.txt", "Other/Report.txt", "Other/Report (conflicted copy).txt", "Folder (restored)/Report.txt", "Folder (restored)/Report (conflicted copy).txt"]
        return Dictionary(uniqueKeysWithValues: paths.compactMap { path in server[path].map { (path, $0.contents) } })
    }

    var failures: [SyncFailureKind] {
        get throws { try manager.openFailures().failures.filter { $0.operation != .scan }.map(\.kind) }
    }
}

/// Whether a held edit was ever in the list without its question.
private final class FailureWithoutQuestion: TransactionObserver, Sendable {
    let wasSeen = OSAllocatedUnfairLock(initialState: false)

    func observes(eventsOfKind _: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with _: DatabaseEvent) {}
    func databaseDidRollback(_: Database) {}

    func databaseDidCommit(_ db: Database) {
        let isAlone = try? Bool.fetchOne(db, sql: """
        SELECT EXISTS (SELECT 1 FROM openFailure WHERE kind = ? AND itemIdentifier NOT IN (SELECT itemIdentifier FROM pendingDecision))
        """, arguments: [SyncFailureKind.deletedOnServer.rawValue])
        if isAlone == true { wasSeen.withLock { $0 = true } }
    }
}

private func isHeld(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .cannotSynchronize
}

private func isRepeated(_ error: (any Error)?) -> Bool {
    (error as? CocoaError)?.code == .fileWriteUnknown || (error as? NSFileProviderError)?.code == .serverUnreachable
}

private func isExcluded(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .excludedFromSync
}

@Suite("What the server has in place of a change")
struct ServerFindingTests {
    typealias Place = ServerFinding.Place
    typealias Search = ServerFinding.Search

    @Test(arguments: [
        (Place.free, Search.missing, Place.taken(byItem: true), Search.found, ServerFinding.deleted(.item)),
        // Somebody created the folder again.
        (.free, .missing, .taken(byItem: false), .missing, .deleted(.item)),
        (.free, .missing, .free, .missing, .deleted(.folder)),
        (.taken(byItem: false), .missing, .taken(byItem: true), .found, .replaced),
        (.free, .new, .free, .missing, .deleted(.folder)),
        (.free, .new, .taken(byItem: true), .found, .available),
        (.free, .new, .taken(byItem: false), .missing, .available),
        (.taken(byItem: false), .new, .taken(byItem: true), .found, .replaced),
        (.taken(byItem: true), .found, .taken(byItem: true), .found, .there),
        (.free, .found, .taken(byItem: true), .found, .there),
        (.taken(byItem: false), .found, .taken(byItem: true), .found, .there),
        (.free, .missing, .free, .found, .unknown),
        (.unknown, .missing, .free, .missing, .unknown),
        (.free, .unknown, .free, .missing, .unknown),
        (.free, .missing, .unknown, .missing, .unknown),
        (.free, .missing, .free, .unknown, .unknown)
    ])
    func onlyConfirmedAnswersMeanADeletion(place: Place, item: Search, folderPlace: Place, folder: Search, expected: ServerFinding) async {
        #expect(await ServerFinding.finding(place: place, item: { item }, folderPlace: { folderPlace }, folder: { folder }) == expected)
    }
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    /// Changed here, deleted on the server.
    @Suite("Deleted on the server")
    struct DeletedOnServerTests {
        enum Deleted: CaseIterable {
            case file, folder, folderInFolder

            var path: String { self == .file ? "Folder/Report.txt" : "Folder" }
            fileprivate var change: Change { self == .folderInFolder ? .deep : .report }
            var situation: QuestionSituation { self == .file ? .fileDeletedThere : .folderDeletedThere }
            var filePath: String { self == .folderInFolder ? "Folder/Inner/Deep.txt" : "Folder/Report.txt" }
        }

        private func fixture(_ deleted: Deleted, offering changes: [Change]? = nil) async throws -> UnknownItemFixture {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            try await fixture.deleteOnServer(deleted.path)
            for change in changes ?? [deleted.change] {
                #expect(try await isHeld(fixture.offerUntilSettled(change).error))
            }
            return fixture
        }

        // MARK: - Asking

        @Test(arguments: Deleted.allCases, [false, true])
        func anEditWaitsForTheUser(deleted: Deleted, isEmptied: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer(deleted.path)
            if isEmptied { fixture.server.emptyTrash() }

            #expect(try await isHeld(fixture.offerUntilSettled(deleted.change).error))

            let question = try await fixture.question(about: deleted.change.id)
            #expect(question.situation == deleted.situation)
            #expect(question.name == deleted.change.name && question.path == deleted.filePath)
            #expect(question.heldDigest != nil)
            #expect(try fixture.failures == [.deletedOnServer], "It counts as not uploaded.")
            #expect(fixture.files[deleted.filePath] == nil)
            #expect(!fixture.writes.contains("MKCOL"))
            #expect(fixture.manager.itemMetadata(ocId: deleted.change.id)?.hasPendingUpload == true)
        }

        /// No listing told its file ID.
        @Test(arguments: [Deleted.file, .folder])
        func anEditOfAFileCreatedHereWaitsToo(deleted: Deleted) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            let created = try #require(try await fixture.offer(.newFile).item)
            #expect(fixture.manager.itemMetadata(ocId: created)?.fileId == "")
            let edit = Change.newFile.with {
                $0.id = created
                $0.creation = nil
                $0.contents = Data("edited again".utf8)
                $0.version = fixture.server["Folder/New.txt"]!.etag
            }
            try await fixture.deleteOnServer(deleted == .file ? "Folder/New.txt" : "Folder")

            #expect(try await isHeld(fixture.offerUntilSettled(edit, listing: false).error))
            #expect(try await fixture.question(about: created).situation == deleted.situation)
            #expect(try await fixture.allowUpload(of: edit).error == nil)
            #expect(fixture.files["Folder/New.txt"] == edit.contents)
        }

        /// The folder stays here, with what is in it.
        @Test func theFolderOfAWaitingEditIsNotReportedAsDeleted() async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            for _ in 0 ..< 3 {
                #expect(try await !fixture.search().contains("deleted " + folderID))
            }
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted == false)
        }

        @Test(arguments: [false, true])
        func anUnchangedEditIsAnsweredFromTheQuestion(restarts: Bool) async throws {
            var fixture = try await fixture(.folder)
            defer { fixture.finish() }
            let question = try await fixture.question()
            if restarts { fixture = try fixture.restarted() }
            let requests = fixture.server.requests.count

            #expect(try await isHeld(fixture.offer(.report.again).error))

            #expect(fixture.server.requests.count == requests)
            #expect(try await fixture.questions().map(\.revision) == [question.revision])
        }

        @Test func aQuestionThatCannotBeStoredHoldsNothing() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder/Report.txt")
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON pendingDecision BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
            for _ in 0 ..< 3 { #expect(try await isRepeated(fixture.offer(.report).error)) }
            #expect(fixture.files["Folder/Report.txt"] == nil)
        }

        /// Only the latest contents can be uploaded.
        @Test func severalEditsLeaveOneQuestion() async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            let first = try await fixture.question()
            let latest = Change.report.with { $0.contents = Data("edited twice".utf8) }

            #expect(try await isHeld(fixture.offerUntilSettled(latest).error))

            #expect(try await fixture.questions().count == 1)
            #expect(try await fixture.answer(.uploadAgain, revision: first.revision).result == .changed)
            #expect(try await isHeld(fixture.offer(latest).error))
            #expect(fixture.files["Folder/Report.txt"] == nil)
            #expect(try await fixture.allowUpload(of: latest).error == nil)
            #expect(fixture.files["Folder/Report.txt"] == latest.contents)
        }

        /// Out of the deleted folder, for example.
        @Test(arguments: [Change.report.with { $0.name = "Renamed.txt"; $0.fields = [.contents, .filename] }, .report.with { $0.parent = UnknownItemFixture.identifier(45); $0.fields = [.contents, .parentItemIdentifier] }])
        fileprivate func anotherPlaceReplacesTheQuestion(change: Change) async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            let first = try await fixture.question()

            #expect(try await isHeld(fixture.offerUntilSettled(change).error))

            let next = try await fixture.question()
            #expect(next.revision > first.revision)
            let isMoved = change.parent != folderID
            #expect(next.situation == (isMoved ? .fileDeletedThere : .folderDeletedThere))
            let answer = try await fixture.allowUpload(of: change)
            #expect(answer.error == nil && answer.name == change.name)
            #expect(fixture.server[(isMoved ? "Other/" : "Folder/") + change.name]?.contents == mine)
            #expect((fixture.server["Folder"] == nil) == isMoved)
        }

        @Test(arguments: ["Folder/Renamed.txt", "Other/Report.txt"])
        func anEditFollowsAFileThatWasOnlyMoved(place: String) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.server.move("Folder/Report.txt", to: place)

            _ = try await fixture.offerUntilSettled(.report)

            #expect(fixture.server[place]?.contents == mine)
            #expect(fixture.server["Folder/Report.txt"] == nil)
            #expect(try await fixture.questions().isEmpty)
        }

        enum Doubt: CaseIterable {
            case offline, unavailable, pathIsAPage, searchFails, searchIsAPage, searchIsTruncated, folderIsAPage, notFoundPage
        }

        @Test(arguments: Doubt.allCases, [Deleted.file, .folder])
        func nothingFollowsFromAnAnswerThatDoesNotTell(doubt: Doubt, deleted: Deleted) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer(deleted.path)
            fixture.server.answer { request in
                let readsFile = request.method == "PROPFIND" && request.path.hasSuffix("/Report.txt")
                let readsFolder = request.method == "PROPFIND" && request.path.hasSuffix("/Folder")
                return switch doubt {
                    case .offline: .offline
                    case .unavailable: DAVServerMock.davError(503, "ServiceUnavailable")
                    case .pathIsAPage where readsFile: .page(200)
                    case .notFoundPage where readsFile: .page(404)
                    case .folderIsAPage where readsFolder: .page(200)
                    case .searchFails where request.method == "SEARCH": DAVServerMock.davError(503, "ServiceUnavailable")
                    case .searchIsAPage where request.method == "SEARCH": .page(200)
                    case .searchIsTruncated where request.method == "SEARCH": .init(status: 207, body: Data(#"<d:multistatus xmlns:d="DAV:">"#.utf8))
                    default: nil
                }
            }

            for _ in 0 ..< 3 { #expect(try await isRepeated(fixture.offer(.report).error)) }

            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.files["Folder/Report.txt"] == nil)
            fixture.server.answer(with: nil)
            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))
        }

        // MARK: - Upload Again

        @Test(arguments: Deleted.allCases, [false, true])
        func uploadingAgainCreatesTheFileOnce(deleted: Deleted, restarts: Bool) async throws {
            var fixture = try await fixture(deleted)
            defer { fixture.finish() }
            #expect(try await fixture.answer(.uploadAgain, about: deleted.change.id).result == .accepted)
            if restarts { fixture = try fixture.restarted() }

            let answer = try await fixture.offer(deleted.change.again)

            #expect(answer.error == nil)
            let created = try #require(fixture.server[deleted.filePath])
            #expect(created.contents == mine)
            #expect(answer.item == created.ocId && answer.name == deleted.change.name)
            #expect(answer.parent == fixture.server[(deleted.filePath as NSString).deletingLastPathComponent]?.ocId)
            #expect(fixture.server.requests(method: "PUT").last?.headers["If-None-Match"] == "*")
            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.failures.isEmpty)

            let puts = fixture.server.requests(method: "PUT").count
            try await fixture.search()
            #expect(try fixture.manager.openFailures().totalCount == 0)
            #expect(fixture.server.requests(method: "PUT").count == puts)
            #expect(fixture.manager.itemMetadata(ocId: created.ocId)?.deleted == false)
        }

        @Test func anEditIsUploadedOnlyWithAnAnswerForIt() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            #expect(try await fixture.answer(.uploadAgain).result == .accepted)
            let later = Change.report.with { $0.contents = Data("later".utf8) }

            #expect(try await isHeld(fixture.offerUntilSettled(later).error))

            #expect(fixture.files["Folder/Report.txt"] == nil)
        }

        @Test func withoutTheServerTheQuestionStays() async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            let question = try await fixture.question()
            fixture.server.answer { _ in .offline }

            let answer = try await fixture.answer(.uploadAgain)

            #expect(answer.result == .failed && answer.error != nil)
            fixture.server.answer(with: nil)
            #expect(try await isHeld(fixture.offer(.report.again).error))
            #expect(try await fixture.question().revision == question.revision)
            #expect(fixture.server["Folder"] == nil)
        }

        @Test func anAnswerFailsWhileTheItemIsInUse() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            try #require(fixture.manager.transfers.beginItemModification(ocId: reportID))
            #expect(try await fixture.answer(.uploadAgain).result == .failed)
            fixture.manager.transfers.endItemModification(ocId: reportID)
            #expect(try await fixture.allowUpload().error == nil)
        }

        /// The connection breaks after the answer. macOS repeats the edit, and nobody is asked again.
        @Test func aPermissionSurvivesAFailureThatPasses() async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            #expect(try await fixture.answer(.uploadAgain).result == .accepted)
            for method in ["PROPFIND", "MKCOL", "PUT"] {
                fixture.server.answer { $0.method == method ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
                if method == "PUT" { fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(423, "Locked") : nil } }
                #expect(try await isRepeated(fixture.offer(.report.again).error), "\(method)")
                #expect(try await fixture.questions().isEmpty, "Nothing is left to decide.")
                #expect(try fixture.failures.count == 1 && fixture.failures != [.deletedOnServer])
            }
            fixture.server.answer(with: nil)

            #expect(try await fixture.offer(.report.again).error == nil)
            #expect(fixture.files == ["Folder/Report.txt": mine])
            #expect(try await fixture.questions().isEmpty)
        }

        /// What somebody changed on the server after the question.
        @Test func aFileThatIsBackGetsTheEdit() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            try await fixture.restoreOnServer()

            var answer = try await fixture.allowUpload()
            if isRepeated(answer.error) { answer = try await fixture.offerUntilSettled(.report) }

            #expect(answer.error == nil && answer.item == reportID)
            #expect(fixture.files["Folder/Report.txt"] == mine)
            #expect(try await fixture.questions().isEmpty)
        }

        /// The attempt left it as a new file, and created the folder. Nextcloud restores a folder whose name is taken under another one.
        @Test(arguments: [507, 423], ["Folder/Report.txt", "Folder (restored)/Report.txt", "Other/Report.txt"].flatMap { [($0, false), ($0, true)] })
        func aFileThatIsBackAfterAFailedAttemptIsNotNew(status: Int, back: (path: String, isChanged: Bool)) async throws {
            let isFolderBack = back.path.contains("restored")
            let fixture = try await fixture(isFolderBack ? .folder : .file)
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .init(status: status) : nil }
            #expect(try await fixture.allowUpload().error != nil)
            fixture.server.answer(with: nil)
            let theirs = back.isChanged ? Data("theirs".utf8) : Data("server".utf8)
            if isFolderBack {
                fixture.server["Folder (restored)"] = .init(number: 41, directory: true, etag: "restored")
            }
            fixture.server[back.path] = .init(number: 42, etag: back.isChanged ? "v2" : "v1", contents: theirs)
            fixture.server[""]?.etag = "root-2"

            #expect(try await fixture.offerUntilSettled(.report.again).error == nil)

            #expect(fixture.server[back.path]?.contents == (back.isChanged ? theirs : mine))
            let reports = fixture.files.filter { $0.key.contains("Report") }
            #expect(reports.count == (back.isChanged ? 2 : 1), "\(reports.keys)")
            #expect(!back.isChanged || reports.values.contains(mine))
            #expect(try await fixture.questions().map(\.situation) == (back.isChanged ? [.changedOnBothSides] : []))
        }

        /// Somebody deleted the folder the attempt created, and restored the old one in its place.
        @Test(arguments: [false, true])
        func aFolderThatIsBackAfterAFailedAttemptTakesTheEdit(isChanged: Bool) async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .init(status: 507) : nil }
            #expect(try await fixture.allowUpload().error != nil)
            fixture.server.answer(with: nil)
            try await fixture.search()
            // macOS heard of the folder the attempt created.
            let inNewFolder = try Change.report.again.with { $0.parent = try #require(fixture.server["Folder"]).ocId }
            fixture.server["Folder"] = nil
            try await fixture.restoreOnServer()
            if isChanged {
                fixture.server["Folder/Report.txt"]?.etag = "v2"
                fixture.server["Folder/Report.txt"]?.contents = Data("theirs".utf8)
            }

            #expect(try await fixture.offerUntilSettled(inNewFolder).error == nil)

            #expect(fixture.files["Folder/Report.txt"] == (isChanged ? Data("theirs".utf8) : mine))
            #expect(fixture.files["Folder/Report (conflicted copy).txt"] == (isChanged ? mine : nil))
            #expect(try await fixture.questions().map(\.situation) == (isChanged ? [.changedOnBothSides] : []))
        }

        @Test func aChangedFileThatIsBackIsAConflict() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            let theirs = Data("theirs".utf8)
            fixture.server["Folder/Report.txt"] = .init(number: 42, etag: "v2", contents: theirs)

            var answer = try await fixture.allowUpload()
            if isRepeated(answer.error) { answer = try await fixture.offerUntilSettled(.report) }

            #expect(answer.error == nil)
            #expect(fixture.files["Folder/Report.txt"] == theirs)
            #expect(fixture.files["Folder/Report (conflicted copy).txt"] == mine)
            #expect(try await fixture.question().situation == .changedOnBothSides)
        }

        /// Nothing is overwritten, and both are asked about.
        @Test(arguments: [false, true])
        func anotherFileWithTheNameIsAConflict(restarts: Bool) async throws {
            var fixture = try await fixture(.file)
            defer { fixture.finish() }
            let theirs = Data("theirs".utf8)
            fixture.server["Folder/Report.txt"] = .init(number: 77, etag: "new", contents: theirs)
            if restarts {
                #expect(try await fixture.answer(.uploadAgain).result == .accepted)
                // The process ends after the upload and before macOS is answered.
                try await fixture.manager.database.writer.write {
                    try $0.execute(sql: "CREATE TRIGGER ended BEFORE UPDATE OF deleted ON itemMetadata BEGIN SELECT RAISE(ABORT, 'ended'); END")
                }
                #expect(try await isRepeated(fixture.offer(.report.again).error))
                fixture = try fixture.restarted()
                try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER ended") }
            } else {
                #expect(try await fixture.answer(.uploadAgain).result == .accepted)
            }

            let answer = try await fixture.offer(.report.again)

            #expect(answer.error == nil && answer.name == "Report (conflicted copy).txt")
            #expect(fixture.files == ["Folder/Report.txt": theirs, "Folder/Report (conflicted copy).txt": mine, "Folder/Notes.txt": Data("notes".utf8), "Folder/Inner/Deep.txt": Data("deep".utf8)])
            let question = try #require(try await fixture.questions().first)
            #expect(question.situation == .changedOnBothSides)
            #expect(question.itemIdentifier == UnknownItemFixture.identifier(77) && question.keptCopy?.itemIdentifier == answer.item)
            #expect(try await fixture.questions().count == 1)
            #expect(try fixture.failures.isEmpty)
        }

        @Test func anotherFileWithTheSameContentsIsTheEdit() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            fixture.server["Folder/Report.txt"] = .init(number: 77, etag: "new", contents: mine)
            let puts = fixture.server.requests(method: "PUT").count

            let answer = try await fixture.allowUpload()

            #expect(answer.error == nil && answer.item == UnknownItemFixture.identifier(77))
            #expect(fixture.server.requests(method: "PUT").count == puts)
            #expect(try await fixture.questions().isEmpty)
        }

        /// The new folder is used, also if somebody creates it at the same moment.
        @Test(arguments: [false, true])
        func aFolderSomebodyCreatedAgainIsUsed(atTheSameMoment: Bool) async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            let theirs = DAVServerMock.Entry(number: 78, directory: true, etag: "theirs")
            if atTheSameMoment {
                fixture.server.run { [server = fixture.server] in if $0.method == "MKCOL", server["Folder"] == nil { server["Folder"] = theirs } }
            } else {
                fixture.server["Folder"] = theirs
            }

            let answer = try await fixture.allowUpload()

            #expect(answer.error == nil && answer.parent == theirs.ocId)
            #expect(fixture.server["Folder"]?.number == 78)
            #expect(fixture.files == ["Folder/Report.txt": mine])
        }

        /// The process ends after each step.
        enum Step: CaseIterable {
            case answered, folderCreated, folderRecorded, uploadPrepared, uploadBegun, uploadArrived, uploadRecorded
        }

        /// How macOS offers what is uploaded again.
        enum Offered: CaseIterable {
            case edit, newFile, editAsNewFile

            fileprivate var change: Change {
                switch self {
                    case .edit: .report.again
                    case .newFile: .newFile
                    case .editAsNewFile: .report.with { $0.creation = .deletionConflicted }
                }
            }
        }

        @Test(arguments: Step.allCases, Offered.allCases)
        func aCrashLeavesOneFileAndOneFolder(after step: Step, offered: Offered) async throws {
            let change = offered.change
            let path = "Folder/" + change.name
            var fixture = try await fixture(.folder)
            defer { fixture.finish() }
            if offered != .edit {
                #expect(try await isHeld(fixture.offerUntilSettled(change, listing: false).error))
            }
            #expect(try await fixture.answer(.uploadAgain, about: change.id).result == .accepted)
            let writer = fixture.manager.database.writer
            var unanswered: Task<Answered, any Error>?
            func interrupt(at method: String, arrives: Bool) async throws {
                let isInterrupted = OSAllocatedUnfairLock(initialState: false)
                fixture.server.run { [server = fixture.server] request in
                    guard request.method == method, request.path.hasSuffix(method == "MKCOL" ? "/Folder" : "/" + change.name) else { return }
                    if arrives { server[method == "MKCOL" ? "Folder" : path] = .init(number: 9900, directory: method == "MKCOL", etag: "arrived", contents: request.body) }
                    isInterrupted.withLock { $0 = true }
                }
                // A creation that hangs keeps its reservation in this process, so there the connection breaks before the process ends.
                fixture.server.answer { $0.method == method ? (offered == .edit || method != "PUT" ? .unanswered : .offline) : nil }
                unanswered = Task { [fixture] in try await fixture.offer(change) }
                for _ in 0 ..< 6000 where !isInterrupted.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
                try #require(isInterrupted.withLock { $0 })
            }
            func refuse(_ event: String) async throws {
                try await writer.write { try $0.execute(sql: "CREATE TRIGGER ended BEFORE \(event) BEGIN SELECT RAISE(ABORT, 'ended'); END") }
                _ = try await fixture.offer(change)
            }
            switch step {
                case .answered: break
                case .folderCreated: try await interrupt(at: "MKCOL", arrives: true)
                // The row of the edit cannot become a new file.
                case .folderRecorded where offered == .edit: try await refuse("UPDATE OF status ON itemMetadata WHEN NEW.status = \(Status.uploadConflictCopy.rawValue)")
                case .uploadPrepared where offered == .edit: try await refuse("UPDATE OF session ON itemMetadata WHEN NEW.session LIKE 'stage-conflict-copy%'")
                case .folderRecorded, .uploadPrepared: try await refuse("INSERT ON pendingCreateUpload")
                case .uploadBegun: try await interrupt(at: "PUT", arrives: false)
                case .uploadArrived: try await interrupt(at: "PUT", arrives: true)
                case .uploadRecorded: try await refuse("DELETE ON openFailure")
            }
            let interrupted = fixture
            // The reservation of a call that hangs ends with its process.
            interrupted.manager.transfers.endItemModification(ocId: reportID)
            fixture = try fixture.restarted()
            fixture.server.run(beforeAnswer: nil)
            fixture.server.answer(with: nil)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER IF EXISTS ended") }

            let answer = try await fixture.offerUntilSettled(change, listing: false)

            #expect(answer.error == nil)
            #expect(answer.item == fixture.server[path]?.ocId)
            #expect(fixture.files == [path: mine])
            #expect(try await fixture.questions().filter { $0.itemIdentifier == change.id }.isEmpty)
            #expect(try offered == .newFile || fixture.failures.isEmpty)
            unanswered?.cancel()
            _ = interrupted
        }

        /// The process ends right after the new folder is recorded. macOS still has to learn that the other edit is in it.
        @Test func theOtherEditsAreReportedInTheNewFolderAfterACrash() async throws {
            var fixture = try await fixture(.folder, offering: [.report, .notes])
            defer { fixture.finish() }
            var (parents, anchor) = try await fixture.changes(after: nil)
            for _ in 0 ..< 20 where !parents.isEmpty {
                // An anchor has the time, and what changed at the same moment is told again.
                try await Task.sleep(for: .milliseconds(100))
                (parents, anchor) = try await fixture.changes(after: anchor)
            }
            try #require(parents.isEmpty, "macOS has everything, so nothing is told again by itself.")
            #expect(try await fixture.answer(.uploadAgain).result == .accepted)
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: """
                CREATE TRIGGER ended BEFORE UPDATE OF reportedRevision ON itemMetadata
                WHEN NEW.reportedRevision = 0 AND EXISTS (SELECT 1 FROM itemMetadata WHERE fileName = 'Folder' AND deleted = 0 AND ocId != '\(folderID)')
                BEGIN SELECT RAISE(ABORT, 'ended'); END
                """)
            }
            fixture.server.answer { $0.method == "PUT" ? .offline : nil }
            #expect(try await fixture.offer(.report.again).error != nil)
            fixture = try fixture.restarted()
            fixture.server.answer(with: nil)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER ended") }

            #expect(try await fixture.offerUntilSettled(.report.again, listing: false).error == nil)

            var heard: [String] = []
            for _ in 0 ..< 3 {
                let changes = try await fixture.changes(after: anchor)
                anchor = changes.anchor
                heard += changes.parents[notesID].map { [$0] } ?? []
            }
            #expect(try heard.last == #require(fixture.server["Folder"]).ocId, "\(heard)")
        }

        /// A search during the creation tells macOS the old folder once more, and then the process ends before anything else is stored.
        @Test func theOtherEditsAreReportedInTheNewFolderAfterASearchAndACrash() async throws {
            var fixture = try await fixture(.folder, offering: [.report, .notes])
            defer { fixture.finish() }
            var (parents, anchor) = try await fixture.changes(after: nil)
            for _ in 0 ..< 20 where !parents.isEmpty {
                try await Task.sleep(for: .milliseconds(100))
                (parents, anchor) = try await fixture.changes(after: anchor)
            }
            try #require(parents.isEmpty)
            #expect(try await fixture.answer(.uploadAgain).result == .accepted)
            let known = OSAllocatedUnfairLock(initialState: anchor)
            fixture.server.run { [fixture] request in
                guard request.method == "MKCOL" else { return }
                for _ in 0 ..< 20 {
                    guard let changes = try? await fixture.changes(after: known.withLock({ $0 })) else { return }
                    known.withLock { $0 = changes.anchor }
                    if changes.parents.isEmpty { return }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: """
                CREATE TRIGGER ended BEFORE UPDATE OF reportedRevision ON itemMetadata
                WHEN NEW.reportedRevision = 0 AND EXISTS (SELECT 1 FROM itemMetadata WHERE fileName = 'Folder' AND deleted = 0 AND ocId != '\(folderID)')
                BEGIN SELECT RAISE(ABORT, 'ended'); END
                """)
            }
            fixture.server.answer { $0.method == "PUT" ? .offline : nil }
            #expect(try await fixture.offer(.report.again).error != nil)
            fixture.server.run(beforeAnswer: nil)
            anchor = known.withLock { $0 }
            fixture = try fixture.restarted()
            fixture.server.answer(with: nil)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER ended") }

            #expect(try await fixture.offerUntilSettled(.report.again, listing: false).error == nil)

            var heard: [String] = []
            for _ in 0 ..< 3 {
                let changes = try await fixture.changes(after: anchor)
                anchor = changes.anchor
                heard += changes.parents[notesID].map { [$0] } ?? []
            }
            #expect(try heard.last == #require(fixture.server["Folder"]).ocId, "\(heard)")
        }

        /// One is uploaded, one discarded, and one still waits.
        @Test func anAnswerDecidesAboutOneFile() async throws {
            let fixture = try await fixture(.folder, offering: [.report, .notes, .deep])
            defer { fixture.finish() }
            #expect(try await fixture.questions().count == 3)

            #expect(try await fixture.allowUpload().error == nil)

            #expect(try await Set(fixture.questions().map(\.itemIdentifier)) == [notesID, deepID])
            #expect(fixture.files == ["Folder/Report.txt": mine])
            for _ in 0 ..< 2 {
                let reported = try await fixture.search()
                #expect(!reported.contains("deleted " + notesID) && !reported.contains("deleted " + deepID))
            }
            #expect(try fixture.manager.openFailures().failures.allSatisfy { $0.operation == .modify }, "The search can read the new folder.")
            #expect(try await isHeld(fixture.offerUntilSettled(.notes.with { $0.parent = fixture.server["Folder"]!.ocId }).error))

            #expect(try await fixture.answer(.discard, about: notesID).result == .accepted)
            fixture.show(inTrash: true)
            #expect(try await isExcluded(fixture.offerUntilSettled(.notes.trashed).error))
            #expect(await fixture.delete(notesID) == nil)

            #expect(try await fixture.questions().map(\.itemIdentifier) == [deepID])
            #expect(fixture.manager.itemMetadata(ocId: deepID)?.hasPendingUpload == true)
            #expect(fixture.files == ["Folder/Report.txt": mine])
        }

        // MARK: - Discard

        /// Alone in the server's trash, in a folder there, or nowhere.
        @Test(arguments: Deleted.allCases, [false, true])
        func aDiscardedEditStaysOnlyInTheTrashOfThisMac(deleted: Deleted, isEmptied: Bool) async throws {
            let fixture = try await fixture(deleted)
            defer { fixture.finish() }
            if isEmptied { fixture.server.emptyTrash() }
            let writes = fixture.writes
            #expect(try await fixture.answer(.discard, about: deleted.change.id).result == .accepted)
            #expect(try await fixture.questions().count == 1, "The app has not put it in the Trash yet.")

            fixture.show(inTrash: true)
            #expect(try await isExcluded(fixture.offerUntilSettled(deleted.change.trashed).error))
            #expect(await fixture.delete(deleted.change.id) == nil)

            #expect(fixture.writes == writes)
            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.failures.isEmpty)
            #expect(fixture.manager.itemMetadata(ocId: deleted.change.id)?.hasPendingUpload != true)
            if deleted == .folder {
                #expect(try await fixture.search().contains("deleted " + folderID), "Nothing here needs it anymore.")
            }
        }

        @Test func anOldRevisionDiscardsNothing() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            let revision = try await fixture.question().revision
            #expect(try await fixture.answer(.discard, revision: revision - 1).result == .changed)
            #expect(try await fixture.answer(.tryAgain).result == .failed)
            #expect(try await fixture.question().revision == revision)
        }

        // MARK: - Ends by itself

        @Test(arguments: [Deleted.file, .folder], [false, true])
        func aQuestionEndsWhenTheServerHasItAgain(deleted: Deleted, isChanged: Bool) async throws {
            let fixture = try await fixture(deleted)
            defer { fixture.finish() }
            let signals = OSAllocatedUnfairLock(initialState: 0)
            fixture.provider.repeatHeldChanges = { signals.withLock { $0 += 1 } }
            await fixture.provider.settleQuestionsAboutDeletions()
            #expect(signals.withLock { $0 } == 0)
            #expect(try await fixture.questions().count == 1)

            try await fixture.restoreOnServer()
            if isChanged {
                fixture.server["Folder/Report.txt"]?.etag = "v2"
                fixture.server["Folder/Report.txt"]?.contents = Data("theirs".utf8)
            }
            try await fixture.search()
            await fixture.provider.settleQuestionsAboutDeletions()

            #expect(try await fixture.questions().isEmpty)
            #expect(signals.withLock { $0 } == 1)
            #expect(try await fixture.offerUntilSettled(.report).error == nil)
            #expect(fixture.files["Folder/Report.txt"] == (isChanged ? Data("theirs".utf8) : mine))
            #expect(fixture.files["Folder/Report (conflicted copy).txt"] == (isChanged ? mine : nil))
            await fixture.provider.settleQuestionsAboutDeletions()
            #expect(signals.withLock { $0 } == 1)
        }

        private struct NotSignalled: Error {}

        /// Otherwise it stays only on this Mac, because macOS repeats no edit it holds.
        @Test(arguments: [false, true])
        func macOSIsToldUntilItHeardThatTheFileIsBack(restarts: Bool) async throws {
            var fixture = try await fixture(.file)
            defer { fixture.finish() }
            let signals = OSAllocatedUnfairLock(initialState: 0)
            fixture.provider.repeatHeldChanges = {
                signals.withLock { $0 += 1 }
                throw NotSignalled()
            }
            try await fixture.restoreOnServer()
            try await fixture.search()
            await fixture.provider.settleQuestionsAboutDeletions()
            #expect(try await fixture.questions().isEmpty)
            #expect(signals.withLock { $0 } == 1)

            if restarts { fixture = try fixture.restarted() }
            fixture.provider.repeatHeldChanges = { signals.withLock { $0 += 1 } }
            for _ in 0 ..< 3 { await fixture.provider.settleQuestionsAboutDeletions() }

            #expect(signals.withLock { $0 } == 2, "Again, and only once when it worked.")
            #expect(try await fixture.offerUntilSettled(.report).error == nil)
            #expect(fixture.files["Folder/Report.txt"] == mine)
            #expect(try fixture.failures.isEmpty)
        }

        /// The user saves or answers while the server is asked for the folder.
        @Test(arguments: [false, true])
        func onlyTheQuestionThatWasLookedAtEnds(isAnswered: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder")
            #expect(try await isHeld(fixture.offerUntilSettled(.newFile, listing: false).error))
            let revision = try await fixture.question(about: "new").revision
            try await fixture.restoreOnServer()
            let (reached, reach) = AsyncStream.makeStream(of: Void.self)
            let isAsked = OSAllocatedUnfairLock(initialState: false)
            let (allowed, allow) = AsyncStream.makeStream(of: Void.self)
            fixture.server.run { request in
                guard request.path.hasSuffix("/Folder"), !isAsked.withLock({ wasAsked in
                    defer { wasAsked = true }
                    return wasAsked
                }) else { return }
                reach.yield()
                for await _ in allowed { break }
            }
            let settling = Task { [provider = fixture.provider] in await provider.settleQuestionsAboutDeletions() }
            for await _ in reached { break }
            if isAnswered {
                #expect(try await fixture.answer(.uploadAgain, about: "new").result == .accepted)
            } else {
                try await fixture.deleteOnServer("Folder")
                #expect(try await isHeld(fixture.offerUntilSettled(.newFile.with { $0.contents = Data("later".utf8) }, listing: false).error))
                try await fixture.restoreOnServer()
            }
            allow.yield()
            await settling.value
            fixture.server.run(beforeAnswer: nil)

            let kept = try fixture.manager.questionsAboutDeletions().map(\.question)
            #expect(kept.count == 1)
            #expect(isAnswered ? kept.first?.allowsUploadAgain == true : kept.first?.revision != revision)
        }

        /// `rm`, or Delete Immediately.
        @Test(arguments: Deleted.allCases)
        func deletingTheFileHereEndsTheQuestion(deleted: Deleted) async throws {
            let fixture = try await fixture(deleted)
            defer { fixture.finish() }
            #expect(await fixture.delete(deleted.change.id) == nil)
            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.failures.isEmpty)
        }

        // MARK: - New items

        /// - `known`: the search did not see yet that the folder is gone. `reported`: macOS knows, and offers the file all the same.
        enum Knowledge: CaseIterable { case known, reported }

        @Test(arguments: Knowledge.allCases)
        func aNewFileInADeletedFolderWaits(knowledge: Knowledge) async throws {
            var fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder")
            if knowledge == .reported {
                fixture.manager.deleteItemMetadata(ocId: folderID)
            }

            #expect(try await isHeld(fixture.offerUntilSettled(.newFile, listing: false).error))
            #expect(try await fixture.question(about: "new").situation == .folderDeletedThere)
            #expect(fixture.server["Folder"] == nil)
            if knowledge == .known {
                #expect(try await !fixture.search().contains("deleted " + folderID), "It is not in its folder on the server, but here.")
            }
            fixture = try fixture.restarted()
            #expect(try await isHeld(fixture.offer(.newFile).error))

            let answer = try await fixture.allowUpload(of: .newFile)

            #expect(answer.error == nil)
            #expect(answer.parent == fixture.server["Folder"]?.ocId)
            #expect(fixture.files == ["Folder/New.txt": mine])
            #expect(try await fixture.questions().isEmpty)
        }

        /// A server that refuses it for another reason says nothing about its folder.
        @Test func aNewFileInAFolderThatIsThereIsNoQuestion() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(423, "Locked") : nil }
            #expect(try await isRepeated(fixture.offer(.newFile).error))
            #expect(try await fixture.questions().isEmpty)
        }

        @Test func aNewFileIsOfferedAgainWhenItsFolderIsBack() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            let signals = OSAllocatedUnfairLock(initialState: 0)
            fixture.provider.repeatHeldChanges = { signals.withLock { $0 += 1 } }
            try await fixture.deleteOnServer("Folder")
            _ = try await fixture.offerUntilSettled(.newFile, listing: false)
            await fixture.provider.settleQuestionsAboutDeletions()
            #expect(try await fixture.questions().count == 1)

            try await fixture.restoreOnServer()
            await fixture.provider.settleQuestionsAboutDeletions()

            #expect(try await fixture.questions().isEmpty && signals.withLock { $0 } == 1)
            #expect(try await fixture.offer(.newFile).error == nil)
            #expect(fixture.files["Folder/New.txt"] == mine)
        }

        /// As a file of Office that locks a document, or one on the ignore list.
        @Test(arguments: ["~$Report.docx", "ignored.tmp"])
        func whatIsNeverUploadedIsNoQuestion(name: String) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.tmp"], log: FileProviderLogMock())
            try await fixture.deleteOnServer("Folder")
            fixture.manager.deleteItemMetadata(ocId: folderID)

            #expect(try await isExcluded(fixture.offer(.newFile.with { $0.name = name }).error))
            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.server["Folder"] == nil)
        }

        /// The user puts its folder in the Trash.
        @Test func aNewFileThatIsInTheTrashNowIsOfferedAgain() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            let signals = OSAllocatedUnfairLock(initialState: 0)
            fixture.provider.repeatHeldChanges = { signals.withLock { $0 += 1 } }
            try await fixture.deleteOnServer("Folder")
            #expect(try await isHeld(fixture.offerUntilSettled(.newFile, listing: false).error))

            fixture.show(inTrash: true)
            await fixture.provider.settleQuestionsAboutDeletions()

            #expect(try await fixture.questions().isEmpty && signals.withLock { $0 } == 1)
            #expect(try fixture.failures == [.deletedOnServer], "It is listed until macOS offers it.")
        }

        /// The upload was recorded, the process ended, and somebody deleted the new file. The answer was for the upload before.
        @Test(arguments: [Offered.edit, .editAsNewFile])
        func anAnswerCountsForOneUpload(offered: Offered) async throws {
            var fixture = try await fixture(.file)
            defer { fixture.finish() }
            if offered == .editAsNewFile { #expect(try await isHeld(fixture.offer(offered.change).error)) }
            #expect(try await fixture.answer(.uploadAgain).result == .accepted)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "CREATE TRIGGER ended BEFORE DELETE ON openFailure BEGIN SELECT RAISE(ABORT, 'ended'); END") }
            _ = try await fixture.offer(offered.change)
            try #require(fixture.files["Folder/Report.txt"] == mine)
            fixture = try fixture.restarted()
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER ended") }
            try await fixture.deleteOnServer("Folder/Report.txt")
            // macOS also takes the deletion of the item the edit was made in.
            var anchor: NSFileProviderSyncAnchor?
            for _ in 0 ..< 3 { anchor = try await fixture.changes(after: anchor).anchor }

            #expect(try await isHeld(fixture.offerUntilSettled(offered.change).error))

            #expect(fixture.files["Folder/Report.txt"] == nil)
            #expect(try await fixture.questions().map(\.situation) == [.fileDeletedThere])
            #expect(try await fixture.allowUpload(of: offered.change).error == nil)
            #expect(fixture.files["Folder/Report.txt"] == mine)
        }

        /// The file is back while the edit of it waits as a new one, before or after the answer. Both stay, and the user is asked about them.
        @Test(arguments: ["Folder/Report.txt", "Other/Report.txt"], [false, true])
        func anEditOfferedAsANewFileMeetsItsFileAgain(path: String, isAnswered: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            let signals = OSAllocatedUnfairLock(initialState: 0)
            fixture.provider.repeatHeldChanges = { signals.withLock { $0 += 1 } }
            try await fixture.deleteOnServer("Folder/Report.txt")
            let change = Change.report.with { $0.creation = .deletionConflicted }
            #expect(try await isHeld(fixture.offer(change).error))
            fixture.server[path] = .init(number: 42, etag: "v1", contents: Data("server".utf8))

            if isAnswered {
                #expect(try await fixture.answer(.uploadAgain).result == .accepted)
            } else {
                await fixture.provider.settleQuestionsAboutDeletions()
                #expect(try await fixture.questions().isEmpty && signals.withLock { $0 } == 1)
            }
            let answer = try await fixture.offerUntilSettled(change)

            #expect(answer.error == nil && answer.name == "Report (conflicted copy).txt")
            let copy = (path as NSString).deletingLastPathComponent + "/Report (conflicted copy).txt"
            #expect(fixture.files.filter { $0.key.contains("Report") } == [path: Data("server".utf8), copy: mine])
            #expect(try await fixture.questions().map(\.situation) == [.changedOnBothSides])
            #expect(try fixture.failures.isEmpty)
        }

        /// Somebody has the same contents in it, so nothing is left to upload or to ask.
        @Test func anEditOfferedAsANewFileThatIsInItsFileAlreadyIsDone() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            let change = Change.report.with { $0.creation = .deletionConflicted }
            #expect(try await isHeld(fixture.offer(change).error))
            fixture.server["Folder/Report.txt"] = .init(number: 42, etag: "v2", contents: mine)
            await fixture.provider.settleQuestionsAboutDeletions()
            let puts = fixture.server.requests(method: "PUT").count

            let answer = try await fixture.offerUntilSettled(change, listing: false)

            #expect(answer.error == nil && answer.item == reportID)
            #expect(fixture.server.requests(method: "PUT").count == puts)
            let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            #expect(!row.deleted && !row.hasPendingUpload && row.downloaded && row.etag == "v2")
            #expect(try await fixture.questions().isEmpty)
        }

        /// macOS sent the edit first, so its row waits. Left like that, its folder could never be deleted here.
        @Test func anEditUploadedAsANewFileWaitsNoLonger() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            let change = Change.report.with { $0.creation = .deletionConflicted }
            #expect(try await isHeld(fixture.offer(change).error))
            #expect(try await fixture.allowUpload(of: change).error == nil)
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload != true)

            try await fixture.deleteOnServer("Folder")
            for _ in 0 ..< 3 { try await fixture.search() }
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted != false)
        }

        /// macOS deletes the folder here because the server did, and creates it again for what is in it.
        @Test func macOSDoesNotBringADeletedFolderBackByItself() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder")
            let folder = Change(id: folderID, name: "Folder", parent: NSFileProviderItemIdentifier.rootContainer.rawValue, contents: nil, creation: .deletionConflicted, contentType: .folder)

            #expect(try await isHeld(fixture.offer(folder).error))
            #expect(fixture.server["Folder"] == nil)
            #expect(try await fixture.allowUpload(of: folder).error == nil)
            #expect(fixture.server["Folder"] != nil)
        }

        /// The same for an edited file. The server has the folder.
        @Test func anEditOfferedAsANewFileWaitsToo() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder/Report.txt")
            let change = Change.report.with { $0.creation = .deletionConflicted }

            #expect(try await isHeld(fixture.offer(change).error))
            #expect(try await fixture.question().situation == .fileDeletedThere)
            #expect(try await fixture.allowUpload(of: change).error == nil)
            #expect(fixture.files["Folder/Report.txt"] == mine)
        }

        /// macOS can offer the edit as a new file before a search reports the deletion, or after. Its question is about that new file.
        @Test(arguments: [false, true])
        func theQuestionOutlivesTheReportedDeletion(isReportedBefore: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            var anchor = try await fixture.changes(after: nil).anchor
            try await fixture.deleteOnServer("Folder/Report.txt")
            if isReportedBefore { anchor = try await fixture.changes(after: anchor).anchor }
            let change = Change.report.with { $0.creation = .deletionConflicted }
            #expect(try await isHeld(fixture.offer(change).error))

            for _ in 0 ..< 3 { anchor = try await fixture.changes(after: anchor).anchor }

            #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)
            #expect(try await fixture.question().situation == .fileDeletedThere)
            #expect(try fixture.failures == [.deletedOnServer])
        }

        /// The server refuses the allowed upload for another reason, and then macOS hears of the deletion.
        @Test(arguments: [507, 403])
        func anAllowedUploadThatWasRefusedOutlivesTheReportedDeletion(status: Int) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            var anchor = try await fixture.changes(after: nil).anchor
            try await fixture.deleteOnServer("Folder/Report.txt")
            let change = Change.report.with { $0.creation = .deletionConflicted }
            #expect(try await isHeld(fixture.offer(change).error))
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(status, "Refused") : nil }
            #expect(try await fixture.allowUpload(of: change).error != nil)
            let refused = try fixture.failures
            #expect(refused.count == 1 && refused != [.deletedOnServer])

            for _ in 0 ..< 3 { anchor = try await fixture.changes(after: anchor).anchor }

            #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)
            #expect(try fixture.failures == refused)
            // The answer still counts, or the refusal is the question now.
            let isAsked = try await !fixture.questions().isEmpty
            #expect(try fixture.manager.mayUploadAgain(reportID) || isAsked)
        }

        /// The server has the file again, or another one with its name. Neither is a reason to upload what stays on this Mac.
        @Test(arguments: ["~$Report.docx", "Package.pages"], [42, 77])
        func whatIsNeverUploadedIsNotKeptBesideAnotherFile(name: String, number: Int) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.tmp"], log: FileProviderLogMock())
            try await fixture.deleteOnServer("Folder/Report.txt")
            fixture.server["Folder/" + name] = .init(number: number, etag: "theirs", contents: Data("theirs".utf8))
            let change = Change.report.with {
                $0.name = name
                $0.creation = .deletionConflicted
                if name.hasSuffix(".pages") { $0.contentType = .package }
            }

            #expect(try await isExcluded(fixture.offer(change).error))

            #expect(fixture.server.requests(method: "PUT").isEmpty)
            #expect(try await fixture.questions().isEmpty)
        }

        /// macOS sends an edit as a change, as a new file or as both, one after the other.
        enum Offers: CaseIterable {
            case change, newFile, changeThenNewFile, changeOfUnknownItem

            fileprivate var changes: [Change] {
                let newFile = Change.report.with { $0.creation = .deletionConflicted }
                return switch self {
                    case .change, .changeOfUnknownItem: [.report]
                    case .newFile: [newFile]
                    case .changeThenNewFile: [.report, newFile]
                }
            }
        }

        /// The ignore list only keeps new files from being uploaded. Excluded without an answer, the edit would be in no list, and only on this Mac.
        @Test(arguments: Offers.allCases, Deleted.allCases.filter { $0 != .folderInFolder })
        func anEditWithAnIgnoredNameWaitsForTheUser(offers: Offers, deleted: Deleted) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["Report*.txt"], log: FileProviderLogMock())
            try await fixture.deleteOnServer(deleted.path)
            if offers == .changeOfUnknownItem { fixture.manager.deleteItemMetadata(ocId: reportID) }

            for change in offers.changes {
                #expect(try await isHeld(fixture.offerUntilSettled(change).error))
                #expect(try await fixture.questions().map(\.situation) == [deleted.situation])
                #expect(try fixture.failures == [.deletedOnServer])
            }

            #expect(try await fixture.allowUpload(of: offers.changes.last!).error == nil)
            #expect(fixture.files["Folder/Report.txt"] == mine)
            #expect(try await fixture.questions().isEmpty)
        }

        /// The server has it again with other contents, or another file with its name.
        @Test(arguments: [42, 77])
        func anEditWithAnIgnoredNameIsKeptBesideAnotherFile(number: Int) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["Report*.txt"], log: FileProviderLogMock())
            fixture.server["Folder/Report.txt"] = .init(number: number, etag: "theirs", contents: Data("theirs".utf8))

            #expect(try await fixture.offerUntilSettled(.report.with { $0.creation = .deletionConflicted }).error == nil)

            #expect(fixture.files["Folder/Report.txt"] == Data("theirs".utf8))
            #expect(fixture.files["Folder/Report (conflicted copy).txt"] == mine)
            #expect(try await fixture.questions().map(\.situation) == [.changedOnBothSides])
        }

        /// macOS made its identifier, so the server never had it.
        @Test func aNewFileWithAnIgnoredNameIsExcludedAsBefore() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["New.txt"], log: FileProviderLogMock())
            let change = Change.newFile.with {
                $0.id = "__fp/fs/docID(60)"
                $0.creation = .deletionConflicted
            }

            #expect(try await isExcluded(fixture.offer(change).error))
            #expect(try await fixture.questions().isEmpty)
        }

        // MARK: - An edit that exists only here stays listed

        /// macOS took the deletion of the file.
        private func fixtureWithoutRowOfADeletedFile() async throws -> UnknownItemFixture {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            var anchor = try await fixture.changes(after: nil).anchor
            try await fixture.deleteOnServer("Folder/Report.txt")
            for _ in 0 ..< 3 { anchor = try await fixture.changes(after: anchor).anchor }
            #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)
            return fixture
        }

        /// The edit came after that, so it has no row.
        private func fixtureWithEditWithoutRow(_ deleted: Deleted) async throws -> UnknownItemFixture {
            let fixture = try await fixtureWithoutRowOfADeletedFile()
            if deleted == .folder { try await fixture.deleteOnServer("Folder") }
            #expect(try await isHeld(fixture.offerUntilSettled(.report, listing: false).error))
            #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)
            return fixture
        }

        /// macOS sends only the new place, and deletes the file with the edit if the answer is that there is no such item.
        @Test(arguments: ["Trash", "name", "folder"], [false, true])
        func aChangeWithoutTheEditDoesNotRemoveItOnceTheQuestionIsOver(changed: String, folderIsBack: Bool) async throws {
            let fixture = try await fixtureWithEditWithoutRow(.folder)
            defer { fixture.finish() }
            if folderIsBack { fixture.server["Folder"] = .init(number: 41, directory: true, etag: "back") }
            fixture.show(inTrash: changed == "Trash")
            let change = Change.report.with {
                $0.contents = nil
                $0.fields = changed == "name" ? [.filename] : [.parentItemIdentifier]
                if changed == "name" { $0.name = "Renamed.txt" }
                if changed != "name" { $0.parent = changed == "Trash" ? NSFileProviderItemIdentifier.trashContainer.rawValue : UnknownItemFixture.identifier(45) }
            }

            for _ in 0 ..< 4 {
                #expect(try await (fixture.offer(change).error as? NSFileProviderError)?.code != .noSuchItem)
                await fixture.provider.settleQuestionsAboutDeletions()
                await fixture.provider.forgetItemsDeletedHere()
                #expect(try fixture.failures == [.deletedOnServer], "The edit is only here, so it stays listed.")
            }
        }

        /// How the last offer of an edit can have ended.
        enum LastOffer: CaseIterable {
            case unreachable, unexpected, refusedLogin, forbidden, noRoom, signedOut, cancelled
        }

        private func offer(_ change: Change, endingAs end: LastOffer, in fixture: UnknownItemFixture) async throws {
            let account = fixture.provider.ncAccount
            switch end {
                case .unreachable: fixture.server.answer { _ in .offline }
                case .unexpected: fixture.server.answer { _ in .init(status: 500) }
                case .refusedLogin: fixture.server.answer { _ in DAVServerMock.davError(401, "NotAuthenticated") }
                case .forbidden: fixture.server.answer { _ in DAVServerMock.davError(403, "Forbidden") }
                case .noRoom: fixture.server.answer { _ in DAVServerMock.davError(507, "InsufficientStorage") }
                case .signedOut: fixture.provider.ncAccount = nil
                case .cancelled:
                    let error = try await fixture.offerAndCancel(change)
                    #expect((error as? CocoaError)?.code == .userCancelled)
                    return
            }
            #expect(try await fixture.offer(change).error != nil)
            fixture.server.answer(with: nil)
            fixture.provider.ncAccount = account
        }

        /// Whatever an attempt ended with, macOS is never told that the item is missing, and the edit is in the list.
        ///
        /// - Parameter hadQuestion: Whether an earlier version of the edit was held with its question, which the later one ended.
        @Test(arguments: LastOffer.allCases, [false, true])
        func anEditIsNeverReportedAsMissingWhateverBecameOfItsLastOffer(end: LastOffer, hadQuestion: Bool) async throws {
            for restarts in [false, true] {
                let context: Comment = "\(end), restarts: \(restarts)"
                var fixture = hadQuestion ? try await fixtureWithEditWithoutRow(.file) : try await fixtureWithoutRowOfADeletedFile()
                defer { fixture.finish() }
                try await offer(.report.with { $0.contents = Data("saved again".utf8) }, endingAs: end, in: fixture)
                if restarts { fixture = try fixture.restarted() }

                for changed in ["Trash", "name", "folder"] {
                    fixture.show(inTrash: changed == "Trash")
                    let change = Change.report.with {
                        $0.contents = nil
                        $0.fields = changed == "name" ? [.filename] : [.parentItemIdentifier]
                        if changed == "name" { $0.name = "Renamed.txt" }
                        if changed != "name" { $0.parent = changed == "Trash" ? NSFileProviderItemIdentifier.trashContainer.rawValue : UnknownItemFixture.identifier(45) }
                    }
                    #expect(try await isHeld(fixture.offer(change).error), context)
                    await fixture.provider.settleQuestionsAboutDeletions()
                    await fixture.provider.forgetItemsDeletedHere()
                    #expect(try !fixture.failures.isEmpty, context)
                }
            }
        }

        /// The user saves the file once more while it is held, and macOS interrupts that upload.
        @Test(arguments: [nil, NSFileProviderCreateItemOptions.deletionConflicted] as [NSFileProviderCreateItemOptions?])
        func aCancelledOfferLeavesTheEditListed(creation: NSFileProviderCreateItemOptions?) async throws {
            let fixture = try await fixtureWithoutRowOfADeletedFile()
            defer { fixture.finish() }
            #expect(try await isHeld(fixture.offerUntilSettled(.report.with { $0.creation = creation }, listing: false).error))

            let error = try await fixture.offerAndCancel(.report.with { $0.contents = Data("saved again".utf8) })

            #expect((error as? CocoaError)?.code == .userCancelled)
            #expect(try fixture.failures == [.deletedOnServer])
        }

        /// The user deletes the file. macOS has it as a new one, so nothing tells that the item the edit was made in is gone.
        @Test(arguments: [false, true])
        func aNewFileDeletedHereLeavesNothingWaiting(isAfterAFailure: Bool) async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))
            let change = Change.report.with { $0.creation = .deletionConflicted }
            #expect(try await isHeld(fixture.offer(change).error))
            if isAfterAFailure {
                fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
                #expect(try await fixture.allowUpload(of: change).error != nil)
                fixture.server.answer(with: nil)
            }
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }

            await fixture.provider.forgetItemsDeletedHere()

            try await expectNothingWaiting(in: fixture)
        }

        /// The row of the edit became a copy, whose upload nobody confirmed. Discarded, it is over also if the copy arrived.
        @Test(arguments: [false, true])
        func aDiscardedCopyLeavesNothingWaiting(hasArrived: Bool) async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))
            #expect(try await fixture.answer(.uploadAgain).result == .accepted)
            fixture.server.answer { $0.method == "PUT" ? .init(status: 504) : nil }
            #expect(try await isHeld(fixture.offer(.report.again).error))
            fixture.server.answer(with: nil)
            try #require(fixture.manager.itemMetadata(ocId: reportID)?.isPendingConflictCopy == true)
            if hasArrived { fixture.server["Folder/Report.txt"] = .init(number: 9800, etag: "arrived", contents: mine) }
            fixture.show(inTrash: true)

            #expect(try await isExcluded(fixture.offer(.report.with { $0.creation = .deletionConflicted }.trashed).error))

            if hasArrived { #expect(try await fixture.search().contains(UnknownItemFixture.identifier(9800)), "It is a file like any other.") }
            try await expectNothingWaiting(in: fixture)
        }

        /// macOS must repeat what could not be stored, or the row would wait for good.
        @Test func aDiscardThatCannotBeStoredIsRepeated() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))
            let change = Change.report.with { $0.creation = .deletionConflicted }.trashed
            fixture.show(inTrash: true)
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER refuse BEFORE UPDATE ON itemMetadata BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
            #expect(try await isRepeated(fixture.offer(change).error))

            try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER refuse") }
            #expect(try await isExcluded(fixture.offer(change).error))
            try await expectNothingWaiting(in: fixture)
        }

        /// Otherwise the answer to a later change could not say that there is an edit.
        @Test func anEditThatCannotBeRecordedIsNotSent() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON unsentEdit BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
            #expect(try await isRepeated(fixture.offer(.report).error))
            #expect(fixture.writes.isEmpty)

            try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER refuse") }
            #expect(try await fixture.offer(.report).error == nil)
            #expect(!fixture.manager.hasUnsentEdit(reportID))
        }

        /// The user saved again while the first upload ran.
        @Test func anEarlierUploadDoesNotEndALaterEdit() throws {
            let manager = DatabaseTestSuites.makeManager()
            func offer() -> OfferedChange {
                .init(operation: .init(kind: .modify, item: .init(reportID)), baseVersion: nil, contents: URL(filePath: "/dev/null"), progress: Progress(), server: ServerAccess(DAVServerMock().kit))
            }
            let first = offer(), second = offer()
            try manager.noteUnsentEdit(of: first)
            try manager.noteUnsentEdit(of: second)
            try manager.settleUnsentEdit(of: first)
            #expect(manager.hasUnsentEdit(reportID))
            try manager.settleUnsentEdit(of: second)
            #expect(!manager.hasUnsentEdit(reportID))
        }

        /// The user deletes a folder with a held edit in it. The server changed the folder, so it comes back without the edit.
        @Test(arguments: [false, true])
        func anEditEndsWithTheFolderTheUserDeletes(isRefused: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(403, "Forbidden") : nil }
            #expect(try await isHeld(fixture.offer(.report).error))
            fixture.server.answer(with: nil)
            if isRefused {
                fixture.server["Folder/Theirs.txt"] = .init(number: 9900, etag: "theirs", contents: Data("theirs".utf8))
                fixture.server["Folder"]?.etag = "changed"
            }

            let error = await fixture.delete(folderID, baseVersion: Data("folder-1".utf8))

            #expect((error as? NSFileProviderError)?.code == (isRefused ? .deletionRejected : nil))
            // macOS restores the file without its contents.
            if isRefused { fixture.provider.requestContents = { _ in throw CocoaError(.ubiquitousFileUnavailable) } } else { fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) } }
            await fixture.provider.forgetItemsDeletedHere()
            #expect(!fixture.manager.hasUnsentEdit(reportID))
            #expect(try fixture.failures.isEmpty)
            #expect(try fixture.manager.questions().allSatisfy { $0.itemIdentifier != reportID })
        }

        /// Until the import ended, macOS lacking an old identifier is no deletion.
        @Test(arguments: [false, true])
        func aQuestionOutlivesWhatMacOSLacksDuringAnImport(asksForContents: Bool) async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            fixture.manager.noteBackingStore(Data("one".utf8))
            fixture.manager.noteBackingStore(Data("two".utf8))
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }
            fixture.provider.requestContents = { _ in throw NSFileProviderError(.noSuchItem) }

            if asksForContents {
                let offer = fixture.manager.unsentEdit(of: reportID)?.offer
                #expect(await !fixture.provider.askForEdit(ofItem: reportID, offer: offer, in: fixture.manager))
            } else {
                await fixture.provider.forgetItemsDeletedHere()
            }

            #expect(fixture.manager.hasUnsentEdit(reportID))
            #expect(try fixture.manager.questions().contains { $0.itemIdentifier == reportID })

            #expect(fixture.manager.finishImport())
            await fixture.provider.forgetItemsDeletedHere()
            #expect(!fixture.manager.hasUnsentEdit(reportID))
        }

        /// Its identifiers belong to files of the account. Another backing store does not end it: it can change while macOS keeps the edit under the same identifier.
        @Test(arguments: ["removed", "another backing store"])
        func theRecordEndsWithTheAccountAndNotWithTheBackingStore(end: String) throws {
            let manager = DatabaseTestSuites.makeManager()
            manager.noteBackingStore(Data("one".utf8))
            try manager.noteUnsentEdit(of: .init(operation: .init(kind: .modify, item: .init(reportID)), baseVersion: nil, contents: URL(filePath: "/dev/null"), progress: Progress(), server: ServerAccess(DAVServerMock().kit)))
            if end == "removed" { try manager.eraseFailures() } else { manager.noteBackingStore(Data("two".utf8)) }
            #expect(manager.hasUnsentEdit(reportID) == (end != "removed"))
        }

        // MARK: - What ends an edit

        private func deleteFolderHere(isRefused: Bool, in fixture: UnknownItemFixture) async {
            let version = fixture.server["Folder"]?.etag ?? ""
            if isRefused {
                fixture.server["Folder/Theirs.txt"] = .init(number: 9900, etag: "theirs", contents: Data("theirs".utf8))
                fixture.server["Folder"]?.etag = "changed"
            }
            let error = await fixture.delete(folderID, baseVersion: Data(version.utf8))
            #expect((error as? NSFileProviderError)?.code == (isRefused ? .deletionRejected : nil))
        }

        /// Why an edit is only here. Signed out, nothing marks its row.
        enum OnlyHere: CaseIterable { case deletedThere, forbidden, signedOut }

        /// The user moves the file to another folder and deletes the former one. The row still names that one.
        @Test(arguments: OnlyHere.allCases, [false, true])
        func anEditMovedOutOfAFolderOutlivesTheFolder(reason: OnlyHere, isRefused: Bool) async throws {
            let fixture = reason == .deletedThere ? try await fixture(.file) : try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            let account = fixture.provider.ncAccount
            let moved = Change.report.with {
                $0.parent = UnknownItemFixture.identifier(45)
                $0.fields = [.contents, .parentItemIdentifier]
            }
            if reason == .forbidden { fixture.server.answer { ["PUT", "MOVE"].contains($0.method) ? DAVServerMock.davError(403, "Forbidden") : nil } }
            if reason == .signedOut { fixture.provider.ncAccount = nil }
            #expect(try await fixture.offerUntilSettled(moved).error != nil)
            try #require(fixture.manager.itemMetadata(ocId: reportID)?.serverUrl.hasSuffix("/Folder") == true)
            fixture.server.answer(with: nil)
            fixture.provider.ncAccount = account
            fixture.provider.requestContents = { _ in }
            let failures = try fixture.failures
            #expect(failures.count == 1)

            await deleteFolderHere(isRefused: isRefused, in: fixture)

            for _ in 0 ..< 2 {
                await fixture.provider.forgetItemsDeletedHere()
                #expect(fixture.manager.hasUnsentEdit(reportID))
                #expect(try fixture.failures == failures)
                if reason != .signedOut { #expect(try await fixture.question(about: reportID).path == "Other/Report.txt") }
            }
            guard reason == .deletedThere else { return }
            #expect(try await fixture.allowUpload(of: moved).error == nil)
            #expect(fixture.files["Other/Report.txt"] == mine)
            #expect(!fixture.manager.hasUnsentEdit(reportID))
        }

        /// The server's file is gone and the folder comes back without the edit, so nothing may wait for it.
        @Test func anEditDeletedWithARestoredFolderLeavesNoRowWaiting() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            await deleteFolderHere(isRefused: true, in: fixture)
            let answers = OSAllocatedUnfairLock<[any Error]>(initialState: [NSFileProviderError(.serverUnreachable), CocoaError(.ubiquitousFileUnavailable)])
            fixture.provider.requestContents = { _ in throw answers.withLock { $0.removeFirst() } }

            await fixture.provider.forgetItemsDeletedHere()
            #expect(fixture.manager.hasUnsentEdit(reportID), "macOS did not say it yet.")
            await fixture.provider.forgetItemsDeletedHere()

            #expect(try await fixture.answer(.keep, about: folderID).result == .accepted)
            try await expectNothingWaiting(in: fixture)
        }

        /// Asked while it deletes the folder, macOS has no such item. Then the folder is back, and nobody asks for the deletion of the file.
        @Test(arguments: [false, true])
        func aRefusedEditDeletedWithARestoredFolderLeavesNoRowWaiting(isListed: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
            if isListed { #expect(try await fixture.offer(.report).error != nil) } else { #expect(try await fixture.offerAndCancel(.report) != nil) }
            fixture.server.answer(with: nil)
            await deleteFolderHere(isRefused: true, in: fixture)
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }

            await fixture.provider.forgetItemsDeletedHere()

            #expect(try await fixture.answer(.keep, about: folderID).result == .accepted)
            try await expectNothingWaiting(in: fixture)
        }

        /// Held as a change, then offered as a new file, interrupted, and deleted here.
        @Test func anInterruptedNewFileDeletedHereLeavesNothingWaiting() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            #expect(try await fixture.offerAndCancel(.report.with {
                $0.contents = Data("saved again".utf8)
                $0.creation = .deletionConflicted
            }) != nil)
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }

            await fixture.provider.forgetItemsDeletedHere()

            try await expectNothingWaiting(in: fixture)
        }

        /// Only the move to the Trash discards an edit, not what happens to the item there.
        @Test(arguments: [NSFileProviderItemFields.filename, .lastUsedDate, .parentItemIdentifier])
        func anEditMadeInTheTrashOutlivesAChangeWithoutIt(fields: NSFileProviderItemFields) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.show(inTrash: true)
            #expect(try await fixture.offer(.report.trashed.with {
                $0.contents = nil
                $0.fields = .parentItemIdentifier
            }).error == nil)
            #expect(try await isHeld(fixture.offer(.report.trashed.with { $0.fields = .contents }).error))
            try #require(try fixture.failures == [.inTrash])

            _ = try await fixture.offer(.report.trashed.with {
                $0.contents = nil
                $0.fields = fields
                if fields == .filename { $0.name = "Renamed.txt" }
            })

            #expect(try fixture.failures == [.inTrash])
            #expect(fixture.manager.hasUnsentEdit(reportID))
            fixture.show(inTrash: false)
            #expect(try await fixture.offerUntilSettled(.report.with { $0.fields = [.contents, .parentItemIdentifier] }).error == nil)
            #expect(fixture.files["Folder/Report.txt"] == mine)
            #expect(!fixture.manager.hasUnsentEdit(reportID))
        }

        /// The user saves again while macOS is asked, or while an earlier version is on its way.
        enum Overlap: CaseIterable {
            case excluded, uploaded, askedForContents, askedForPlace, askedWithoutFailure
        }

        @Test(arguments: Overlap.allCases)
        func theEndOfAnEarlierOfferDoesNotEndALaterOne(overlap: Overlap) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            let account = fixture.provider.ncAccount
            // Signed out for a moment, so the later one is refused before anything is asked.
            let offerLater: @Sendable () async throws -> Void = {
                fixture.provider.ncAccount = nil
                let error = try await fixture.offer(.report.with { $0.contents = Data("saved again".utf8) }).error
                #expect(error != nil)
                fixture.provider.ncAccount = account
            }
            switch overlap {
                case .excluded:
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try mine.write(to: url)
                    defer { try? FileManager.default.removeItem(at: url) }
                    let earlier = OfferedChange(operation: .init(kind: .modify, item: .init(reportID), bringsContents: true), baseVersion: nil, contents: url, progress: Progress(), server: ServerAccess(fixture.server.kit))
                    try fixture.manager.noteUnsentEdit(of: earlier)
                    try await offerLater()
                    _ = await fixture.provider.conclude(earlier, with: NSFileProviderError(.excludedFromSync), in: fixture.manager)
                case .uploaded:
                    let isLater = OSAllocatedUnfairLock(initialState: false)
                    fixture.server.run { request in
                        guard request.method == "PUT", !isLater.withLock({ isLater in
                            defer { isLater = true }
                            return isLater
                        }) else { return }
                        try? await offerLater()
                    }
                    #expect(try await fixture.offer(.report).error == nil)
                    fixture.server.run(beforeAnswer: nil)
                case .askedForContents:
                    fixture.server.answer { $0.method == "PUT" ? .init(status: 503) : nil }
                    #expect(try await fixture.offer(.report).error != nil)
                    fixture.server.answer(with: nil)
                    try await fixture.manager.database.writer.write { try $0.execute(sql: "DELETE FROM openFailure") }
                    fixture.provider.requestContents = { _ in
                        try await offerLater()
                        throw CocoaError(.ubiquitousFileUnavailable)
                    }
                    await fixture.provider.requestEditsLeftWaiting()
                case .askedForPlace, .askedWithoutFailure:
                    if overlap == .askedForPlace {
                        fixture.server.answer { $0.method == "PUT" ? .init(status: 503) : nil }
                        #expect(try await fixture.offer(.report).error != nil)
                        fixture.server.answer(with: nil)
                    } else {
                        #expect(try await fixture.offerAndCancel(.report) != nil)
                    }
                    fixture.provider.locateItem = { _ in
                        try await offerLater()
                        throw NSFileProviderError(.noSuchItem)
                    }
                    await fixture.provider.forgetItemsDeletedHere()
            }

            #expect(fixture.manager.hasUnsentEdit(reportID))
            #expect(try fixture.failures == [.signInRequired])
        }

        /// An edit which an import keeps is asked about again when the import ends, not only at the next setup.
        @Test func theEndOfAnImportAsksAgainForAnEditItKept() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .init(status: 503) : nil }
            #expect(try await fixture.offer(.report).error != nil)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DELETE FROM openFailure") }
            fixture.manager.noteBackingStore(Data("one".utf8))
            fixture.manager.noteBackingStore(Data("two".utf8))
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }
            fixture.provider.requestContents = { _ in throw NSFileProviderError(.noSuchItem) }
            await fixture.provider.requestEditsLeftWaiting()
            #expect(fixture.manager.hasUnsentEdit(reportID))

            let (asked, ask) = AsyncStream<String>.makeStream()
            fixture.provider.requestContents = { ask.yield($0.rawValue) }
            await withCheckedContinuation { finished in fixture.provider.importDidFinish { finished.resume() } }

            #expect(try await nextTestValue(from: asked) == reportID)
        }

        /// macOS says of a new item it has that there is no such item, when it is asked for the contents.
        @Test func anItemThatMacOSLocatesKeepsItsEdit() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .init(status: 503) : nil }
            #expect(try await fixture.offer(.report).error != nil)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DELETE FROM openFailure") }
            fixture.provider.requestContents = { _ in throw NSFileProviderError(.noSuchItem) }

            await fixture.provider.requestEditsLeftWaiting()

            #expect(fixture.manager.hasUnsentEdit(reportID))
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload == true)
        }

        /// What this extension answers for an item without its folder comes back as the answer of macOS.
        @Test(arguments: [false, true])
        func anAnswerOfTheExtensionDoesNotEndAnEdit(macOSHasIt: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? .init(status: 503) : nil }
            #expect(try await fixture.offer(.report).error != nil)
            var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            row.serverUrl = fixture.server.account.davFilesUrl + "/Gone"
            try fixture.manager.insertForTesting(row)
            fixture.provider.locateItem = { throw await fixture.lookUp($0.rawValue).error ?? CocoaError(.fileNoSuchFile) }
            fixture.provider.requestContents = { _ in if !macOSHasIt { throw NSFileProviderError(.noSuchItem) } }

            await fixture.provider.forgetItemsDeletedHere()

            #expect(fixture.manager.hasUnsentEdit(reportID) == macOSHasIt)
            #expect(try fixture.failures.isEmpty == !macOSHasIt)
            #expect((fixture.manager.itemMetadata(ocId: reportID) != nil) == macOSHasIt)
        }

        /// The row waits for a listing, and macOS sends only the new place or name. Repeated, that would go on without end.
        @Test(arguments: ["Trash", "name"], [false, true])
        func aChangeWithoutTheEditIsHeldLikeTheEdit(changed: String, isAsked: Bool) async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            if !isAsked { try fixture.manager.endPermission(ofItem: reportID) }
            fixture.show(inTrash: changed == "Trash")
            let change = Change.report.with {
                $0.contents = nil
                $0.fields = changed == "name" ? .filename : .parentItemIdentifier
                if changed == "name" { $0.name = "Renamed.txt" } else { $0.parent = NSFileProviderItemIdentifier.trashContainer.rawValue }
            }

            #expect(try await isHeld(fixture.offer(change).error))

            #expect(try fixture.failures == [.deletedOnServer])
            #expect(fixture.manager.hasUnsentEdit(reportID))
        }

        /// The store of an earlier version did not tell a failed rename from an edit.
        @Test(arguments: [false, true])
        func anEditAnEarlierStoreAssumedIsAskedFor(hasContents: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try fixture.manager.record(.failed(.temporary), to: SyncOperation(kind: .modify, item: .init(reportID)), at: Date())
            try await fixture.manager.database.writer.write { try UnsentEditRecord(itemIdentifier: reportID, offer: "").insert($0) }
            fixture.provider.requestContents = { _ in
                guard hasContents else { throw CocoaError(.ubiquitousFileUnavailable) }
                #expect(try await fixture.offer(.report).error == nil)
            }

            await fixture.provider.requestEditsLeftWaiting()

            #expect(!fixture.manager.hasUnsentEdit(reportID))
            #expect(try fixture.failures.isEmpty)
            #expect(fixture.files["Folder/Report.txt"] == (hasContents ? mine : Data("server".utf8)))
        }

        /// macOS waits for the answer, so it has the file.
        @Test(arguments: [false, true])
        func macOSIsNotAskedForAFileThatIsBeingUploaded(isRetry: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            if isRetry {
                fixture.server.answer { $0.method == "PUT" ? .init(status: 503) : nil }
                #expect(try await fixture.offer(.report).error != nil)
                fixture.server.answer(with: nil)
                try #require(fixture.failures.count == 1)
            }
            let asked = OSAllocatedUnfairLock(initialState: 0)
            fixture.provider.locateItem = { _ in
                asked.withLock { $0 += 1 }
                return URL(filePath: "/CloudStorage/Test/Report.txt")
            }
            fixture.server.run { request in
                if request.method == "PUT" { await fixture.provider.forgetItemsDeletedHere() }
            }

            #expect(try await fixture.offer(.report).error == nil)

            #expect(asked.withLock { $0 } == 0)
        }

        /// The user saves while macOS waits for the answer to a new date or name. `noSuchItem` would delete the file with the edit.
        @Test(arguments: [NSFileProviderItemFields.lastUsedDate, .filename])
        func anEditOfferedDuringAnotherChangeIsNotReportedAsMissing(fields: NSFileProviderItemFields) async throws {
            let fixture = try await fixtureWithoutRowOfADeletedFile()
            defer { fixture.finish() }
            let account = fixture.provider.ncAccount
            let isOffered = OSAllocatedUnfairLock(initialState: false)
            fixture.server.run { _ in
                guard !isOffered.withLock({ isOffered in
                    defer { isOffered = true }
                    return isOffered
                }) else { return }
                fixture.provider.ncAccount = nil
                _ = try? await fixture.offer(.report)
                fixture.provider.ncAccount = account
            }

            let answer = try await fixture.offer(.report.with {
                $0.contents = nil
                $0.fields = fields
                if fields == .filename { $0.name = "Renamed.txt" }
            })

            #expect(isOffered.withLock { $0 })
            #expect(fixture.manager.hasUnsentEdit(reportID))
            #expect(isHeld(answer.error))
        }

        private func expectNothingWaiting(in fixture: UnknownItemFixture) async throws {
            #expect(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload != true)
            #expect(try fixture.failures.isEmpty)
            #expect(try await fixture.questions().isEmpty)
            try await fixture.deleteOnServer("Folder")
            for _ in 0 ..< 3 { try await fixture.search() }
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted != false)
        }

        /// macOS sent the edit as a change, then as a new file, and the user discards that. Left waiting, its row would keep the folder here and the search unfinished for good.
        @Test(arguments: [false, true])
        func aDiscardedNewFileLeavesNothingWaiting(isAfterAFailure: Bool) async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))
            let change = Change.report.with { $0.creation = .deletionConflicted }
            #expect(try await isHeld(fixture.offer(change).error))
            if isAfterAFailure {
                fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
                #expect(try await fixture.allowUpload(of: change).error != nil)
                fixture.server.answer(with: nil)
            }
            fixture.show(inTrash: true)

            #expect(try await isExcluded(fixture.offer(change.trashed).error))

            try await expectNothingWaiting(in: fixture)
        }

        /// macOS repeats a new file by itself, and does not have the item the edit was made in.
        @Test func anEditHeldAsANewFileIsNotLeftWaitingAtTheNextStart() async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))
            #expect(try await isHeld(fixture.offer(.report.with { $0.creation = .deletionConflicted }).error))
            fixture.provider.requestContents = { _ in throw NSFileProviderError(.noSuchItem) }

            await fixture.provider.requestEditsLeftWaiting()

            #expect(fixture.manager.itemMetadata(ocId: reportID)?.hasPendingUpload == true)
            #expect(try await fixture.questions().map(\.situation) == [.fileDeletedThere])
        }

        /// The edit is gone when macOS no longer has the file.
        @Test func theQuestionAboutAChangeEndsWithTheFile() async throws {
            let fixture = try await fixtureWithEditWithoutRow(.file)
            defer { fixture.finish() }
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }

            await fixture.provider.forgetItemsDeletedHere()

            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.failures.isEmpty)
        }

        /// The answer to a download says nothing about an edit.
        @Test func aDownloadOfADeletedFileLeavesTheQuestionAboutItsEdit() async throws {
            let fixture = try await fixtureWithEditWithoutRow(.file)
            defer { fixture.finish() }

            let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
                _ = fixture.provider.fetchContents(for: .init(reportID), version: nil, request: NSFileProviderRequest()) { _, _, error in answer(error) }
            }

            #expect(error != nil)
            #expect(try await fixture.questions().map(\.situation) == [.fileDeletedThere])
        }

        /// The server had no room for the edit as a new file. Then its file is back, and macOS sends it as a change again.
        @Test func anEditThatSucceedsAsAChangeIsNoLongerListedAsANewFile() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder/Report.txt")
            let change = Change.report.with { $0.creation = .deletionConflicted }
            #expect(try await isHeld(fixture.offer(change).error))
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
            #expect(try await fixture.allowUpload(of: change).error != nil)
            fixture.server.answer(with: nil)
            try await fixture.restoreOnServer()
            try await fixture.search()

            #expect(try await fixture.offerUntilSettled(.report).error == nil)

            #expect(fixture.files["Folder/Report.txt"] == mine)
            #expect(try fixture.failures.isEmpty)
        }

        /// A check that runs whenever the list changes takes a failure without its question for a settled one.
        @Test(arguments: [Offers.change, .newFile])
        func aQuestionIsStoredTogetherWithItsFailure(offers: Offers) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            let observer = FailureWithoutQuestion()
            fixture.manager.database.writer.add(transactionObserver: observer, extent: .observerLifetime)
            try await fixture.deleteOnServer("Folder/Report.txt")

            for change in offers.changes { #expect(try await isHeld(fixture.offerUntilSettled(change).error)) }

            #expect(!observer.wasSeen.withLock { $0 })
        }

        /// Deleted again after the look that found it.
        @Test func aFileDeletedDuringTheAttemptIsNotCreatedAgain() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            let change = Change.report.with { $0.creation = .deletionConflicted }
            fixture.server.run { [server = fixture.server] request in
                if request.method == "SEARCH" { server["Folder/Report.txt"] = nil }
            }

            #expect(try await isRepeated(fixture.offer(change).error))
            #expect(fixture.server.requests(method: "PUT").isEmpty)
            #expect(try await isHeld(fixture.offer(change).error))
            #expect(try await fixture.question().situation == .fileDeletedThere)
        }

        /// Its identifier is one of a server, but of another one, so no search can tell whether it was deleted.
        @Test func anEditNobodyCanLookForIsNotSent() async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder/Report.txt")
            let change = Change.report.with {
                $0.id = "00000042ocanotherserver"
                $0.creation = .deletionConflicted
            }

            #expect(try await isRepeated(fixture.offer(change).error))
            #expect(fixture.server.requests(method: "PUT").isEmpty)
            #expect(try await fixture.questions().isEmpty)
        }

        /// macOS gave up the edit for it.
        @Test func anEditOfferedAsANewFileIsListedOnce() async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            let change = Change.report.with { $0.creation = .deletionConflicted }

            #expect(try await isHeld(fixture.offer(change).error))

            #expect(try fixture.manager.openFailures().failures.map(\.operation) == [.create])
            #expect(try await fixture.questions().count == 1)
            #expect(try await fixture.allowUpload(of: change).error == nil)
            #expect(try fixture.failures.isEmpty)
            #expect(fixture.files["Folder/Report.txt"] == mine)
        }

        /// macOS asks only for the deletion of the folder, and then has nothing left of the edit.
        @Test func deletingTheFolderHereEndsTheQuestion() async throws {
            let fixture = try await fixture(.folder)
            defer { fixture.finish() }
            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))

            #expect(await fixture.delete(folderID, baseVersion: Data()) == nil)
            fixture.provider.locateItem = { _ in throw NSFileProviderError(.noSuchItem) }
            await fixture.provider.forgetItemsDeletedHere()

            #expect(try await fixture.questions().isEmpty)
            #expect(try fixture.failures.isEmpty)
        }

        /// Nothing waits in the folder any more, so its deletion is an ordinary one.
        @Test(arguments: ["uploaded", "replaced", "is back", "discarded"])
        func aFolderWithoutWaitingEditsIsDeletedHereToo(ended: String) async throws {
            let fixture = try await fixture(.file)
            defer { fixture.finish() }
            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))
            switch ended {
                case "replaced":
                    fixture.server["Folder/Report.txt"] = .init(number: 77, etag: "new", contents: Data("theirs".utf8))
                    #expect(try await fixture.allowUpload().error == nil)
                case "is back":
                    try await fixture.restoreOnServer()
                    try await fixture.search()
                    await fixture.provider.settleQuestionsAboutDeletions()
                    #expect(try await fixture.offerUntilSettled(.report.again).error == nil)
                case "discarded":
                    #expect(try await fixture.answer(.discard).result == .accepted)
                    #expect(await fixture.delete(reportID, baseVersion: Data()) == nil)
                default:
                    #expect(try await fixture.allowUpload().error == nil)
            }
            try await fixture.search()

            try await fixture.deleteOnServer("Folder")
            for _ in 0 ..< 3 { try await fixture.search() }

            #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted != false)
            #expect(try await fixture.questions().filter { $0.situation == .fileDeletedThere }.isEmpty)
        }

        // MARK: - A copy the server accepted

        /// The server has the upload, and the next attempt was to confirm that.
        private func fixtureWithAcceptedCopy() async throws -> UnknownItemFixture {
            let fixture = try await fixture(.file)
            fixture.server.run { [server = fixture.server] request in
                if request.method == "PUT", server["Folder/Report.txt"] == nil {
                    server["Folder/Report.txt"] = .init(number: 9700, etag: "copy", contents: mine)
                }
            }
            #expect(try await isRepeated(fixture.allowUpload().error))
            fixture.server.run(beforeAnswer: nil)
            try #require(fixture.manager.itemMetadata(ocId: reportID)?.uploadRecovery?.conflictCopyReceipt?.ocId == UnknownItemFixture.identifier(9700))
            return fixture
        }

        /// Somebody saw it and deleted it.
        @Test func aDeletedCopyIsAQuestionAgain() async throws {
            let fixture = try await fixtureWithAcceptedCopy()
            defer { fixture.finish() }
            fixture.server["Folder/Report.txt"] = nil

            #expect(try await isHeld(fixture.offerUntilSettled(.report).error))
            #expect(try await fixture.question().situation == .fileDeletedThere)
            #expect(try await fixture.allowUpload().error == nil)
            #expect(fixture.files["Folder/Report.txt"] == mine)
        }

        @Test func aReplacedCopyGetsANameOfItsOwn() async throws {
            let fixture = try await fixtureWithAcceptedCopy()
            defer { fixture.finish() }
            let theirs = Data("theirs".utf8)
            fixture.server["Folder/Report.txt"] = .init(number: 77, etag: "new", contents: theirs)

            #expect(try await fixture.offerUntilSettled(.report).error == nil)

            #expect(fixture.files["Folder/Report.txt"] == theirs)
            #expect(fixture.files["Folder/Report (conflicted copy).txt"] == mine)
        }

        @Test func aCopyThatCannotBeLookedForIsNotSentAgain() async throws {
            let fixture = try await fixtureWithAcceptedCopy()
            defer { fixture.finish() }
            let puts = fixture.server.requests(method: "PUT").count
            fixture.server["Folder/Report.txt"] = nil
            fixture.server.answer { $0.method == "SEARCH" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
            for _ in 0 ..< 3 { #expect(try await isRepeated(fixture.offer(.report).error)) }
            #expect(fixture.server.requests(method: "PUT").count == puts)
        }

        // MARK: - The folder in the Trash

        /// Half of it would leave the folder in the Trash under the name with the time, also after it is taken out.
        @Test func aFolderIsRecordedInTheTrashAtOnceOrNotAtAll() async throws {
            var fixture = try await fixture(.folder)
            defer { fixture.finish() }
            fixture.server.emptyTrash()
            fixture.show(inTrash: true)
            func moveFolder() async -> String? {
                await UnknownItemFixture.waitForAnswer { answer in
                    _ = fixture.provider.modifyItem(
                        ItemTemplate(folderID, "Folder", in: .trashContainer, contentType: .folder), baseVersion: .init(), changedFields: .parentItemIdentifier, contents: nil, request: NSFileProviderRequest()
                    ) { item, _, _, error in answer(error == nil ? item?.filename : nil) }
                }
            }
            try await fixture.manager.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER ended BEFORE UPDATE OF trashbinFileName ON itemMetadata WHEN NEW.trashbinFileName != '' BEGIN SELECT RAISE(ABORT, 'ended'); END")
            }
            #expect(await moveFolder() == nil)
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.fileName == "Folder")
            fixture = try fixture.restarted()
            fixture.show(inTrash: true)
            try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER ended") }

            #expect(await moveFolder() == "Folder")
            #expect(fixture.manager.itemMetadata(ocId: folderID)?.trashbinOriginalLocation == "Folder")
        }

        /// The server has the folder nowhere, and the user puts it in the Trash with the edit in it.
        @Test(arguments: [false, true])
        func aTrashedFolderTheServerHasNowhereEnds(isAsked: Bool) async throws {
            let fixture = try await UnknownItemFixture.withEditedFiles()
            defer { fixture.finish() }
            try await fixture.deleteOnServer("Folder")
            fixture.server.emptyTrash()
            if isAsked { #expect(try await isHeld(fixture.offerUntilSettled(.report).error)) }
            func moveFolder(to parent: NSFileProviderItemIdentifier) async throws -> Answered {
                try await fixture.offer(.init(id: folderID, name: "Folder", parent: parent.rawValue, contents: nil, version: "folder-1", fields: .parentItemIdentifier, contentType: .folder))
            }
            fixture.show(inTrash: true)

            let trashed = try await moveFolder(to: .trashContainer)
            #expect(trashed.error == nil && trashed.parent == NSFileProviderItemIdentifier.trashContainer.rawValue)
            await fixture.provider.settleQuestionsAboutDeletions()
            #expect(try await isHeld(fixture.offer(.report).error))
            #expect(try fixture.failures == [.inTrash], "The edit is only here, so it stays listed.")
            #expect(try await fixture.questions().isEmpty)
            #expect(fixture.server["Folder"] == nil)
            #expect(try await !fixture.search().contains { [reportID, folderID].map { "deleted " + $0 }.contains($0) })

            let requested = OSAllocatedUnfairLock<[String]>(initialState: [])
            fixture.provider.requestItem = { identifier, _ in requested.withLock { $0.append(identifier.rawValue) } }
            fixture.show(inTrash: false)
            let restored = try await moveFolder(to: .rootContainer)
            #expect(restored.error == nil)
            let folder = try #require(fixture.server["Folder"]).ocId
            #expect(restored.item == folder)
            #expect(requested.withLock { $0 }.contains(reportID))
            #expect(try await fixture.offerUntilSettled(.report.with { $0.parent = folder; $0.fields = [.contents, .parentItemIdentifier] }).error == nil)
            #expect(fixture.files["Folder/Report.txt"] == mine)
            #expect(try fixture.failures.isEmpty)
        }
    }
}

/// An edit which waits because somebody else has locked the file on the server.
@Suite("Uploads refused for a lock", .timeLimit(.minutes(10)))
struct LockedUploadTests {
    private static let report = "Folder/Report.txt"

    /// A lock somebody takes, seen by the next search for changes. By default a person's, as from the web interface.
    private func lock(by owner: String, type: Int = 0, in fixture: UnknownItemFixture) async throws {
        fixture.server[Self.report]?.lockOwner = owner
        fixture.server[Self.report]?.lockOwnerType = type
        fixture.server[Self.report]?.lockToken = "files_lock/held"
        try await search(fixture, version: "locked")
    }

    private func unlock(_ fixture: UnknownItemFixture) async throws {
        fixture.server[Self.report]?.lockToken = nil
        try await search(fixture, version: "unlocked")
    }

    /// The file keeps its ETag, so that its unsent edit raises no question about versions.
    private func search(_ fixture: UnknownItemFixture, version: String) async throws {
        for path in ["", "Folder"] {
            fixture.server[path]?.etag = "\(path)-\(version)"
        }
        try await fixture.search()
    }

    private func reasons(_ fixture: UnknownItemFixture) async throws -> [SyncFailureKind] {
        let list: OpenFailureList? = await UnknownItemFixture.waitForAnswer { answer in
            fixture.provider.getOpenFailures { list, _ in answer(list) }
        }
        return try #require(list).failures.filter { $0.operation != .scan }.map(\.kind)
    }

    @Test func theLockIsTheReasonUntilItIsGone() async throws {
        let fixture = try await UnknownItemFixture.withEditedFiles()
        defer { fixture.finish() }
        try await lock(by: "other", in: fixture)

        #expect(try await fixture.offer(.report).error != nil)
        #expect(try await reasons(fixture) == [.lockedByOthers])

        try await unlock(fixture)
        #expect(try await reasons(fixture) == [.temporary])
    }

    @Test func aLockTakenSinceTheLastSearchIsNamedAfterTheNext() async throws {
        let fixture = try await UnknownItemFixture.withEditedFiles()
        defer { fixture.finish() }
        fixture.server[Self.report]?.lockOwner = "other"
        fixture.server[Self.report]?.lockOwnerType = NKLockType.user.rawValue
        fixture.server[Self.report]?.lockToken = "files_lock/held"

        #expect(try await fixture.offer(.report).error != nil)
        #expect(try await reasons(fixture) == [.temporary])

        try await search(fixture, version: "locked")
        #expect(try await reasons(fixture) == [.lockedByOthers])
    }

    @Test(arguments: [
        ("text", NKLockType.app.rawValue, SyncFailureKind.lockedByApp),
        ("user", NKLockType.token.rawValue, SyncFailureKind.lockedByApp),
        ("other", 7, SyncFailureKind.locked),
        // The person's own lock is no reason.
        ("user", NKLockType.user.rawValue, SyncFailureKind.temporary),
    ])
    func theKindOfTheLockDecidesTheReason(owner: String, type: Int, reason: SyncFailureKind) async throws {
        let fixture = try await UnknownItemFixture.withEditedFiles()
        defer { fixture.finish() }
        try await lock(by: owner, type: type, in: fixture)
        fixture.provider.failureLog.record(CocoaError(.fileWriteUnknown), of: .init(kind: .modify, item: .init(UnknownItemFixture.identifier(42))))

        #expect(try await reasons(fixture) == [reason])
    }

    @Test func aLockWhichEndedIsNoReason() async throws {
        let fixture = try await UnknownItemFixture.withEditedFiles()
        defer { fixture.finish() }
        try await lock(by: "other", in: fixture)
        // A search would clear the ended lock, so the stored one is ended here.
        var row = try #require(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(42)))
        row.lockTimeOut = Date(timeIntervalSinceNow: -60)
        fixture.manager.addItemMetadata(row)
        fixture.provider.failureLog.record(CocoaError(.fileWriteUnknown), of: .init(kind: .modify, item: .init(UnknownItemFixture.identifier(42))))

        #expect(try await reasons(fixture) == [.temporary])
    }

    /// Nobody needs to hold a lock to download, and another reason stays what it is.
    @Test func onlyAChangeWhichWaitsForTheLockNamesIt() async throws {
        let fixture = try await UnknownItemFixture.withEditedFiles()
        defer { fixture.finish() }
        try await lock(by: "other", in: fixture)
        let item = NSFileProviderItemIdentifier(UnknownItemFixture.identifier(42))
        fixture.provider.failureLog.record(CocoaError(.fileWriteUnknown), of: .init(kind: .fetch, item: item))
        fixture.provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: .init(kind: .modify, item: item))

        #expect(try await Set(reasons(fixture)) == [.temporary, .serverUnreachable])
    }
}
