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
private let oldID = UnknownItemFixture.identifier(51)
private let otherOldID = UnknownItemFixture.identifier(53)
private let laterID = UnknownItemFixture.identifier(60)

private extension UnknownItemFixture {
    /// macOS visited the folder and has its file.
    static func withVisitedFolder(chunkSize: Int? = nil) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(chunkSize: chunkSize)
        fixture.server.setChangesFolders()
        try await fixture.recordItems()
        try fixture.materialize(NSFileProviderItemIdentifier.rootContainer.rawValue)
        try fixture.materialize(folderID)
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
        return fixture
    }

    /// A downloaded file whose folder the database does not have.
    func recordFile(_ number: Int, below folder: String, status: Status = .normal) throws {
        var row = SendableItemMetadata(ocId: Self.identifier(number), fileName: "Old.txt", account: server.account)
        row.serverUrl += "/" + folder
        row.etag = "v1"
        row.downloaded = true
        row.uploaded = status == .normal
        row.status = status.rawValue
        row.syncTime = Date()
        try manager.insertForTesting(row)
    }

    func putFolderOnServer(_ path: String, number: Int, file: Int) {
        server[path] = .init(number: number, directory: true, etag: "folder-\(number)")
        server[path + "/Old.txt"] = .init(number: file, etag: "v1", contents: Data("old".utf8))
    }

    func putLaterFileOnServer() {
        server["Later.txt"] = .init(number: 60, etag: "v1", contents: Data("later".utf8))
    }

    /// What macOS is told when it asks for changes since a moment five minutes ago, or for the items it keeps track of.
    func read(_ reading: Reading = .changes, with given: (any NSFileProviderEnumerator)? = nil, from anchor: NSFileProviderSyncAnchor? = nil) async throws -> [String] {
        let enumerator = try given ?? provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        switch reading {
            case .changes: enumerator.enumerateChanges?(for: observer, from: anchor ?? earlierAnchor)
            case .items: enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        }
        let identifiers = try await observer.identifiers()
        await MainActor.run {}
        return identifiers
    }

    var earlierAnchor: NSFileProviderSyncAnchor {
        // The same one each time, as macOS keeps it until a batch was delivered.
        Enumerator.syncAnchor(at: Date(timeIntervalSinceReferenceDate: 780_000_000), storeIdentity: manager.storeIdentity)
    }

    /// Without those of the search or the working set as a whole.
    func failures() throws -> [String: SyncFailureKind] {
        let failures = try manager.openFailures().failures.filter { $0.itemIdentifier != NSFileProviderItemIdentifier.workingSet.rawValue }
        return Dictionary(uniqueKeysWithValues: failures.map { ($0.itemIdentifier, $0.kind) })
    }

    /// macOS knows only these items.
    func keepOnMac(_ identifiers: String...) {
        provider.locateItem = { identifier in
            guard identifiers.contains(identifier.rawValue) else { throw NSFileProviderError(.noSuchItem) }
            return URL(filePath: "/" + identifier.rawValue)
        }
    }

    func requestsForFolder(_ name: String) -> Int {
        server.requests(method: "PROPFIND").count { $0.path.hasSuffix("/" + name) }
    }
}

enum Reading: CaseIterable {
    case changes, items
}

extension BlockSyncTests {
    // MARK: - An item whose folder the database does not have

    @Test(arguments: Reading.allCases)
    func itemsInFoldersTheServerNoLongerHasDoNotStopTheOthers(reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        try fixture.recordFile(52, below: "Gone/Sub", status: .uploadError)
        try fixture.recordFile(53, below: "Lost")

        let reported = try await fixture.read(reading)

        #expect(reported.contains(reportID))
        #expect(!reported.contains { $0.contains(oldID) || $0.contains(otherOldID) || $0.contains(UnknownItemFixture.identifier(52)) })
        #expect(try fixture.failures() == [oldID: .folderMissing, UnknownItemFixture.identifier(52): .folderMissing, otherOldID: .folderMissing])
        #expect(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(52))?.deleted == false)
        #expect(fixture.requestsForFolder("Gone") == 1)
    }

