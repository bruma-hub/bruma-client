//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
@testable import NextcloudKit
import os
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let otherID = UnknownItemFixture.identifier(43)
private let unavailable = DAVServerMock.davError(503, "ServiceUnavailable")

private extension UnknownItemFixture {
    /// macOS knows the folder with two files, and has the first one.
    static func withKnownItems(offersTrash: Bool = false) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: offersTrash)
        fixture.server["Folder/Other.txt"] = .init(number: 43, etag: "v1", contents: Data("other".utf8))
        try await fixture.recordItems()
        try fixture.materialize(NSFileProviderItemIdentifier.rootContainer.rawValue)
        try fixture.materialize(folderID)
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        // The capabilities are known, so that a server which fails does not change what is asked first.
        _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
        return fixture
    }

    func fail(with reply: DAVServerMock.Reply = unavailable) {
        server.answer { _ in reply }
    }

    func recover() {
        server.answer(with: nil)
    }

    func list() async throws -> OpenFailureList {
        let answer: Result<OpenFailureList, any Error> = await Self.waitForAnswer { answer in
            provider.getOpenFailures { list, error in
                answer(list.map { .success($0) } ?? .failure(error ?? CocoaError(.coderValueNotFound)))
            }
        }
        return try answer.get()
    }

    func failures() async throws -> Set<String> {
        try await Set(list().failures.map { "\($0.operation.label) \($0.itemIdentifier)" })
    }

    func createNew(_ name: String = "New.txt", as identifier: String = "template", in parent: String = folderID) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate(identifier, name, in: .init(parent), contentType: .plainText), fields: [.contents, .filename], contents: url, request: NSFileProviderRequest()
            ) { answer($3) }
        }
    }

    func edit(_ identifier: String, name: String) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, name, in: .init(folderID), contentType: .plainText),
                baseVersion: .init(contentVersion: Data("v1".utf8), metadataVersion: Data()),
                changedFields: [.contents], contents: url, request: NSFileProviderRequest()
            ) { answer($3) }
        }
    }

    func download(_ identifier: String) async -> (any Error)? {
        await Self.waitForAnswer { answer in
            _ = provider.fetchContents(for: .init(identifier), version: nil, request: NSFileProviderRequest()) { url, _, error in
                if let url { try? FileManager.default.removeItem(at: url) }
                answer(error)
            }
        }
    }

    func running() async -> [QueuedOperation] {
        await Self.waitForAnswer { answer in provider.getPendingActions { answer(($0?.operations ?? []).filter { $0.waitingSince == nil }) } }
    }

    func cancel(_ identifier: String, _ operation: SyncOperationKind = .fetch) async throws -> OperationCancellation {
        let answer: Result<OperationCancellation, any Error> = await Self.waitForAnswer { answer in
            provider.cancelOperation(withIdentifier: identifier, operation: operation) { result, error in
                answer(error.map { .failure($0) } ?? .success(result))
            }
        }
        return try answer.get()
    }

    func enumerate(_ container: NSFileProviderItemIdentifier, changes: Bool = false) async -> (any Error)? {
        do {
            let enumerator = try provider.enumerator(for: container, request: NSFileProviderRequest())
            defer { enumerator.invalidate() }
            let observer = RecordingObserver()
            if changes {
                enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity))
            } else {
                enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
            }
            _ = try await observer.identifiers()
            await MainActor.run {}
            return nil
        } catch {
            return error
        }
    }

    /// What macOS says about the place of new items, by temporary identifier. It knows no other ones.
    func place(_ items: [String: Result<URL, any Error>]) {
        provider.locateItem = { identifier in
            try (items[identifier.rawValue] ?? .failure(NSFileProviderError(.noSuchItem))).get()
        }
    }

    /// macOS asks for changes one at a time.
    func scanInSmallBatches() async throws -> Int {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        var next: NSFileProviderSyncAnchor? = Enumerator.syncAnchor(at: Date(), storeIdentity: manager.storeIdentity)
        var batches = 0
        while let anchor = next {
            let observer = SmallBatchObserver()
            enumerator.enumerateChanges?(for: observer, from: anchor)
            next = try #require(await nextTestValue(from: observer.batches)).get()
            batches += 1
            // The acknowledgement follows the hand-over on the main actor.
            await MainActor.run {}
        }
        return batches
    }

    /// The server's trash holds what was at this path, under the name the server gives it.
    func listTrash(holding path: String) {
        let trash = "/remote.php/dav/trashbin/user/trash"
        let trashed = trash + "/" + (path as NSString).lastPathComponent + ".d1700000000"
        let held = [("", server[path])] + ["Folder/Report.txt", "Folder/Other.txt"].filter { $0.hasPrefix(path + "/") }.map { (String($0.dropFirst(path.count)), server[$0]) }
        func response(_ href: String, _ entry: DAVServerMock.Entry?) -> String {
            """
            <d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(entry.map { "<oc:id>\($0.ocId)</oc:id><oc:fileid>\($0.number)</oc:fileid><d:getetag>&quot;\($0.etag)&quot;</d:getetag>" } ?? "")\
            <nc:trashbin-filename>\((path as NSString).lastPathComponent)</nc:trashbin-filename><nc:trashbin-original-location>\(path)</nc:trashbin-original-location>\
            <nc:trashbin-deletion-time>1700000000</nc:trashbin-deletion-time><d:getlastmodified>Tue, 14 Nov 2023 22:13:20 GMT</d:getlastmodified>\
            <d:resourcetype>\(entry?.directory == false ? "" : "<d:collection/>")</d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            """
        }
        func reply(_ responses: [String]) -> DAVServerMock.Reply {
            let body = #"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">"# + responses.joined() + "</d:multistatus>"
            return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(body.utf8))
        }
        let top = reply([response(trash + "/", nil), response(trashed, held.first?.1)])
        let content = reply(held.map { response(trashed + $0.0, $0.1) })
        server.answer { request in
            guard request.path.contains("/trashbin/") else { return nil }
            return request.path.contains(".d1700000000") ? content : top
        }
    }

    /// macOS asks for changes, as after a signal.
    func scan() async -> (any Error)? {
        await enumerate(.workingSet, changes: true)
    }
}

