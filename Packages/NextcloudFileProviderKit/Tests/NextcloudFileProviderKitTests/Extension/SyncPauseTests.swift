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

private let reportPath = "Folder/Report.txt"
private let reportID = UnknownItemFixture.identifier(42)
private let folderID = UnknownItemFixture.identifier(41)
/// Large enough that a running upload is stopped: the server cannot have all of it.
private let large = Data(repeating: 1, count: 3 * 1024 * 1024)
private let mine = Data("edited here, in several chunks".utf8)

/// A change macOS offers, of the report or of a new file.
private struct Offer: CustomTestStringConvertible, Sendable {
    var isNew = false
    var contents = large

    var path: String { isNew ? "Folder/New.txt" : reportPath }
    var testDescription: String { isNew ? "new file" : "edit" }
}

/// An extension with a recorded `Folder/Report.txt`, and preferences of its own for the pause.
private struct Paused: Sendable {
    let fixture: UnknownItemFixture
    private let suite: String

    init(chunkSize: Int? = nil) async throws {
        suite = "com.nextcloud.SyncPauseTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        fixture = UnknownItemFixture(chunkSize: chunkSize, globalDefaults: defaults)
        fixture.server["Other"] = .init(number: 45, directory: true, etag: "other-1")
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: folderID, downloaded: nil, visitedDirectory: true), (ocId: reportID, downloaded: true, visitedDirectory: nil)])
        _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
    }

    var provider: FileProviderExtension { fixture.provider }
    var server: DAVServerMock { fixture.server }

    func finish() {
        fixture.finish()
        fixture.globalDefaults.removePersistentDomain(forName: suite)
    }

    func offer(_ offer: Offer) async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try offer.contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        // macOS always says a date. With it, the next attempt of the same contents uses the same folder of chunks.
        let date = Date(timeIntervalSinceReferenceDate: 0)
        return await UnknownItemFixture.waitForAnswer { answer in
            if offer.isNew {
                _ = provider.createItem(
                    basedOn: ItemTemplate("new", "New.txt", in: .init(folderID), contentType: .plainText, modifiedAt: date),
                    fields: [.contents, .filename], contents: url, request: NSFileProviderRequest()
                ) { answer($3) }
            } else {
                _ = provider.modifyItem(
                    ItemTemplate(reportID, "Report.txt", in: .init(folderID), contentType: .plainText, modifiedAt: date),
                    baseVersion: .init(contentVersion: Data("v1".utf8), metadataVersion: Data()),
                    changedFields: [.contents], contents: url, request: NSFileProviderRequest()
                ) { answer($3) }
            }
        }
    }

    func questions() async throws -> Int {
        let actions: PendingActions? = await UnknownItemFixture.waitForAnswer { answer in provider.getPendingActions { answer($0) } }
        return try #require(actions).questions.count
    }

    func failures() throws -> [OpenFailure] {
        try provider.failureLog.list().failures
    }

    /// Pauses once the server has a request which `matches`, and before it answers.
    ///
    /// - Returns: A stream with one value per such request.
    func requests(matching matches: @escaping @Sendable (DAVServerMock.Request) -> Bool) -> AsyncStream<Void> {
        let (arrivals, arrival) = AsyncStream<Void>.makeStream()
        server.run { request in
            if matches(request) { arrival.yield() }
        }
        return arrivals
    }
}

private func isUnreachable(_ error: (any Error)?) -> Bool {
    (error as? NSFileProviderError)?.code == .serverUnreachable
}

@Suite("Pausing synchronization", .timeLimit(.minutes(10)))
struct SyncPauseTests {
    @Test func thePauseIsSavedAndRefusesEveryTransfer() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        let fixture = paused.fixture
        paused.server.forgetRequests()

        paused.provider.setSyncPaused(true)