    @Test(arguments: Reading.allCases)
    func aFolderTheUserMayNotOpenDoesNotStopTheOthers(reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Closed")
        fixture.server.answer { $0.path.hasSuffix("/Closed") ? DAVServerMock.davError(403, "Forbidden") : nil }

        #expect(try await fixture.read(reading).contains(reportID))
        #expect(try fixture.failures() == [oldID: .notPermitted])
        // The item can be new to macOS.
        fixture.keepOnMac()
        await fixture.provider.forgetItemsDeletedHere()
        #expect(try fixture.failures() == [oldID: .notPermitted])
    }

    @Test(arguments: Reading.allCases)
    func everyMissingFolderIsReadFromTheServer(reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        // Without the listing of the top-level folder, which would record them first.
        fixture.server.answer { $0.headers["Depth"] == "1" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        fixture.putFolderOnServer("One", number: 50, file: 51)
        fixture.putFolderOnServer("Two", number: 52, file: 53)
        try fixture.recordFile(51, below: "One")
        try fixture.recordFile(53, below: "Two")

        let reported = try await fixture.read(reading)

        #expect(Set(reported).isSuperset(of: [reportID, oldID, otherOldID, UnknownItemFixture.identifier(50), UnknownItemFixture.identifier(52)]))
        #expect(try fixture.failures()[oldID] == nil)
    }

    /// Several levels can be missing, and macOS must get each folder before what is in it.
    @Test(arguments: Reading.allCases)
    func missingFoldersComeBeforeWhatIsInThem(reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        fixture.server.answer { $0.headers["Depth"] == "1" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        fixture.server["One"] = .init(number: 50, directory: true, etag: "folder-50")
        fixture.putFolderOnServer("One/Sub", number: 52, file: 53)
        try fixture.recordFile(53, below: "One/Sub")

        let reported = try await fixture.read(reading)

        let positions = try [50, 52, 53].map { number in
            try #require(reported.firstIndex { $0.contains(UnknownItemFixture.identifier(number)) })
        }
        #expect(positions == positions.sorted())
        #expect(fixture.requestsForFolder("One") == 1)
        #expect(fixture.requestsForFolder("Sub") == 1)
    }

    /// With a gap between two missing folders, the one in the gap is read after the one below it.
    @Test(arguments: Reading.allCases)
    func aFolderReadLaterComesBeforeTheFoldersInItReadEarlier(reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        fixture.server.answer { $0.headers["Depth"] == "1" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
        fixture.putFolderOnServer("G", number: 50, file: 51)
        fixture.server["G/F"] = .init(number: 52, directory: true, etag: "folder-52")
        fixture.putFolderOnServer("G/F/E", number: 54, file: 55)
        try fixture.recordFile(51, below: "G")
        try fixture.recordFile(55, below: "G/F/E")

        let reported = try await fixture.read(reading)

        func position(_ number: Int) throws -> Int {
            try #require(reported.firstIndex { $0.contains(UnknownItemFixture.identifier(number)) })
        }
        #expect(try position(50) < position(52))
        #expect(try position(52) < position(54))
        #expect(try position(50) < position(51))
        #expect(try position(54) < position(55))
    }

    /// Neither says anything about the folder: a server in maintenance or behind a broken proxy, a connection that fails, a login that is refused, too many requests.
    @Test(arguments: [DAVServerMock.davError(503, "ServiceUnavailable"), .page(502), .init(status: 401), .init(status: 429)], Reading.allCases)
    func aServerThatCannotSayWhetherTheFolderExistsDelaysTheBatch(reply: DAVServerMock.Reply, reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        fixture.server.answer { $0.method == "PROPFIND" ? reply : nil }

        await #expect(throws: (any Error).self) { try await fixture.read(reading) }
        #expect(try fixture.failures()[oldID] == nil)

        fixture.server.answer(with: nil)
        // After a 429 the extension asks again only once its wait is over.
        fixture.clock.advance(RateLimit.defaultWait)
        #expect(try await fixture.read(reading).contains(reportID))
        #expect(try fixture.failures()[oldID] == .folderMissing)
    }

    /// One request too many for the server, although it answers for the top-level folder.
    @Test func aLimitOfRequestsForOneFolderDelaysTheBatch() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        // No wait here, which would also keep back the question about the top-level folder and so hide a verdict.
        fixture.clock.passOnEveryLook(RateLimit.longestWait)
        fixture.server.answer { $0.path.hasSuffix("/Gone") ? .init(status: 429) : nil }

        await #expect(throws: (any Error).self) { try await fixture.read(.items) }
        #expect(try fixture.failures().isEmpty)
    }

    /// Two calls of macOS through the extension: the second one does not reach the server.
    @Test func theExtensionDoesNotAskAgainDuringTheWait() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        fixture.server.answer { $0.method == "PROPFIND" ? .init(status: 429, headers: ["Retry-After": "120"]) : nil }
        await #expect(throws: (any Error).self) { try await fixture.read(.items) }
        fixture.server.forgetRequests()

        do {
            _ = try await fixture.read(.items)
            Issue.record("The changes were read during the wait.")
        } catch {
            #expect((error as? NSFileProviderError)?.code != .notAuthenticated)
        }

        #expect(fixture.server.requests.isEmpty)
    }

    /// As a broken external storage.
    @Test(arguments: Reading.allCases)
    func aFolderTheServerCannotReadDoesNotStopTheOthers(reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Broken")
        try fixture.recordFile(53, below: "Broken too")
        fixture.server.answer { $0.path.contains("/Broken") ? DAVServerMock.davError(503, "StorageNotAvailable") : nil }

        #expect(try await fixture.read(.items).contains(reportID))
        #expect(fixture.server.requests(method: "PROPFIND").count { $0.path.hasSuffix("/files/user") && $0.headers["Depth"] == "0" } == 1)
        #expect(try await fixture.read(reading).contains { $0.contains("51") } == false)
        #expect(try fixture.failures() == [oldID: .temporary, otherOldID: .temporary])
        // Such an item can be new to macOS.
        fixture.keepOnMac()
        await fixture.provider.forgetItemsDeletedHere()
        #expect(fixture.manager.itemMetadata(ocId: oldID) != nil)

        fixture.server.answer(with: nil)
        fixture.putFolderOnServer("Broken", number: 50, file: 51)
        fixture.putFolderOnServer("Broken too", number: 52, file: 53)
        #expect(try await Set(fixture.read()).isSuperset(of: [oldID, otherOldID]))
        #expect(try fixture.failures().isEmpty)
    }

    /// The server checks the name before it looks for the folder, so it never says that the folder is gone.
    @Test(arguments: Reading.allCases)
    func aFolderWithAForbiddenNameDoesNotStopTheOthers(reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Bad")
        let body = #"<?xml version="1.0"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>OCA\DAV\Connector\Sabre\Exception\InvalidPath</s:exception><s:message>Forbidden name</s:message></d:error>"#
        fixture.server.answer { $0.path.hasSuffix("/Bad") ? .init(status: 400, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(body.utf8)) : nil }

        #expect(try await fixture.read(reading).contains(reportID))
        #expect(try fixture.failures() == [oldID: .permanent])

        fixture.keepOnMac()
        await fixture.provider.forgetItemsDeletedHere()
        #expect(try fixture.failures().isEmpty)
    }

    /// The database holds the batch that failed, and macOS asks from the same anchor.
    @Test func anAccountThatIsBlockedAlreadyRecovers() async throws {
        let blocked = try await UnknownItemFixture.withVisitedFolder()
        try blocked.recordFile(51, below: "Gone")
        let updated = try [reportID, oldID].map { try #require(blocked.manager.itemMetadata(ocId: $0)) }
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: blocked.server.account, remoteInterface: blocked.server.kit, dbManager: blocked.manager, scanLimits: .untimed, log: FileProviderLogMock()
        )
        let key = try #require(String(data: blocked.earlierAnchor.rawValue, encoding: .utf8))
        #expect(enumerator.changeBuffer.prime(key: key, finalAnchorRawValue: blocked.earlierAnchor.rawValue, updated: updated, deleted: []))
        let fixture = try UnknownItemFixture(restarting: blocked)
        defer { fixture.finish() }

        #expect(try await fixture.read() == [reportID])
        fixture.putLaterFileOnServer()
        #expect(try await fixture.read().contains(laterID))
        #expect(try fixture.failures() == [oldID: .folderMissing])
    }

    /// macOS goes on from the anchor of the enumerator that left the item out.
    @Test(arguments: Reading.allCases)
    func anItemSetAsideIsDeliveredOnceItsFolderCanBeRead(reading: Reading) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        let enumerator = try fixture.provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        let next: NSFileProviderSyncAnchor = await UnknownItemFixture.waitForAnswer { answer in enumerator.currentSyncAnchor? { answer($0!) } }
        _ = try await fixture.read(reading, with: enumerator)
        try #require(try fixture.failures() == [oldID: .folderMissing])

        fixture.putFolderOnServer("Gone", number: 50, file: 51)

        #expect(try await fixture.read(from: next).contains(oldID))
        #expect(try fixture.failures().isEmpty)
    }

