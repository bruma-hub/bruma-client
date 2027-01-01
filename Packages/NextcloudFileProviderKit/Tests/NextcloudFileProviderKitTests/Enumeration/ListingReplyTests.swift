//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
@testable import TestInterface

/// A reply which is not a listing says nothing about the folder, so it must never empty or remove it.
@Suite("Replies which are not listings", .serialized)
struct ListingReplyTests {
    enum BadReply: CaseIterable {
        case page, truncatedListing, emptyMultistatus, listingOfAnotherFolder, listingWithoutTheFolder, listingWithStatus200

        func reply(for server: DAVServerMock, path: String) -> DAVServerMock.Reply {
            let child = path.isEmpty ? "Report.txt" : path + "/Report.txt"
            let valid = Self.multistatus(hrefs: [path, child], userId: server.account.id)
            return switch self {
                case .page: .page(200)
                case .truncatedListing: .init(status: 207, body: valid.dropLast(40))
                case .emptyMultistatus: .init(status: 207, body: Self.multistatus(hrefs: [], userId: server.account.id))
                case .listingOfAnotherFolder: .init(status: 207, body: Self.multistatus(hrefs: ["Elsewhere"], userId: server.account.id))
                case .listingWithoutTheFolder: .init(status: 207, body: Self.multistatus(hrefs: [child], userId: server.account.id))
                case .listingWithStatus200: .init(status: 200, body: valid)
            }
        }

        private static func multistatus(hrefs: [String], userId: String) -> Data {
            let responses = hrefs.enumerated().map { index, path in
                "<d:response><d:href>/remote.php/dav/files/\(userId)/\(path)</d:href><d:propstat><d:prop><oc:id>0000090\(index)x</oc:id><d:getetag>&quot;e&quot;</d:getetag><d:resourcetype>\(path.hasSuffix(".txt") ? "" : "<d:collection/>")</d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }.joined()
            return Data(#"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">\#(responses)</d:multistatus>"#.utf8)
        }
    }

    enum Container: CaseIterable {
        case topLevel, folder

        var path: String {
            self == .topLevel ? "" : "Folder"
        }
    }

    private static func isListing(_ request: DAVServerMock.Request, of path: String) -> Bool {
        let folder = path.isEmpty ? "/files/user" : "/files/user/\(path)"
        return request.method == "PROPFIND" && (request.path.hasSuffix(folder) || request.path.hasSuffix(folder + "/"))
    }

    private func makeServer() -> DAVServerMock {
        let server = DAVServerMock()
        server["Report.txt"] = .init(number: 101, etag: "a")
        server["Folder"] = .init(number: 102, directory: true, etag: "b")
        server["Folder/Report.txt"] = .init(number: 103, etag: "c")
        return server
    }

    private func enumerator(for container: Container, server: DAVServerMock, manager: FilesDatabaseManager) throws -> Enumerator {
        try Enumerator(
            enumeratedItemIdentifier: container == .topLevel ? .rootContainer : .init(#require(server["Folder"]).ocId),
            account: server.account,
            remoteInterface: server.kit,
            dbManager: manager,
            log: FileProviderLogMock()
        )
    }

    private func listEverything(on server: DAVServerMock, into manager: FilesDatabaseManager) async throws {
        for container in Container.allCases {
            let observer = try MockEnumerationObserver(enumerator: enumerator(for: container, server: server, manager: manager))
            try await observer.enumerateItems()
            try #require(!observer.items.isEmpty)
        }
    }

    @Test(arguments: Container.allCases, BadReply.allCases)
    func neverEmptyAFolder(container: Container, badReply: BadReply) async throws {
        for knowsCapabilities in [true, false] {
            let server = makeServer()
            defer { server.stop() }
            let manager = DatabaseTestSuites.makeManager(account: server.account)
            if knowsCapabilities {
                _ = await server.kit.currentCapabilities(account: server.account)
            } else {
                server.answer { $0.path.hasSuffix("/capabilities") ? .page(200) : nil }
            }
            try await listEverything(on: server, into: manager)
            let rowsBefore = manager.itemMetadatas(account: server.account.ncKitAccount).filter { !$0.deleted }.map(\.ocId).sorted()

            let reply = badReply.reply(for: server, path: container.path)
            server.answer { request in
                if Self.isListing(request, of: container.path) { return reply }
                return !knowsCapabilities && request.path.hasSuffix("/capabilities") ? .page(200) : nil
            }

            let items = try MockEnumerationObserver(enumerator: enumerator(for: container, server: server, manager: manager))
            await #expect(throws: NSFileProviderError(.serverUnreachable), "items, capabilities known: \(knowsCapabilities)") {
                try await items.enumerateItems()
            }
            #expect(items.items.isEmpty)

            let changes = try MockChangeObserver(enumerator: enumerator(for: container, server: server, manager: manager))
            await #expect(throws: NSFileProviderError(.serverUnreachable), "changes, capabilities known: \(knowsCapabilities)") {
                try await changes.enumerateChanges()
            }
            #expect(changes.deletedItemIdentifiers.isEmpty)
            #expect(manager.itemMetadatas(account: server.account.ncKitAccount).filter { !$0.deleted }.map(\.ocId).sorted() == rowsBefore)
        }
    }

