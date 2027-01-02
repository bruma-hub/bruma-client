//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import UniformTypeIdentifiers

/// Collects what an enumerator reports, for one page or batch.
final class RecordingObserver: NSObject, NSFileProviderEnumerationObserver, NSFileProviderChangeObserver, @unchecked Sendable {
    private let results = AsyncStream<Result<[String], any Error>>.makeStream()
    private var reported: [String] = []

    func identifiers() async throws -> [String] {
        guard let result = try await nextTestValue(from: results.stream) else { return [] }
        return try result.get()
    }

    func didEnumerate(_ items: [any NSFileProviderItemProtocol]) { reported += items.map(\.itemIdentifier.rawValue) }
    func didUpdate(_ items: [any NSFileProviderItemProtocol]) { reported += items.map(\.itemIdentifier.rawValue) }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) { reported += identifiers.map { "deleted " + $0.rawValue } }
    func finishEnumerating(upTo _: NSFileProviderPage?) { results.continuation.yield(.success(reported)) }
    func finishEnumeratingChanges(upTo _: NSFileProviderSyncAnchor, moreComing _: Bool) { results.continuation.yield(.success(reported)) }
    func finishEnumeratingWithError(_ error: any Error) { results.continuation.yield(.failure(error)) }
}

final class ItemTemplate: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let contentModificationDate: Date?

    init(_ identifier: String, _ filename: String, in parent: NSFileProviderItemIdentifier, contentType: UTType, modifiedAt: Date? = nil) {
        itemIdentifier = .init(identifier)
        self.filename = filename
        parentItemIdentifier = parent
        self.contentType = contentType
        contentModificationDate = modifiedAt
    }
}

/// An extension whose metadata database knows none of the server's items, as after the database was replaced.
struct UnknownItemFixture {
    let server: DAVServerMock
    let manager: FilesDatabaseManager
    let provider: FileProviderExtension
    /// By which the extension waits for a server that limits requests.
    let clock: TestClock
    /// Where the pause is saved. A test which pauses gives a suite of its own.
    nonisolated(unsafe) let globalDefaults: UserDefaults
    let edit = Data("local edit".utf8)