    /// The upload also counts as the hand-over, so no search offers the item again.
    @Test func anItemSetAsideThatIsUploadedLeavesNoFailure() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        let folder = try #require(fixture.manager.itemMetadata(ocId: folderID))
        fixture.manager.removeItemMetadata(ocId: folderID)
        fixture.server.answer { $0.path.contains("/Folder") || $0.headers["Depth"] == "1" ? DAVServerMock.davError(404, "NotFound") : nil }
        _ = try await fixture.read(.items)
        try #require(try fixture.failures() == [reportID: .folderMissing])

        fixture.server.answer(with: nil)
        fixture.manager.addItemMetadata(folder)
        #expect(try await fixture.modify().error == nil)

        #expect(try fixture.failures().isEmpty)
    }

    /// The batch holds an older state of the item than the database, so macOS does not get it.
    @Test func anItemLeftOutOfABatchStaysAFailure() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        #expect(fixture.manager.setAside([reportID], because: .temporary))
        var older = try #require(fixture.manager.itemMetadata(ocId: reportID))
        older.etag = "v0"
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, scanLimits: .untimed, log: FileProviderLogMock()
        )
        let key = try #require(String(data: fixture.earlierAnchor.rawValue, encoding: .utf8))
        #expect(enumerator.changeBuffer.prime(key: key, finalAnchorRawValue: fixture.earlierAnchor.rawValue, updated: [older], deleted: []))

        #expect(try await fixture.read().isEmpty)
        #expect(try fixture.failures() == [reportID: .temporary])
    }

    /// Only macOS knows whether there is still something of it on this Mac.
    @Test func anItemSetAsideIsForgottenWhenMacOSNoLongerHasIt() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        try fixture.recordFile(53, below: "Lost", status: .uploadError)
        _ = try await fixture.read()

        fixture.keepOnMac(otherOldID)
        await fixture.provider.forgetItemsDeletedHere()

        #expect(fixture.manager.itemMetadata(ocId: oldID) == nil)
        #expect(fixture.manager.itemMetadata(ocId: otherOldID)?.deleted == false)
        #expect(try fixture.failures() == [otherOldID: .folderMissing])
    }

    @Test func anItemWithoutAFolderStaysWhileItemsAreAwaited() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        _ = try await fixture.read()
        fixture.manager.noteBackingStore(Data("first".utf8))
        fixture.manager.noteBackingStore(Data("second".utf8))

        fixture.keepOnMac()
        await fixture.provider.forgetItemsDeletedHere()

        #expect(fixture.manager.itemMetadata(ocId: oldID)?.deleted == false)
    }

    /// macOS asks the extension for an item it does not know, and passes the answer on.
    @Test(arguments: [true, false])
    func anAnswerOfTheExtensionProvesThatMacOSDoesNotHaveTheItem(isAsked: Bool) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        _ = try await fixture.read()
        fixture.provider.locateItem = { identifier in
            throw isAsked ? await fixture.lookUp(identifier.rawValue).error ?? CocoaError(.fileNoSuchFile) : CocoaError(.fileWriteUnknown)
        }

        await fixture.provider.forgetItemsDeletedHere()

        #expect((fixture.manager.itemMetadata(ocId: oldID) == nil) == isAsked)
        #expect(try fixture.failures().isEmpty == isAsked)
    }

    @Test(arguments: [CocoaError(.fileReadUnknown), NSFileProviderError(.providerNotFound)] as [any Error])
    func anotherErrorOfMacOSProvesNothing(error: any Error) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone")
        _ = try await fixture.read()
        fixture.provider.locateItem = { identifier in
            _ = await fixture.lookUp(identifier.rawValue)
            throw error
        }

        await fixture.provider.forgetItemsDeletedHere()

        #expect(try fixture.failures() == [oldID: .folderMissing])
    }

    // MARK: - A folder deleted while something in it is uploaded

    @Test(arguments: [nil, 4])
    func aFolderDeletedDuringAnUploadLeavesNothingBehind(chunkSize: Int?) async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder(chunkSize: chunkSize)
        defer { fixture.finish() }
        let isDeleted = OSAllocatedUnfairLock(initialState: false)
        fixture.server.run { request in
            guard request.method == "PUT", isDeleted.withLock({ deleted in defer { deleted = true }; return !deleted }) else { return }
            let etag = fixture.server["Folder"]?.etag ?? ""
            #expect(await fixture.delete(folderID, baseVersion: Data(etag.utf8)) == nil)
            // The server has no folder to write to.
            fixture.server.answer { request in
                let writesFile = request.method == "PUT" && request.path.contains("/dav/files/") || request.method == "MOVE"
                return writesFile ? DAVServerMock.davError(404, "NotFound") : nil
            }
        }

        let (_, error) = try await fixture.modify()
        #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
        try #require(isDeleted.withLock { $0 })
        #expect(fixture.manager.itemMetadata(ocId: folderID)?.deleted == true)

        fixture.keepOnMac()
        await fixture.provider.forgetItemsDeletedHere()
        #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)
        #expect(try fixture.failures().isEmpty)
        #expect(fixture.manager.remoteChunkStoreFolderNames()?.isEmpty == true)

        fixture.putLaterFileOnServer()
        #expect(try await fixture.read().contains(laterID))
        #expect(try fixture.failures().isEmpty)
    }

    /// The failure of an upload interrupted by the system is not recorded.
    @Test func aFolderDeletedAfterAFailedUploadLeavesNothingBehind() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        var failed = try #require(fixture.manager.itemMetadata(ocId: reportID))
        failed.status = Status.uploadError.rawValue
        failed.uploaded = false
        fixture.manager.addItemMetadata(failed)
        #expect(await fixture.delete(folderID, baseVersion: Data((fixture.server["Folder"]?.etag ?? "").utf8)) == nil)
        try #require(fixture.manager.itemMetadata(ocId: reportID)?.deleted == false)

        fixture.keepOnMac()
        await fixture.provider.forgetItemsDeletedHere()

        #expect(fixture.manager.itemMetadata(ocId: reportID) == nil)
    }

    /// macOS still has the edit, for example because the folder was deleted on another device.
    @Test func anEditMacOSStillHasIsKeptWhenItsFolderIsGone() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        try fixture.recordFile(51, below: "Gone", status: .uploadError)
        fixture.keepOnMac(oldID)

        await fixture.provider.forgetItemsDeletedHere()

        #expect(fixture.manager.itemMetadata(ocId: oldID)?.status == Status.uploadError.rawValue)
        #expect(try await fixture.read().allSatisfy { !$0.contains(oldID) })
        #expect(try fixture.failures() == [oldID: .folderMissing])
    }

    // MARK: - A folder created while its parent is listed

    @Test func aFolderCreatedDuringASearchIsNotReportedAsDeleted() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        let created = OSAllocatedUnfairLock(initialState: String?.none)
        let started = OSAllocatedUnfairLock(initialState: false)
        fixture.server.run { request in
            let listsTopLevelFolder = request.method == "PROPFIND" && request.headers["Depth"] == "1" && request.path.hasSuffix("/files/user")
            guard listsTopLevelFolder, started.withLock({ started in defer { started = true }; return !started }) else { return }
            let identifier: String? = await UnknownItemFixture.waitForAnswer { answer in
                _ = fixture.provider.createItem(
                    basedOn: ItemTemplate("template", "New", in: .rootContainer, contentType: .folder), fields: [.filename], contents: nil, request: NSFileProviderRequest()
                ) { item, _, _, _ in answer(item?.itemIdentifier.rawValue) }
            }
            created.withLock { $0 = identifier }
            // The server had read the folder before, and lists it anew when asked again.
            let listing = fixture.server.listing(of: ["", "Folder"])
            let isAnswered = OSAllocatedUnfairLock(initialState: false)
            fixture.server.answer { request in
                guard request.method == "PROPFIND", request.path.hasSuffix("/files/user"), request.headers["Depth"] == "1" else { return nil }
                return isAnswered.withLock { answered in defer { answered = true }; return answered ? nil : listing }
            }
        }

        let reported = try await fixture.read()

        let identifier = try #require(created.withLock { $0 })
        #expect(!reported.contains("deleted " + identifier))
        #expect(fixture.manager.itemMetadata(ocId: identifier)?.deleted == false)
    }

    // MARK: - An edit whose folder disappears before it is sent as a new file

    @Test func anEditIsNotReportedAsMissingWhenItsFolderDisappears() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = nil
        // A search marks the folder as deleted right after it was found.
        try fixture.manager.markDeletedWhenRecordedForTesting(ocId: folderID)
        let searches = OSAllocatedUnfairLock(initialState: 0)
        fixture.server.run { request in
            guard request.method == "SEARCH", searches.withLock({ $0 += 1; return $0 }) == 3 else { return }
            fixture.server["Folder"] = nil
        }

        let (_, error) = try await fixture.modify()

        // The fourth is the one after which the user is asked.
        #expect(searches.withLock { $0 } == 4)
        #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
        #expect(try fixture.failures() == [reportID: .deletedOnServer])
    }

    /// As a file whose name was ignored before, which exists only on this Mac.
    @Test func aFileNeverUploadedWaitsForTheUserWhenItsFolderIsGone() async throws {
        let fixture = try await UnknownItemFixture.withVisitedFolder()
        defer { fixture.finish() }
        var file = try #require(fixture.manager.itemMetadata(ocId: reportID))
        file.etag = ""
        file.uploaded = false
        try fixture.manager.insertForTesting(file)
        fixture.manager.deleteItemMetadata(ocId: folderID)
        for path in ["Folder/Report.txt", "Folder"] {
            fixture.server[path] = nil
        }

        let (_, error) = try await fixture.modify()

        #expect((error as? NSFileProviderError)?.code == .cannotSynchronize)
    }
}