private extension SyncOperationKind {
    var label: String {
        switch self {
            case .create: "create"
            case .modify: "modify"
            case .delete: "delete"
            case .fetch: "fetch"
            case .enumerate: "enumerate"
            case .scan: "scan"
            @unknown default: "unknown"
        }
    }
}

private final class FailureEventProxy: SyncStatusCapturingAppProxy, @unchecked Sendable {
    private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    override func reportOpenFailuresChanged(forDomainIdentifier _: String) { events.continuation.yield() }

    func isToldOfAChange() async throws -> Bool { try await nextTestValue(from: events.stream) != nil }
}

private final class SmallBatchObserver: NSObject, NSFileProviderChangeObserver, @unchecked Sendable {
    let (batches, continuation) = AsyncStream<Result<NSFileProviderSyncAnchor?, any Error>>.makeStream()
    let suggestedBatchSize = 1

    func didUpdate(_: [any NSFileProviderItemProtocol]) {}
    func didDeleteItems(withIdentifiers _: [NSFileProviderItemIdentifier]) {}
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) { continuation.yield(.success(moreComing ? anchor : nil)) }
    func finishEnumeratingWithError(_ error: any Error) { continuation.yield(.failure(error)) }
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    enum Request: CaseIterable {
        case create, modify, delete, fetch, enumerate, scan

        fileprivate func run(_ fixture: UnknownItemFixture, isOther: Bool = false) async throws -> (any Error)? {
            let (identifier, name) = isOther ? (otherID, "Other.txt") : (reportID, "Report.txt")
            return switch self {
                case .create: try await isOther ? fixture.createNew("Second.txt", as: "second") : fixture.createNew()
                case .modify: try await fixture.edit(identifier, name: name)
                case .delete: await fixture.delete(identifier)
                case .fetch: await fixture.download(identifier)
                case .enumerate: await fixture.enumerate(isOther ? .rootContainer : .init(folderID))
                case .scan: await fixture.scan()
            }
        }

        var entry: String {
            switch self {
                case .create: "create template"
                case .modify: "modify " + reportID
                case .delete: "delete " + reportID
                case .fetch: "fetch " + reportID
                case .enumerate: "enumerate " + folderID
                case .scan: "scan " + NSFileProviderItemIdentifier.workingSet.rawValue
            }
        }

        var path: String? {
            switch self {
                case .create: "Folder/New.txt"
                case .modify, .delete, .fetch: "Folder/Report.txt"
                case .enumerate: "Folder"
                case .scan: nil
            }
        }
    }

    @Test(arguments: Request.allCases)
    func aFailureIsListedUntilTheSameOperationSucceeds(request: Request) async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        #expect(try await fixture.failures().isEmpty)

        fixture.fail()
        let error = try await request.run(fixture)
        // The scan answers with what it could read, so macOS sees no error.
        #expect((error == nil) == (request == .scan))
        let failure = try #require(await fixture.list().failures.first)
        #expect(try await fixture.failures() == [request.entry])
        #expect(failure.kind == .serverUnreachable)
        #expect(failure.path == request.path)
        #expect(failure.name == request.path.map { ($0 as NSString).lastPathComponent } ?? "")

        fixture.recover()
        if request != .scan {
            #expect(try await request.run(fixture, isOther: true) == nil)
            #expect(try await fixture.failures() == [request.entry], "Another item says nothing about this one.")
        }
        #expect(try await request.run(fixture) == nil)
        #expect(try await fixture.failures().isEmpty)
    }

    @Test func anotherOperationOnTheSameItemRemovesNothing() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        #expect(await fixture.delete(reportID) != nil)
        #expect(await fixture.download(reportID) != nil)
        fixture.recover()

        #expect(await fixture.download(reportID) == nil)
        #expect(try await fixture.failures() == ["delete " + reportID])
    }

    @Test func theListSurvivesARestart() async throws {
        let first = try await UnknownItemFixture.withKnownItems()
        first.fail()
        for request in Request.allCases {
            _ = try await request.run(first)
        }
        let second = try UnknownItemFixture(restarting: first)
        defer { second.finish() }

        #expect(try await second.failures() == Set(Request.allCases.map(\.entry)))
    }

    /// By their outcome class, the app shows a reason and an action.
    @Test(arguments: [
        (DAVServerMock.davError(403, "Forbidden"), SyncFailureKind.notPermitted), (DAVServerMock.davError(507, "InsufficientStorage"), .storageFull),
        (.init(status: 401), .signInRequired), (DAVServerMock.davError(423, "Locked"), .temporary), (.page(502), .serverUnreachable)
    ])
    func theReasonIsListed(reply: DAVServerMock.Reply, kind: SyncFailureKind) async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "PUT" ? reply : nil }
        #expect(try await fixture.createNew() != nil)
        #expect(try await fixture.list().failures.map(\.kind) == [kind])
    }

    // MARK: - Items which are gone

    @Test func anItemDeletedHereLeavesNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        for request in [Request.modify, .fetch, .delete] {
            _ = try await request.run(fixture)
        }
        #expect(try await fixture.failures().count == 3)
        fixture.recover()

        #expect(await fixture.delete(reportID) == nil)
        #expect(try await fixture.failures().isEmpty)
    }

    /// A new file in it stays listed: only macOS knows what became of it.
    @Test(arguments: [true, false])
    func aFolderGoneFromTheServerLeavesNoFailureOfItsItems(isDeletedHere: Bool) async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        _ = try await fixture.createNew()
        #expect(try await fixture.failures().count == 2)
        fixture.recover()
        fixture.place(["template": .failure(NSFileProviderError(.serverUnreachable))])

        if isDeletedHere {
            #expect(await fixture.delete(folderID, baseVersion: Data("folder-1".utf8)) == nil)
        } else {
            for path in ["Folder/Report.txt", "Folder/Other.txt", "Folder"] {
                fixture.server[path] = nil
            }
            #expect(await fixture.scan() == nil)
        }
        #expect(try await fixture.failures() == ["create template"])
    }

    @Test func deletionsInEarlierBatchesLeaveNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        _ = await fixture.download(otherID)
        fixture.recover()
        for path in ["Folder/Report.txt", "Folder/Other.txt", "Folder"] {
            fixture.server[path] = nil
        }

        #expect(try await fixture.scanInSmallBatches() == 3)
        #expect(try await fixture.failures().isEmpty)
    }

    /// The listing of an open folder finds out before the next search.
    @Test func aFolderFoundMissingWhenListedLeavesNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        fixture.recover()
        for path in ["Folder/Report.txt", "Folder/Other.txt", "Folder"] {
            fixture.server[path] = nil
        }

        #expect(await fixture.enumerate(.init(folderID), changes: true) == nil)
        #expect(try await fixture.failures().isEmpty)
    }

    /// While a scan runs, a moved item can be marked deleted until the scan finds its new place.
    @Test func aRowMarkedDeletedForAMomentKeepsItsFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        fixture.recover()
        fixture.manager.deleteItemMetadata(ocId: reportID)

        #expect(await fixture.enumerate(.rootContainer) == nil)
        #expect(await fixture.delete(otherID) == nil)
        #expect(try await fixture.failures() == ["fetch " + reportID])
    }

    /// The Finder's deletion is a move to the Trash.
    @Test(arguments: [reportID, folderID])
    func anItemInTheTrashIsNoLongerDownloaded(identifier: String) async throws {
        let fixture = try await UnknownItemFixture.withKnownItems(offersTrash: true)
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        _ = await fixture.download(otherID)
        let isFolder = identifier == folderID
        fixture.listTrash(holding: isFolder ? "Folder" : "Folder/Report.txt")

        let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.modifyItem(
                ItemTemplate(identifier, isFolder ? "Folder" : "Report.txt", in: .trashContainer, contentType: isFolder ? .folder : .plainText),
                baseVersion: .init(contentVersion: Data((isFolder ? "folder-1" : "v1").utf8), metadataVersion: Data()),
                changedFields: [.parentItemIdentifier], contents: nil, request: NSFileProviderRequest()
            ) { answer($3) }
        }
        #expect(error == nil)
        #expect(fixture.manager.itemMetadata(ocId: identifier)?.isTrashed == true)
        #expect(try await fixture.failures() == (isFolder ? [] : ["fetch " + otherID]))
    }

    @Test func aDownloadOfAFileTheServerNoLongerHasIsNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        fixture.recover()
        fixture.server["Folder/Report.txt"] = nil

        #expect((await fixture.download(reportID) as? NSFileProviderError)?.code == .noSuchItem)
        #expect(try await fixture.failures().isEmpty)
    }

    // MARK: - New files

    /// macOS no longer knows the first identifier.
    @Test(arguments: [true, false])
    func aNewFileOfferedAgainUnderAnotherIdentifierHasOneFailure(succeeds: Bool) async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = try await fixture.createNew(as: "first")
        if succeeds {
            fixture.recover()
        }

        _ = try await fixture.createNew(as: "second")
        fixture.place(["second": .success(URL(filePath: "/New.txt"))])
        await fixture.provider.forgetItemsDeletedHere()
        #expect(try await fixture.failures() == (succeeds ? [] : ["create second"]))
    }

    /// The first file was renamed before another one took its name.
    @Test func anotherNewFileWithTheSameNameRemovesNothing() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = try await fixture.createNew(as: "first")
        fixture.recover()
        fixture.place(["first": .success(URL(filePath: "/Renamed.txt"))])

        #expect(try await fixture.createNew(as: "second") == nil)
        #expect(try await fixture.failures() == ["create first"])
    }

    /// macOS renames a file whose name is taken, and offers it again.
    @Test func aNewFileOfferedAgainUnderAnotherNameHasOneFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = try await fixture.createNew("New.txt")
        _ = try await fixture.createNew("New 2.txt")
        #expect(try await fixture.list().failures.map(\.name) == ["New 2.txt"])

        fixture.recover()
        #expect(try await fixture.createNew("New 3.txt") == nil)
        #expect(try await fixture.failures().isEmpty)
    }

    /// macOS does not tell the extension about a file it never uploaded, but it knows where the file is.
    @Test func aNewFileIsListedUntilMacOSNoLongerHasIt() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        for name in ["renamed", "moved", "undecided", "deleted"] {
            _ = try await fixture.createNew(name, as: name)
        }
        fixture.place([
            "renamed": .success(URL(filePath: "/root/Folder/other name")), "moved": .success(URL(filePath: "/root/Elsewhere/moved")),
            "undecided": .failure(NSFileProviderError(.providerNotFound))
        ])

        await fixture.provider.forgetItemsDeletedHere()
        #expect(try await fixture.failures() == ["create renamed", "create moved", "create undecided"])
    }

    /// The app asks for the list often, and each question can come while macOS still answers the last ones.
    @Test func requestsToCheckNewFilesShareOneFollowUp() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = try await fixture.createNew(as: "new")
        let gate = Gate()
        fixture.provider.locateItem = { _ in
            await gate.wait()
            return URL(filePath: "/New.txt")
        }
        let provider = fixture.provider
        let requestsBefore = provider.deletedItemsCheck.requests
        let first = Task { await provider.forgetItemsDeletedHere() }
        while await gate.entries == 0 { await Task.yield() }

        let others = (0 ..< 5).map { _ in Task { await provider.forgetItemsDeletedHere() } }
        #expect(try await waitForCondition { provider.deletedItemsCheck.requests >= requestsBefore + 6 })
        #expect(await gate.entries == 1)

        await gate.release()
        while await gate.entries == 1 { await Task.yield() }
        await gate.release()
        for check in [first] + others { await check.value }
        #expect(await gate.entries == 2)
    }

    /// Repeating it would be refused again. Another request the server cannot read is retried.
    @Test(arguments: ["file", "file in chunks", "folder", "rename"], [true, false])
    func aNameTheServerForbidsIsAPermanentFailureWithAReason(request: String, isName: Bool) async throws {
        let fixture = UnknownItemFixture(chunkSize: request == "file in chunks" ? 4 : nil)
        defer { fixture.finish() }
        try await fixture.recordItems()
        let reason = "“.bad” is a forbidden file type."
        let exception = isName ? #"OCA\DAV\Connector\Sabre\Exception\InvalidPath"# : #"Sabre\DAV\Exception\BadRequest"#
        let body = #"<?xml version="1.0"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>\#(exception)</s:exception><s:message>\#(reason)</s:message></d:error>"#
        let refusedMethod = ["file": "PUT", "file in chunks": "MOVE", "folder": "MKCOL", "rename": "MOVE"][request]
        fixture.server.answer { $0.method == refusedMethod ? .init(status: 400, headers: ["Content-Type": "application/xml"], body: Data(body.utf8)) : nil }

        let error: (any Error)? = switch request {
            case "rename": try await fixture.modify(fields: [.filename], name: "Report.bad").error
            case "folder": await UnknownItemFixture.waitForAnswer { answer in
                    _ = fixture.provider.createItem(
                        basedOn: ItemTemplate("new", "New.bad", in: .init(folderID), contentType: .folder), fields: [.filename], contents: nil, request: NSFileProviderRequest()
                    ) { answer($3) }
                }
            default: try await fixture.create().error
        }

        #expect(((error as? NSFileProviderError)?.code == .cannotSynchronize) == isName)
        #expect((error?.localizedDescription == reason) == isName)
        #expect(try await fixture.list().failures.map { $0.kind == .permanent } == [isName])
    }

    // MARK: - Cancelling a download

    /// macOS gave the download up already, so only the list still has it.
    @Test func aCancelledWaitingDownloadIsForgottenUntilItFailsAgain() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        _ = await fixture.download(otherID)
        _ = try await fixture.edit(reportID, name: "Report.txt")

        #expect(try await fixture.cancel(reportID) == .cancelled)
        #expect(try await fixture.failures() == ["fetch " + otherID, "modify " + reportID])
        #expect(try await fixture.cancel(reportID) == .alreadyFinished)
        #expect(fixture.server["Folder/Report.txt"] != nil)

        _ = await fixture.download(reportID)
        #expect(try await fixture.failures() == ["fetch " + otherID, "fetch " + reportID, "modify " + reportID])
    }

    /// A new folder, another name, or a part of the search for changes. Uploads and deletions are in `CancelledUploadTests`.
    @Test(arguments: [SyncOperationKind.create, .modify, .enumerate, .scan])
    func whatBringsNoContentsCannotBeCancelled(operation: SyncOperationKind) async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: .init(kind: operation, item: .init(reportID)))

        await #expect(throws: CocoaError(.featureUnsupported)) { try await fixture.cancel(reportID, operation) }
        #expect(try await fixture.list().totalCount == 1)
    }

    @Test func aCancellationThatCannotBeStoredIsAnError() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        try await fixture.manager.database.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON openFailure BEGIN SELECT RAISE(ABORT, 'refused'); END") }
        await #expect(throws: AccountSetupError.self) { try await fixture.cancel(reportID) }

        fixture.provider.dbManager = nil
        await #expect(throws: AccountSetupError.self) { try await fixture.cancel(reportID) }
    }

    @Test func aDownloadIsRunningUntilItIsAnswered() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        let provider = fixture.provider
        let during = OSAllocatedUnfairLock<[QueuedOperation]>(initialState: [])
        fixture.server.run { request in
            guard request.method == "GET" else { return }
            provider.getPendingActions { actions in during.withLock { $0 = actions?.operations ?? [] } }
        }

        #expect(await fixture.download(reportID) == nil)
        let running = during.withLock { $0 }
        #expect(running.map(\.itemIdentifier) == [reportID])
        #expect(running.map(\.operation) == [.fetch])
        #expect(running.map(\.name) == ["Report.txt"])
        #expect(running.map(\.path) == ["Folder/Report.txt"])
        #expect(await fixture.running().isEmpty)

        fixture.fail()
        _ = await fixture.download(reportID)
        #expect(await fixture.running().isEmpty)
    }

    /// macOS asks for the contents twice when two readers wait for them.
    @Test func anItemAskedForTwiceIsRunningOnceUntilBothAreAnswered() throws {
        let operations = RunningOperations()
        let first = SyncOperation(kind: .fetch, item: .init("a")), second = SyncOperation(kind: .fetch, item: .init("a")), other = SyncOperation(kind: .fetch, item: .init("b"))
        let manager = DatabaseTestSuites.makeManager()
        func queue() throws -> [String] { try manager.queue(running: operations.all).map(\.itemIdentifier) }
        [first, other, second].forEach { operations.begin($0) }
        #expect(try queue() == ["a", "b"])
        operations.end(first)
        #expect(try queue() == ["b", "a"])
        operations.end(second)
        #expect(try queue() == ["b"])
    }

    /// The app cancels the progress macOS publishes, and macOS the one of the call. An earlier failure ends too.
    @Test func aDownloadCancelledWhileRunningIsNeitherListedNorRunning() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = await fixture.download(reportID)
        #expect(try await fixture.failures() == ["fetch " + reportID])
        fixture.recover()
        let call = OSAllocatedUnfairLock<Progress?>(uncheckedState: nil)
        fixture.server.run { request in
            if request.method == "GET" { call.withLock { $0 }?.cancel() }
        }

        let provider = fixture.provider
        let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            // The request waits for the lock, so the server always finds the progress.
            call.withLock {
                $0 = provider.fetchContents(for: .init(reportID), version: nil, request: NSFileProviderRequest()) { answer($2) }
            }
        }
        #expect((error as? CocoaError)?.code == .userCancelled)
        #expect(try await fixture.failures().isEmpty)
        #expect(await fixture.running().isEmpty)
    }

    // MARK: - What is no failure

    @Test func aCancelledOperationIsNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        let operations = [SyncOperation(kind: .modify, item: .init(reportID)), .init(kind: .fetch, item: .init(reportID))]
        let log = fixture.provider.failureLog

        operations.forEach { log.record(CocoaError(.userCancelled), of: $0) }
        #expect(try await fixture.failures().isEmpty)

        operations.forEach { log.record(NSFileProviderError(.serverUnreachable), of: $0) }
        operations.forEach { log.record(CocoaError(.userCancelled), of: $0) }
        #expect(try await fixture.failures() == ["modify " + reportID], "Nobody waits for a cancelled download.")
    }

    @Test func anExcludedFileIsNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        _ = try await fixture.createNew()
        fixture.recover()
        fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.txt"], log: FileProviderLogMock())

        #expect((try await fixture.createNew() as? NSFileProviderError)?.code == .excludedFromSync)
        #expect(try await fixture.failures().isEmpty)
    }

    /// macOS restores the item in the server's version, so nothing is left to do. The user deleted the edit with the item.
    @Test func aRefusedDeletionIsNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.server.answer { $0.method == "PUT" ? unavailable : nil }
        #expect(try await fixture.edit(reportID, name: "Report.txt") != nil)
        fixture.recover()
        fixture.server["Folder/Report.txt"]?.etag = "v2"
        fixture.server["Folder/Report.txt"]?.contents = Data("a colleague's".utf8)

        #expect((await fixture.delete(reportID) as? NSFileProviderError)?.code == .deletionRejected)
        #expect(try await fixture.failures().isEmpty)
    }

    @Test func aServerWithoutATrashIsNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        #expect(await fixture.enumerate(.trashContainer) != nil)
        #expect(await fixture.enumerate(.trashContainer, changes: true) != nil)
        #expect(try await fixture.failures().isEmpty)
    }

    // MARK: - Reading the server

    /// Finder asks for a folder only while somebody looks at it.
    @Test func aFolderThatCanBeReadAgainIsNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.server["Never opened"] = .init(number: 44, directory: true, etag: "never-1")
        try await fixture.recordItems()
        let folder = UnknownItemFixture.identifier(44)
        let failing: @Sendable (DAVServerMock.Request) -> DAVServerMock.Reply? = { $0.path.hasSuffix("/Never opened") ? unavailable : nil }
        fixture.server.answer(with: failing)
        #expect(await fixture.enumerate(.init(folder)) != nil)

        #expect(await fixture.scan() == nil)
        #expect(try await fixture.failures() == ["enumerate " + folder], "The rest of the server proves nothing about it.")
        #expect(try await fixture.list().hasReadRemoteChanges)

        fixture.recover()
        #expect(await fixture.scan() == nil)
        #expect(try await fixture.failures().isEmpty)
    }

    /// One folder that cannot be read hides changes, although the others can.
    @Test func aPartOfTheServerThatCannotBeReadIsAFailureOfTheScan() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        #expect(await fixture.scan() == nil)
        #expect(try await fixture.list().hasReadRemoteChanges)
        fixture.server["Folder"]?.etag = "folder-2"
        fixture.server.answer { $0.path.hasSuffix("/Folder") ? DAVServerMock.davError(403, "Forbidden") : nil }

        #expect(await fixture.scan() == nil)
        let list = try await fixture.list()
        #expect(list.failures.map(\.operation) == [.scan])
        #expect(list.failures.map(\.kind) == [.notPermitted])
        #expect(!list.hasReadRemoteChanges)

        fixture.recover()
        #expect(await fixture.scan() == nil)
        #expect(try await fixture.failures().isEmpty)
        #expect(try await fixture.list().hasReadRemoteChanges)
    }

    @Test func aNewDatabaseSaysThatNothingWasReadYet() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        #expect(try await !fixture.list().hasReadRemoteChanges)
        fixture.fail()
        _ = await fixture.scan()
        #expect(try await !fixture.list().hasReadRemoteChanges)
        fixture.recover()
        _ = await fixture.scan()
        #expect(try await fixture.list().hasReadRemoteChanges)
    }

    /// The search can have passed a folder before macOS offered what is in it.
    @Test func aSearchThatBeganBeforeAllItemsWereOfferedProvesNothing() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        let manager = fixture.manager
        manager.noteBackingStore(Data("first".utf8))
        manager.noteBackingStore(Data("second".utf8))
        fixture.server.run { request in
            if request.method == "PROPFIND" { _ = manager.finishImport() }
        }

        #expect(await fixture.scan() == nil)
        #expect(try await !fixture.list().hasReadRemoteChanges)
        #expect(await fixture.scan() == nil)
        #expect(try await fixture.list().hasReadRemoteChanges)
    }

    /// An import can take days. The search could read all it knows, so what failed before is over.
    @Test func aSearchDuringAnImportEndsTheFailureOfAnEarlierOne() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.manager.noteBackingStore(Data("first".utf8))
        fixture.manager.noteBackingStore(Data("second".utf8))
        fixture.fail()
        _ = await fixture.scan()
        #expect(try await fixture.list().failures.map(\.operation) == [.scan])
        fixture.recover()

        #expect(await fixture.scan() == nil)

        #expect(try await fixture.list().totalCount == 0)
        #expect(try await !fixture.list().hasReadRemoteChanges)
    }

    /// The search never gets to its end while such an edit waits, but everything could be read.
    @Test func aSearchEndsTheFailureOfAnEarlierOneWhileAnEditWaitsInAMissingFolder() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.fail()
        #expect(try await fixture.edit(reportID, name: "Report.txt") != nil)
        var row = try #require(fixture.manager.itemMetadata(ocId: reportID))
        row.status = Status.uploadAwaitingReconciliation.rawValue
        row.uploaded = false
        row.session = ""
        fixture.manager.addItemMetadata(row)
        _ = await fixture.scan()
        #expect(try await fixture.list().failures.contains { $0.operation == .scan })
        fixture.recover()
        for path in ["Folder/Report.txt", "Folder/Other.txt", "Folder"] { fixture.server[path] = nil }

        for _ in 0 ..< 2 { #expect(await fixture.scan() == nil) }

        #expect(try await fixture.list().failures.map(\.operation) == [.modify])
        #expect(try await !fixture.list().hasReadRemoteChanges)
    }

    // MARK: - The reply

    @Test func withoutADatabaseTheReplyIsAnError() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        fixture.provider.dbManager = nil
        await #expect(throws: AccountSetupError.self) { try await fixture.list() }

        // What failed meanwhile is not lost.
        #expect(try await fixture.createNew() != nil)
        fixture.provider.dbManager = fixture.manager
        #expect(try await fixture.list().failures.map(\.kind) == [.signInRequired])
    }

    @Test func aFailureThatCouldNotBeStoredMakesTheReplyAnError() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        try await fixture.manager.database.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON openFailure BEGIN SELECT RAISE(ABORT, 'refused'); END") }
        fixture.fail()
        _ = await fixture.download(reportID)
        await #expect(throws: AccountSetupError.self) { try await fixture.list() }

        try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER refuse") }
        #expect(try await fixture.failures() == ["fetch " + reportID])
    }

    /// Otherwise the last result that could be written would still say that everything was read.
    @Test(arguments: ["UPDATE ON storeIdentity", "INSERT ON openFailure"])
    func aScanWhoseResultCannotBeWrittenMakesTheReplyAnError(refused: String) async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        #expect(await fixture.scan() == nil)
        #expect(try await fixture.list().hasReadRemoteChanges)
        try await fixture.manager.database.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE \(refused) BEGIN SELECT RAISE(ABORT, 'refused'); END") }
        fixture.fail()
        _ = await fixture.scan()
        await #expect(throws: AccountSetupError.self) { try await fixture.list() }

        try await fixture.manager.database.writer.write { try $0.execute(sql: "DROP TRIGGER refuse") }
        #expect(try await fixture.list().failures.map(\.operation) == [.scan])
        #expect(try await !fixture.list().hasReadRemoteChanges)
    }

    @Test func aLongListIsCutWithItsTotal() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        let count = FilesDatabaseManager.longestFailureList + 1
        for number in 1 ... count {
            fixture.provider.failureLog.record(CocoaError(.fileWriteUnknown), of: .init(kind: .create, item: .init("\(number)"), parent: .rootContainer, name: "\(number)"))
        }
        let list = try await fixture.list()
        #expect(list.failures.count == count - 1)
        #expect(list.totalCount == count)
        #expect(list.failures.first?.name == "\(count)", "The latest are kept.")
    }

    /// The app gets the event only when something is different.
    @Test func theAppIsToldWhenTheListChanges() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        let app = FailureEventProxy()
        fixture.provider.app = app
        fixture.fail()
        _ = await fixture.download(reportID)
        #expect(try await app.isToldOfAChange())
        fixture.recover()
        _ = await fixture.download(reportID)
        #expect(try await app.isToldOfAChange())
    }

    /// A failed download is not a clean run.
    @Test func aFailedDownloadIsReportedAsAFailedRun() async throws {
        let fixture = try await UnknownItemFixture.withKnownItems()
        defer { fixture.finish() }
        let app = SyncStatusCapturingAppProxy()
        fixture.provider.app = app
        fixture.fail()
        _ = await fixture.download(reportID)
        #expect(app.reportedSyncStatuses == ["SYNC_STARTED", "SYNC_FAILED"])
    }
}