        #expect(fixture.globalDefaults.object(forKey: "blockSync") as? Bool == true)
        #expect(try await isUnreachable(fixture.createNew()))
        let folder: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = paused.provider.createItem(
                basedOn: ItemTemplate("folder", "Sub", in: .init(folderID), contentType: .folder), fields: [.filename], contents: nil,
                request: NSFileProviderRequest()
            ) { answer($3) }
        }
        #expect(isUnreachable(folder))
        #expect(try await isUnreachable(fixture.modify(fields: [.filename], name: "Renamed.txt").error))
        #expect(try await isUnreachable(fixture.modify(fields: [.parentItemIdentifier], parent: 45).error))
        #expect(await isUnreachable(fixture.delete()))
        #expect(await isUnreachable(fixture.download(reportID)))
        #expect(paused.server.requests.isEmpty)

        paused.provider.setSyncPaused(false)

        #expect(fixture.globalDefaults.object(forKey: "blockSync") == nil)
    }

    @Test(arguments: [Offer(), Offer(isNew: true)])
    fileprivate func pausingStopsARunningUploadWhichIsSentAfterResume(offer: Offer) async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        paused.server.answer { $0.method == "PUT" ? .unanswered : nil }
        let puts = paused.requests { $0.method == "PUT" }
        let answer = Task { try await paused.offer(offer) }
        _ = try await nextTestValue(from: puts)

        paused.provider.setSyncPaused(true)

        #expect(try await isUnreachable(answer.value))
        #expect(paused.server[offer.path]?.contents != offer.contents)
        #expect(try await paused.questions() == 0)

        paused.server.run(beforeAnswer: nil)
        paused.server.answer(with: nil)
        paused.provider.setSyncPaused(false)

        #expect(try await paused.offer(offer) == nil)
        #expect(paused.server[offer.path]?.contents == offer.contents)
        #expect(paused.server.files(in: "Folder").count == (offer.isNew ? 2 : 1))
        #expect(try await paused.questions() == 0)
        #expect(try paused.failures().isEmpty)
    }

    @Test(arguments: [Offer(contents: mine), Offer(isNew: true, contents: mine)])
    fileprivate func pausingAChunkedUploadKeepsItsChunks(offer: Offer) async throws {
        let paused = try await Paused(chunkSize: 10)
        defer { paused.finish() }
        try await stopInTheSecondChunk(of: offer, paused)

        paused.provider.setSyncPaused(false)

        #expect(try await paused.offer(offer) == nil)
        #expect(paused.server[offer.path]?.contents == offer.contents)
    }

    @Test(arguments: [Offer(contents: mine), Offer(isNew: true, contents: mine)])
    fileprivate func aPausedUploadStartsOverWhenTheServerDroppedItsChunks(offer: Offer) async throws {
        let paused = try await Paused(chunkSize: 10)
        defer { paused.finish() }
        try await stopInTheSecondChunk(of: offer, paused)
        paused.server.dropChunkFolders()

        paused.provider.setSyncPaused(false)

        #expect(try await paused.offer(offer) == nil)
        #expect(paused.server[offer.path]?.contents == offer.contents)
    }

    /// The answer to the assembly does not say how large the file became.
    @Test(arguments: [Offer(contents: mine), Offer(isNew: true, contents: mine)])
    fileprivate func aFileAssembledWithoutAChunkIsNotTakenForUploaded(offer: Offer) async throws {
        let paused = try await Paused(chunkSize: 10)
        defer { paused.finish() }
        try await stopInTheSecondChunk(of: offer, paused)
        paused.server.dropChunk("1")

        paused.provider.setSyncPaused(false)

        #expect(try await paused.offer(offer) != nil)
    }

    /// Stopped while the second of three chunks is on its way.
    private func stopInTheSecondChunk(of offer: Offer, _ paused: Paused) async throws {
        paused.server.answer { $0.method == "PUT" && $0.path.hasSuffix("/2") ? .unanswered : nil }
        let puts = paused.requests { $0.method == "PUT" && $0.path.hasSuffix("/2") }
        let answer = Task { try await paused.offer(offer) }
        _ = try await nextTestValue(from: puts)
        paused.server.forgetRequests()

        paused.provider.setSyncPaused(true)

        #expect(try await isUnreachable(answer.value))
        #expect(paused.server.chunkFolders.count == 1)
        #expect(paused.server.requests(method: "DELETE").isEmpty)

        paused.server.run(beforeAnswer: nil)
        paused.server.answer(with: nil)
    }

    /// The server has all of it, so its answer decides.
    @Test(arguments: [Offer(contents: mine), Offer(isNew: true, contents: mine)])
    fileprivate func anUploadAlreadySentIsAnsweredAsUsual(offer: Offer) async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        let (arrivals, arrival) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        paused.server.run { request in
            guard request.method == "PUT" else { return }
            arrival.yield()
            for await _ in held {}
        }
        let answer = Task { try await paused.offer(offer) }
        _ = try await nextTestValue(from: arrivals)

        paused.provider.setSyncPaused(true)
        release.finish()

        #expect(try await answer.value == nil)
        #expect(paused.server[offer.path]?.contents == offer.contents)
    }

    @Test func pausingCancelsARunningDownload() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        paused.server.answer { $0.method == "GET" && $0.path.hasSuffix(reportPath) ? .unanswered : nil }
        let gets = paused.requests { $0.method == "GET" && $0.path.hasSuffix(reportPath) }
        let answer = Task { await paused.fixture.download(reportID) }
        _ = try await nextTestValue(from: gets)

        paused.provider.setSyncPaused(true)

        #expect(await isUnreachable(answer.value))
        #expect(try paused.failures().isEmpty)
    }

    @Test func aRefusedDownloadIsNotListed() async throws {
        let paused = try await Paused()
        defer { paused.finish() }

        paused.provider.setSyncPaused(true)

        #expect(await isUnreachable(paused.fixture.download(reportID)))
        #expect(try paused.failures().isEmpty)
    }

    @Test func noThumbnailIsFetchedWhilePaused() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        paused.provider.thumbnailFetcher = { _, _, _, _, _, _, _, _, _ in
            Issue.record("Thumbnails must not be fetched while paused")
            return Progress()
        }
        paused.provider.setSyncPaused(true)

        let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = paused.provider.fetchThumbnails(
                for: [.init(reportID)], requestedSize: CGSize(width: 64, height: 64),
                perThumbnailCompletionHandler: { _, _, _ in }, completionHandler: { answer($0) }
            )
        }

        #expect(isUnreachable(error))
    }

    @Test func accountSetupSendsNothingWhilePaused() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let provider = FileProviderExtension(
            domain: .init(identifier: .init(UUID().uuidString), displayName: "Test"), ncKit: paused.server.kit,
            databaseDirectory: directory, globalDefaults: paused.fixture.globalDefaults
        )
        defer { provider.invalidate() }
        let (retries, retry) = AsyncStream<Void>.makeStream()
        provider.didHandleRetry = { retry.yield() }
        provider.waitBeforeRetry = { _ in }
        paused.provider.setSyncPaused(true)
        paused.server.forgetRequests()

        let error = await setUp(provider, with: paused.server.account)

        #expect(error == NSError(.connection))
        var handled = retries.makeAsyncIterator()
        for _ in AuthenticationTimeouts { _ = await handled.next() }
        #expect(paused.server.requests.isEmpty)
    }

    /// A stopped call can end after the pause is over.
    @Test func aCallStoppedByAPauseEndsAsHeldAfterTheResume() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        paused.server.answer { $0.method == "PUT" ? .unanswered : nil }
        let puts = paused.requests { $0.method == "PUT" }
        let upload = Task { try await paused.offer(Offer()) }
        _ = try await nextTestValue(from: puts)

        paused.provider.setSyncPaused(true)
        paused.provider.setSyncPaused(false)

        #expect(try await isUnreachable(upload.value))

        // Of another domain: a file whose edit waits is not downloaded.
        let other = try await Paused()
        defer { other.finish() }
        other.server.answer { $0.method == "GET" ? .unanswered : nil }
        let gets = other.requests { $0.method == "GET" && $0.path.hasSuffix(reportPath) }
        let download = Task { await other.fixture.download(reportID) }
        _ = try await nextTestValue(from: gets)

        other.provider.setSyncPaused(true)
        other.provider.setSyncPaused(false)

        #expect(await isUnreachable(download.value))
        #expect(try other.failures().filter { $0.operation == .fetch }.isEmpty)
    }

    /// The other account of the same process, which the app has not reached yet.
    @Test func aResumeReleasesEveryDomain() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        let other = UnknownItemFixture(globalDefaults: paused.fixture.globalDefaults)
        defer { other.finish() }
        try await other.recordItems()
        other.provider.setSyncPaused(true)

        paused.provider.setSyncPaused(false)

        #expect(try await other.createNew() == nil)
    }

    @Test func aDateAloneIsNotHeldBack() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        paused.provider.setSyncPaused(true)
        paused.server.forgetRequests()

        #expect(try await paused.fixture.modify(fields: [.contentModificationDate]).error == nil)

        #expect(paused.server.requests.isEmpty)
        #expect(try paused.failures().isEmpty)
    }

    @Test func aRefusedListingIsNotListedAsAFailure() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        let held = try paused.provider.enumerator(for: .init(folderID), request: NSFileProviderRequest())
        defer { held.invalidate() }
        paused.provider.setSyncPaused(true)
        paused.server.forgetRequests()

        #expect(throws: NSFileProviderError.self) { try paused.provider.enumerator(for: .init(folderID), request: NSFileProviderRequest()) }
        let observer = RecordingObserver()
        held.enumerateItems(for: observer, startingAt: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        let refusal = await #expect(throws: NSFileProviderError.self) { try await observer.identifiers() }
        // The mark by which it is not listed stays inside the extension.
        #expect(!PausedRead.isRefusal(refusal))

        #expect(paused.server.requests.isEmpty)
        #expect(try paused.failures().isEmpty)
    }

    @Test func aRunningSearchForChangesReadsNothingMoreAfterAPause() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        paused.server["Folder"]?.etag = "folder-2"
        paused.server.forgetRequests()
        let provider = paused.provider
        paused.server.run { request in
            if request.method == "PROPFIND" { provider.setSyncPaused(true) }
        }
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let anchor: NSFileProviderSyncAnchor = await UnknownItemFixture.waitForAnswer { answer in
            enumerator.currentSyncAnchor? { answer($0!) }
        }
        let observer = RecordingObserver()

        enumerator.enumerateChanges?(for: observer, from: anchor)
        _ = try await observer.identifiers()

        #expect(paused.server.requests(method: "PROPFIND").count == 1)
    }

    @Test func aRunningListingOfKeptFoldersStopsAndGoesOnAfterwards() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        for identifier in [folderID, UnknownItemFixture.identifier(45)] {
            let folder = try #require(paused.fixture.manager.itemMetadata(ocId: identifier))
            _ = try paused.fixture.manager.set(keepDownloaded: true, for: folder)
        }
        paused.server.forgetRequests()
        let provider = paused.provider
        paused.server.run { request in
            if request.method == "PROPFIND" { provider.setSyncPaused(true) }
        }

        await provider.completeKeptFolders()

        #expect(paused.server.requests(method: "PROPFIND").count == 1)
        paused.server.run(beforeAnswer: nil)
        provider.setSyncPaused(false)
        await provider.completeKeptFolders()
        #expect(paused.server.requests(method: "PROPFIND").count == 2)
    }

    /// The app counts them, although the list it gets is cut.
    @Test func theHeldChangesBeyondTheListAreNamed() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        let manager = paused.fixture.manager
        let date = Date(timeIntervalSinceReferenceDate: 0)
        for number in 1 ... 502 {
            let operation = SyncOperation(kind: .create, item: .init("new \(number)"), parent: .init(folderID), name: "\(number).txt")
            // The two oldest are cut off; one of them failed for a reason of its own.
            try manager.record(.failed(number == 2 ? .storageFull : .serverUnreachable), to: operation, at: date + TimeInterval(number))
        }

        let list = try paused.provider.failureLog.list()

        #expect(list.totalCount == 502)
        #expect(list.unlistedWaitingForServer == ["new 1"])
    }

    /// Reading decided it, which holds after the pause too.
    @Test func aDeletionRejectedWhileAPauseBeganStaysRejected() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        paused.server[reportPath]?.etag = "v2"
        paused.server[reportPath]?.contents = Data("changed elsewhere".utf8)
        let provider = paused.provider
        paused.server.run { request in
            if request.method == "PROPFIND" { provider.setSyncPaused(true) }
        }

        let error = await paused.fixture.delete()

        #expect((error as? NSFileProviderError)?.code == .deletionRejected)
    }

    /// So that the app keeps its connection to an extension which serves the account.
    @Test func anAccountAlreadySetUpIsConfirmedWithoutTheServer() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        // The fixture hands the account over without saving it, and a setup is compared with the saved one.
        paused.provider.config.saveAccount(paused.server.account)
        paused.provider.setSyncPaused(true)
        paused.server.forgetRequests()

        let error = await setUp(paused.provider, with: paused.server.account)

        #expect(error == nil)
        #expect(paused.server.requests.isEmpty)
    }

    /// A listing after the refusal must not make the edit look like one of the newer version.
    @Test func anEditOfAFileChangedMeanwhileBecomesAQuestion() async throws {
        let paused = try await Paused()
        defer { paused.finish() }
        let offer = Offer(contents: mine)
        paused.provider.setSyncPaused(true)
        #expect(try await isUnreachable(paused.offer(offer)))
        let theirs = Data("changed elsewhere".utf8)
        paused.server[reportPath]?.contents = theirs
        paused.server[reportPath]?.etag = "v2"
        paused.provider.setSyncPaused(false)
        _ = try await paused.fixture.listFolder()

        let error = try await paused.offer(offer)

        #expect(error != nil)
        #expect(paused.server[reportPath]?.contents == theirs)
    }

    private func setUp(_ provider: FileProviderExtension, with account: Account) async -> NSError? {
        await UnknownItemFixture.waitForAnswer { answer in
            provider.setupDomainAccount(
                user: account.username, userId: account.id, serverUrl: account.serverUrl, password: account.password
            ) { answer($0) }
        }
    }
}