    init(offersTrash: Bool = false, locks: Bool = false, chunkSize: Int? = nil, globalDefaults: UserDefaults = .standard) {
        self.globalDefaults = globalDefaults
        server = DAVServerMock(features: .init(trash: offersTrash, locks: locks, chunkSize: chunkSize))
        manager = DatabaseTestSuites.makeManager(account: server.account)
        let clock = TestClock()
        self.clock = clock
        provider = FileProviderExtension(
            domain: .init(identifier: .init(UUID().uuidString), displayName: "Test"), ncKit: server.kit, globalDefaults: globalDefaults, rateLimit: RateLimit(now: { clock.now })
        )
        provider.ncAccount = server.account
        provider.dbManager = manager
        provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())
        server["Folder"] = .init(number: 41, directory: true, etag: "folder-1")
        server["Folder/Report.txt"] = .init(number: 42, etag: "v1", contents: Data("server".utf8))
    }

    /// The same domain in a new process: the database is opened again and nothing else is kept.
    init(restarting previous: UnknownItemFixture) throws {
        previous.provider.invalidate()
        server = previous.server
        let databaseURL = try #require(previous.manager.databaseURL)
        manager = try FilesDatabaseManager(
            account: server.account,
            databaseDirectory: databaseURL.deletingLastPathComponent(),
            fileProviderDomainIdentifier: .init(databaseURL.deletingPathExtension().lastPathComponent),
            log: FileProviderLogMock(),
            defaults: DatabaseTestSuites.defaults,
            notificationCenter: NotificationCenter()
        )
        let clock = previous.clock
        self.clock = clock
        globalDefaults = previous.globalDefaults
        provider = FileProviderExtension(
            domain: .init(identifier: .init(UUID().uuidString), displayName: "Test"), ncKit: server.kit, globalDefaults: globalDefaults, rateLimit: RateLimit(now: { clock.now })
        )
        provider.ncAccount = server.account
        provider.dbManager = manager
        provider.ignoredFiles = previous.provider.ignoredFiles
    }

    static func waitForAnswer<Answer: Sendable>(_ request: (@escaping @Sendable (Answer) -> Void) -> Void) async -> Answer {
        await withCheckedContinuation { continuation in
            request { continuation.resume(returning: $0) }
        }
    }

    func lookUp(_ identifier: String = identifier(42)) async -> (identifier: String?, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.item(for: .init(identifier), request: NSFileProviderRequest()) { answer(($0?.itemIdentifier.rawValue, $1)) }
        }
    }

    /// - Returns: The progress macOS can cancel, and the reported error.
    func startLookUp(_ identifier: String) -> (progress: Progress, error: AsyncStream<(any Error)?>) {
        let (errors, continuation) = AsyncStream<(any Error)?>.makeStream()
        let progress = provider.item(for: .init(identifier), request: NSFileProviderRequest()) { continuation.yield($1) }
        return (progress, errors)
    }

    /// macOS has the folder on disk, whether or not it was ever listed.
    func materialize(_ identifier: String) throws {
        manager.setMaterializationStates([(ocId: identifier, downloaded: nil, visitedDirectory: true)])
        try #require(manager.itemMetadata(ocId: identifier)?.visitedDirectory == true)
    }

    /// - Returns: With the content version macOS holds as the base from then on.
    func fetch() async -> (contents: Data?, version: Data, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.fetchContents(for: .init(Self.identifier(42)), version: nil, request: NSFileProviderRequest()) { url, item, error in
                answer((url.flatMap { try? Data(contentsOf: $0) }, item.flatMap { $0.itemVersion?.contentVersion } ?? Data(), error))
                if let url { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    /// macOS 26 always asks for a recursive deletion, also of an empty folder.
    func delete(
        _ identifier: String = identifier(42), baseVersion: Data = Data("v1".utf8), options: NSFileProviderDeleteItemOptions = .recursive
    ) async -> (any Error)? {
        await Self.waitForAnswer { answer in
            _ = provider.deleteItem(
                identifier: .init(identifier),
                baseVersion: .init(contentVersion: baseVersion, metadataVersion: Data()),
                options: options,
                request: NSFileProviderRequest()
            ) { answer($0) }
        }
    }

    func create(in parent: String = identifier(41)) async throws -> (identifier: String?, error: (any Error)?) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate("template", "New.txt", in: .init(parent), contentType: .plainText),
                fields: [.contents, .filename],
                contents: url,
                request: NSFileProviderRequest()
            ) { item, _, _, error in answer((item?.itemIdentifier.rawValue, error)) }
        }
    }

    func createNew(_ name: String = "New.txt", as identifier: String = "template", in parent: String = identifier(41)) async throws -> (any Error)? {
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
                ItemTemplate(identifier, name, in: .init(Self.identifier(41)), contentType: .plainText),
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

    /// Lists the folder's items as macOS does, or its changes.
    func listFolder(changes: Bool = false) async throws -> [String] {
        let enumerator = try provider.enumerator(for: .init(Self.identifier(41)), request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        if changes {
            let anchor: NSFileProviderSyncAnchor = await Self.waitForAnswer { answer in
                enumerator.currentSyncAnchor? { answer($0!) }
            }
            let observer = RecordingObserver()
            enumerator.enumerateChanges?(for: observer, from: anchor)
            return try await observer.identifiers()
        }
        let observer = RecordingObserver()
        enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
        return try await observer.identifiers()
    }

    /// Record the server's items, as after macOS listed them.
    func recordItems() async throws {
        for path in ["", "/Folder"] {
            let listing = await Enumerator.readServerUrl(
                server.account.davFilesUrl + path, account: server.account, remoteInterface: server.kit, dbManager: manager, log: FileProviderLogMock()
            )
            try #require(listing.error == nil)
        }
    }

    func finish() {
        provider.invalidate()
        server.stop()
    }

    var file: DAVServerMock.Entry? {
        server["Folder/Report.txt"]
    }

    static func identifier(_ number: Int) -> String {
        DAVServerMock.Entry(number: number, etag: "").ocId
    }

    func modify(
        baseVersion: Data = Data("v1".utf8),
        fields: NSFileProviderItemFields = [.contents],
        options: NSFileProviderModifyItemOptions = [],
        name: String = "Report.txt",
        parent: Int = 41,
        contentType: UTType = .plainText
    ) async throws -> (identifier: String?, error: (any Error)?) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edit.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await withCheckedContinuation { continuation in
            _ = provider.modifyItem(
                ItemTemplate(Self.identifier(42), name, in: .init(Self.identifier(parent)), contentType: contentType),
                baseVersion: .init(contentVersion: baseVersion, metadataVersion: Data()),
                changedFields: fields,
                contents: fields.contains(.contents) ? url : nil,
                options: options,
                request: NSFileProviderRequest()
            ) { item, _, _, error in
                continuation.resume(returning: (item?.itemIdentifier.rawValue, error))
            }
        }
    }
}