    @Test func aFolderTheServerNoLongerHasIsRemoved() async throws {
        let server = makeServer()
        defer { server.stop() }
        let manager = DatabaseTestSuites.makeManager(account: server.account)
        try await listEverything(on: server, into: manager)
        let folder = try #require(server["Folder"]).ocId
        let changes = try MockChangeObserver(enumerator: enumerator(for: .folder, server: server, manager: manager))
        let items = try MockEnumerationObserver(enumerator: enumerator(for: .folder, server: server, manager: manager))
        server["Folder/Report.txt"] = nil
        server["Folder"] = nil

        try await changes.enumerateChanges()
        #expect(changes.deletedItemIdentifiers.map(\.rawValue) == [folder])

        await #expect(throws: NSFileProviderError.self) { try await items.enumerateItems() }
        #expect((items.error as? NSFileProviderError)?.code == .noSuchItem)
    }

    /// A proxy answers 404 for every address while the server behind it is down.
    @Test(arguments: Container.allCases, [DAVServerMock.Reply.page(404), .init(status: 404)])
    func aProxyWhichFindsNothingRemovesNothing(container: Container, reply: DAVServerMock.Reply) async throws {
        let server = makeServer()
        defer { server.stop() }
        let manager = DatabaseTestSuites.makeManager(account: server.account)
        try await listEverything(on: server, into: manager)
        server.answer { _ in reply }

        let items = try MockEnumerationObserver(enumerator: enumerator(for: container, server: server, manager: manager))
        await #expect(throws: (any Error).self) { try await items.enumerateItems() }
        #expect((items.error as? NSFileProviderError)?.code != .noSuchItem)

        let changes = try MockChangeObserver(enumerator: enumerator(for: container, server: server, manager: manager))
        await #expect(throws: (any Error).self) { try await changes.enumerateChanges() }
        #expect((changes.error as? NSFileProviderError)?.code != .noSuchItem)
        #expect(changes.deletedItemIdentifiers.isEmpty)
    }

    /// The parent's listing decides whether a missing folder was deleted, so it must be a listing too.
    @Test(arguments: [BadReply.page, .truncatedListing, .emptyMultistatus])
    func aMissingFolderStaysUntilItsParentConfirmsIt(badReply: BadReply) async throws {
        let server = makeServer()
        defer { server.stop() }
        let manager = DatabaseTestSuites.makeManager(account: server.account)
        try await listEverything(on: server, into: manager)
        let changes = try MockChangeObserver(enumerator: enumerator(for: .folder, server: server, manager: manager))
        server["Folder"] = nil
        let reply = badReply.reply(for: server, path: "")
        server.answer { Self.isListing($0, of: "") ? reply : nil }

        try await changes.enumerateChanges()

        #expect(changes.deletedItemIdentifiers.isEmpty)
        #expect(manager.itemMetadatas(account: server.account.ncKitAccount).contains { $0.fileName == "Folder" && !$0.deleted })
    }

    /// A page in the middle of a listing carries no entry for the folder, so it is checked by itself.
    @Test(arguments: [BadReply.page, .truncatedListing])
    func aFollowUpPageWhichIsNoListingFailsTheEnumeration(badReply: BadReply) async throws {
        let server = makeServer()
        defer { server.stop() }
        let manager = DatabaseTestSuites.makeManager(account: server.account)
        let reply = badReply.reply(for: server, path: "")

        for offset in [0, 2] {
            server.answer { Self.isListing($0, of: "") && offset > 0 ? reply : nil }
            let result = await Enumerator.readServerUrl(
                server.account.davFilesUrl,
                pageSettings: (page: nil, index: offset / 2, size: 2),
                account: server.account,
                remoteInterface: server.kit,
                dbManager: manager,
                log: FileProviderLogMock()
            )
            #expect((result.error == nil) == (offset == 0))
        }
    }
}
