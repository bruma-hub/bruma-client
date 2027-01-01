//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

/// macOS deletes an item reported as missing, so only the server can say that it is.
/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    private static func isRetried(_ error: (any Error)?) -> Bool {
        (error as? CocoaError)?.code == .fileWriteUnknown || (error as? NSFileProviderError)?.code == .serverUnreachable
    }

    private static func isMissing(_ error: (any Error)?) -> Bool {
        (error as? NSFileProviderError)?.code == .noSuchItem
    }

    // MARK: - Items the database lacks

    @Test func anUnknownItemOnTheServerIsAnswered() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let identifier = UnknownItemFixture.identifier(42)

        let (found, lookupError) = await fixture.lookUp()
        #expect(lookupError == nil)
        #expect(found == identifier)
        fixture.manager.removeItemMetadata(ocId: identifier)
        let (contents, _, fetchError) = await fixture.fetch()
        #expect(fetchError == nil)
        #expect(contents == Data("server".utf8))
    }

    @Test(arguments: [false, true])
    func anUnknownFolderOnTheServerIsListed(changes: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        #expect(try await fixture.listFolder(changes: changes).contains(UnknownItemFixture.identifier(42)))
    }

    @Test func anUnknownItemTheServerDoesNotHaveIsMissing() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = nil
        fixture.server["Folder"] = nil

        #expect(await Self.isMissing(fixture.lookUp().error))
        #expect(await Self.isMissing(fixture.fetch().error))
        #expect(await fixture.delete() == nil)
        for changes in [false, true] {
            await #expect(performing: { _ = try await fixture.listFolder(changes: changes) }, throws: Self.isMissing)
        }
        #expect(fixture.server.requests(method: "DELETE").isEmpty)
    }

    enum SilentServer: CaseIterable {
        case page, emptyNotFound, unavailable, searchFails

        func reply(to request: DAVServerMock.Request) -> DAVServerMock.Reply? {
            switch self {
                case .page: .page(200)
                case .emptyNotFound: .init(status: 404)
                case .unavailable: DAVServerMock.davError(503, "ServiceUnavailable")
                case .searchFails: request.method == "SEARCH" ? .page(404) : nil
            }
        }
    }

    @Test(arguments: SilentServer.allCases)
    func anUnknownItemStaysWhenTheServerDoesNotSay(server: SilentServer) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server.answer { server.reply(to: $0) }

        #expect(await Self.isRetried(fixture.lookUp().error))
        #expect(await Self.isRetried(fixture.fetch().error))
        #expect(await Self.isRetried(fixture.delete()))
        #expect(try await Self.isRetried(fixture.create().error))
        for changes in [false, true] {
            await #expect(performing: { _ = try await fixture.listFolder(changes: changes) }, throws: Self.isRetried)
        }
        #expect(fixture.server.requests(method: "DELETE").isEmpty)
    }

    /// Nothing is known about the item then, not even whether it is unknown.
    @Test func aFailedDatabaseReadKeepsTheItem() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        fixture.server["Folder/Report.txt"] = nil
        fixture.server["Folder"] = nil
        let requestsBefore = fixture.server.requests.count
        try fixture.manager.breakTableForTesting(ItemMetadataRecord.databaseTableName)

        #expect(await Self.isRetried(fixture.lookUp().error))
        #expect(await Self.isRetried(fixture.fetch().error))
        #expect(await Self.isRetried(fixture.delete()))
        #expect(try await Self.isRetried(fixture.create().error))
        #expect(try await Self.isRetried(fixture.modify().1))
        await #expect(performing: { _ = try await fixture.listFolder() }, throws: Self.isRetried)

        #expect(!fixture.server.requests.dropFirst(requestsBefore).contains { ["SEARCH", "PUT", "DELETE"].contains($0.method) })
    }

    @Test func aDeletionOfAnUnknownItemIsConditional() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        #expect(await fixture.delete() == nil)

        #expect(fixture.file == nil)
        #expect(fixture.server.requests(method: "DELETE").map { $0.headers["If-Match"] } == ["\"v1\""])
    }

    /// The user decided about contents which are not the server's.
    @Test(arguments: [Data("v0".utf8), Data(), NSFileProviderItemVersion.beforeFirstSyncComponent])
    func aDeletionOfUnknownContentsIsRejected(baseVersion: Data) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        #expect(await (fixture.delete(baseVersion: baseVersion) as? NSFileProviderError)?.code == .deletionRejected)
        #expect(await (fixture.delete(UnknownItemFixture.identifier(41), baseVersion: baseVersion) as? NSFileProviderError)?.code == .deletionRejected)

        #expect(fixture.server.requests(method: "DELETE").isEmpty)
        #expect(fixture.file != nil)
    }

    enum UnlistedPlace: CaseIterable {
        case ownFolder, movedToAnotherFolder, lookedUpBefore
    }

    /// macOS having a folder on disk does not mean that this database ever told it about the folder's items.
    @Test(arguments: UnlistedPlace.allCases)
    func aDeletionInAFolderOnDiskNeedsTheServersVersion(place: UnlistedPlace) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Other"] = .init(number: 43, directory: true, etag: "other-1")
        let folder = UnknownItemFixture.identifier(place == .movedToAnotherFolder ? 43 : 41)
        #expect(await fixture.lookUp(folder).error == nil)
        try fixture.materialize(folder)
        let path = place == .movedToAnotherFolder ? "Other/Report.txt" : "Folder/Report.txt"
        fixture.server.move("Folder/Report.txt", to: path)
        fixture.server[path]?.etag = "v2"
        if place == .lookedUpBefore {
            #expect(await fixture.lookUp().error == nil)
        }

        #expect(await (fixture.delete(baseVersion: Data("v1".utf8)) as? NSFileProviderError)?.code == .deletionRejected)

        #expect(fixture.server.requests(method: "DELETE").isEmpty)
        #expect(fixture.server[path] != nil)
    }

    /// The version was the server's when the item was looked up, but no longer is.
    @Test func aDeletionStopsWhenTheServerHasANewerVersion() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        #expect(await fixture.lookUp().error == nil)
        fixture.server["Folder/Report.txt"]?.etag = "v2"

        #expect(await (fixture.delete(baseVersion: Data("v1".utf8)) as? NSFileProviderError)?.code == .deletionRejected)

        #expect(fixture.server.requests(method: "DELETE").isEmpty)
        #expect(fixture.file != nil)
    }

    @Test func aServerWhichStopsAnsweringHoldsUpOnlyItsOwnAccount() async throws {
        let stuck = UnknownItemFixture()
        defer { stuck.finish() }
        let other = UnknownItemFixture()
        defer { other.finish() }
        stuck.server.answer { $0.method == "SEARCH" ? .unanswered : nil }
        let searches = (0 ..< workingSetScanConcurrency).map { stuck.startLookUp(UnknownItemFixture.identifier(100 + $0)) }
        defer { searches.forEach { $0.progress.cancel() } }
        #expect(try await waitForCondition { stuck.server.requests(method: "SEARCH").count >= searches.count })
        try #require(stuck.server.requests(method: "SEARCH").count == searches.count)

        let waiting = stuck.startLookUp(UnknownItemFixture.identifier(42))
        let answered = other.startLookUp(UnknownItemFixture.identifier(42))
        #expect(try #require(await nextTestValue(from: answered.error)) == nil)

        waiting.progress.cancel()
        #expect(try #require(await nextTestValue(from: waiting.error)) != nil, "The wait for a free search ends with the request.")
        #expect(stuck.server.requests(method: "SEARCH").count == searches.count)
    }

    /// After the database was replaced, macOS can ask for every item at once.
    @Test func manyUnknownItemsShareTheLookupOfTheInstance() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let numbers = 100 ..< 130
        for number in numbers {
            fixture.server["\(number).txt"] = .init(number: number, etag: "e")
        }

        await withTaskGroup(of: Void.self) { group in
            for number in numbers {
                group.addTask { #expect(await fixture.lookUp(UnknownItemFixture.identifier(number)).error == nil) }
            }
        }
        #expect(fixture.server.requests(method: "PROPFIND").count == 1)
        #expect(fixture.server.requests(method: "SEARCH").count == numbers.count)

        for number in numbers {
            _ = await fixture.lookUp(UnknownItemFixture.identifier(number))
        }
        #expect(fixture.server.requests(method: "SEARCH").count == numbers.count, "A found item is recorded.")
    }

    /// An item needs its folder's identifier, so an unrecorded folder is read as well.
    @Test func anUnknownNestedItemCostsASearchAndAReadOfItsFolder() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let numbers = 100 ..< 110
        for number in numbers {
            fixture.server["Folder/\(number).txt"] = .init(number: number, etag: "e")
        }

        await withTaskGroup(of: Void.self) { group in
            for number in numbers {
                group.addTask { #expect(await fixture.lookUp(UnknownItemFixture.identifier(number)).error == nil) }
            }
        }

        #expect(fixture.server.requests(method: "SEARCH").count == numbers.count)
        let reads = fixture.server.requests(method: "PROPFIND")
        #expect(reads.filter { !$0.path.contains("Folder") }.count == 1)
        #expect(reads.filter { $0.path.contains("Folder") }.count <= numbers.count)

        for number in numbers {
            #expect(await fixture.lookUp(UnknownItemFixture.identifier(number)).error == nil)
        }
        #expect(fixture.server.requests(method: "SEARCH").count == numbers.count)
        #expect(fixture.server.requests(method: "PROPFIND").count == reads.count, "The items and the folder are recorded.")
    }

    /// The server never gave out such an identifier, so only this Mac can have the file and the server cannot confirm that it is gone.
    @Test(arguments: ["__fp/fs/docID(1234)", "00000042ocanotherserver"])
    func anIdentifierWhichIsNotTheServersKeepsTheFile(identifier: String) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        #expect(await Self.isRetried(fixture.lookUp(identifier).error))
        #expect(await Self.isRetried(fixture.lookUp(identifier).error))
        #expect(try await Self.isRetried(fixture.create(in: identifier).error))
        #expect(await fixture.delete(identifier) == nil)

        #expect(!fixture.server.requests.contains { ["SEARCH", "DELETE", "PUT"].contains($0.method) })
        #expect(fixture.server.requests(method: "PROPFIND").count == (identifier.hasPrefix("__fp") ? 0 : 1))
    }

    // MARK: - A new file in an unknown folder

    @Test func aNewFileFollowsItsRenamedFolder() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = nil
        fixture.server.move("Folder", to: "Renamed")

        let (identifier, error) = try await fixture.create()

        #expect(error == nil)
        #expect(fixture.server["Renamed/New.txt"]?.contents == fixture.edit)
        #expect(identifier == fixture.server["Renamed/New.txt"]?.ocId)
    }

    @Test func aNewFileNamesItsFolderOnceTheServerDoesNotHaveIt() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = nil
        fixture.server["Folder"] = nil

        let error = try #require(try await fixture.create().error as? NSFileProviderError)

        #expect(error.code == .noSuchItem)
        #expect(error.userInfo[NSFileProviderErrorNonExistentItemIdentifierKey] as? String == UnknownItemFixture.identifier(41))
    }

    // MARK: - Downloads

    @Test(arguments: [DAVServerMock.Reply.page(404), .init(status: 404)])
    func aDownloadAProxyCannotFindKeepsTheFile(reply: DAVServerMock.Reply) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        fixture.server.answer { $0.method == "GET" ? reply : nil }
        #expect(await Self.isRetried(fixture.fetch().error))

        fixture.server.answer { _ in reply }
        #expect(await Self.isRetried(fixture.fetch().error))

        fixture.server.answer(with: nil)
        fixture.server["Folder/Report.txt"] = nil
        #expect(await Self.isMissing(fixture.fetch().error))
    }

    private static let html = Data("<!DOCTYPE html><html><body>A page of the user</body></html>".utf8)

    enum Download: CaseIterable {
        case plain, compressed, weakened, withoutHeaders, newerVersion

        func headers(etag: String) -> [String: String] {
            switch self {
                case .plain: ["ETag": "\"\(etag)\"", "Content-Type": "text/html"]
                case .compressed: ["ETag": "\"\(etag)-gzip\"", "Content-Encoding": "gzip", "Content-Length": "31"]
                case .weakened: ["ETag": "W/\"\(etag)\""]
                case .withoutHeaders: [:]
                case .newerVersion: ["ETag": "\"v2\""]
            }
        }
    }

    @Test(arguments: Download.allCases)
    func aFileWhichIsAPageDownloads(download: Download) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"]?.contents = Self.html
        try await fixture.recordItems()
        if download == .newerVersion {
            fixture.server["Folder/Report.txt"]?.etag = "v2"
        }
        let reply = DAVServerMock.Reply(status: 200, headers: download.headers(etag: "v1"), body: Self.html)
        fixture.server.answer { $0.method == "GET" ? reply : nil }
        let readsBefore = fixture.server.requests(method: "PROPFIND").count

        let (contents, _, error) = await fixture.fetch()

        #expect(error == nil)
        #expect(contents == Self.html)
        let asksAgain = [.withoutHeaders, .newerVersion].contains(download)
        #expect(fixture.server.requests(method: "PROPFIND").count - readsBefore == (asksAgain ? 1 : 0))
    }

    enum ForeignDownload: CaseIterable {
        case page, pageWithETag, partial, everythingIsAPage
    }

    @Test(arguments: ForeignDownload.allCases)
    func aPageIsNotSavedAsTheFile(download: ForeignDownload) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        fixture.server.answer { request in
            guard request.method == "GET" || download == .everythingIsAPage else { return nil }
            var reply = DAVServerMock.Reply.page(200)
            switch download {
                case .pageWithETag: reply.headers["ETag"] = "\"65f0c1\""
                case .partial: reply = .init(status: 206, headers: ["ETag": "\"v1\"", "Content-Range": "bytes 0-2/6"], body: Data("ser".utf8))
                case .page, .everythingIsAPage: break
            }
            return reply
        }

        let (contents, _, error) = await fixture.fetch()

        #expect(contents == nil)
        #expect(Self.isRetried(error))
        #expect(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(42))?.downloaded == false)
    }
}
