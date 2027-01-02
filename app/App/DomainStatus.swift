// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
@preconcurrency import FileProvider
import OSLog
import Synchronization
import UniformTypeIdentifiers

/// What macOS knows about the items of a folder: which ones wait, why, and how much is being transferred.
extension DomainService {
    private static let requestLimit = Duration.seconds(10)

    func pendingItems(of folder: AccountFolder) async throws -> PendingItems {
        let manager = try manager(of: folder)
        let enumerator = manager.enumeratorForPendingItems()
        defer { enumerator.invalidate() }

        let listed = try await Self.pendingList(from: enumerator)
        let failed = listed.failed
        let paths = await Self.paths(of: failed, known: itemPaths, domain: folder.domain.identifier.rawValue) {
            try await Self.location(of: $0, in: manager)
        }
        let problems = zip(failed, paths).compactMap { SyncProblem(path: $1, name: $0.name, error: $0.error, itemIdentifier: $0.identifier.rawValue) }
        return PendingItems(
            problems: problems, isComplete: !enumerator.isMaximumSizeReached, waitingFiles: listed.waiting, folders: listed.folders
        )
    }

    func pendingItemChanges() -> AsyncStream<Void> { Self.notifications(named: .fileProviderPendingSetDidChange) }

    @concurrent func states(
        ofItemsAt paths: [String], in folder: AccountFolder
    ) async throws -> [String: ReportedItemState] {
        let location = try await location(of: folder)
        let isAccessing = location.startAccessingSecurityScopedResource()
        defer { if isAccessing { location.stopAccessingSecurityScopedResource() } }
        return Dictionary(uniqueKeysWithValues: paths.compactMap { path in
            Self.state(ofItemAt: location.appending(path: path)).map { (path, $0) }
        })
    }

    static func state(ofItemAt location: URL) -> ReportedItemState? {
        var status = stat()
        guard lstat(location.path(percentEncoded: false), &status) == 0 else {
            return [ENOENT, ENOTDIR].contains(errno) ? .missing : nil
        }
        let values = try? location.resourceValues(forKeys: [.ubiquitousItemIsExcludedFromSyncKey])
        return values?.ubiquitousItemIsExcludedFromSync.map { $0 ? .excluded : .synced }
    }

    func transfers(of folder: AccountFolder) -> AsyncStream<TransferProgress?> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            guard let manager = NSFileProviderManager(for: folder.domain) else {
                continuation.finish()
                return
            }
            let transfers = [manager.globalProgress(for: .uploading), manager.globalProgress(for: .downloading)]
            let update: @Sendable () -> Void = {
                continuation.yield(TransferProgress.total(transfers.compactMap { TransferProgress($0) }))
            }
            let observations = transfers.flatMap { progress in
                [
                    progress.observe(\.completedUnitCount) { _, _ in update() },
                    progress.observe(\.totalUnitCount) { _, _ in update() },
                    progress.observe(\.isFinished) { _, _ in update() },
                ]
            }
            continuation.onTermination = { _ in observations.forEach { $0.invalidate() } }
            update()
        }
    }

    func retryItems(of folder: AccountFolder, waitingFor errors: [NSFileProviderError.Code]) async -> Bool {
        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "DomainStatus")
        return await withTaskGroup(of: Bool.self) { group in
            for code in errors {
                group.addTask {
                    do {
                        let manager = try manager(of: folder)
                        try await Reply<Void>.value(within: Self.requestLimit) { reply in
                            manager.signalErrorResolved(NSFileProviderError(code)) { @Sendable error in
                                reply.finish(error.map { .failure($0) } ?? .success(()))
                            }
                        }
                        return true
                    } catch {
                        logger.error("macOS did not retry items: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                        return false
                    }
                }
            }
            return await group.reduce(true) { $0 && $1 }
        }
    }

    func offerAgain(_ identifier: String, in folder: AccountFolder) async throws {
        let manager = try manager(of: folder)
        try await ItemOffer(
            requestDate: { manager.requestModification(of: .lastUsedDate, forItemWithIdentifier: $0, completionHandler: $1) },
            locate: { try await Self.location(of: $0, in: manager) },
            requestIdentifier: { url, finish in
                NSFileProviderManager.getIdentifierForUserVisibleFile(at: url) { @Sendable _, _, error in finish(error) }
            },
            limit: Self.requestLimit
        ).offer(NSFileProviderItemIdentifier(identifier))
    }

    func manager(of folder: AccountFolder) throws -> NSFileProviderManager {
        guard let manager = NSFileProviderManager(for: folder.domain) else { throw NSFileProviderError(.providerNotFound) }
        return manager
    }

    static func failedItems(from enumerator: any NSFileProviderEnumerator) async throws -> [FailedItem] {
        try await pendingList(from: enumerator).failed
    }

    static func pendingList(from enumerator: any NSFileProviderEnumerator) async throws -> PendingList {
        var list = PendingList()
        var page: NSFileProviderPage? = NSFileProviderPage(Data())
        while let current = page {
            let observer = FailedItemObserver()
            page = try await Reply.value(within: requestLimit) { reply in
                observer.reply = reply
                enumerator.enumerateItems(for: observer, startingAt: current)
            }
            list.failed += observer.items
            list.waiting.formUnion(observer.waiting)
            list.folders.formUnion(observer.folders)
        }
        return list
    }

    /// One path per item: its name alone if macOS does not say where it is.
    ///
    /// - Parameter known: macOS is asked only about the items which are not in it, were renamed or moved since, or were
    ///   asked about too long ago.
    static func paths(
        of items: [FailedItem], known: ItemPaths = ItemPaths(), domain: String = "", now: Date = .now,
        location: (NSFileProviderItemIdentifier) async throws -> URL
    ) async -> [String] {
        let earlier = known.paths(of: domain)
        var found: [ItemPlace: ItemPaths.Answer] = [:]
        for item in items { found[item.place] = earlier[item.place] }
        let due = items.filter { found[$0.place]?.isFresh(at: now) != true }
        if !due.isEmpty, let root = try? await location(.rootContainer) {
            let parents = root.standardizedFileURL.pathComponents
            for item in due {
                do {
                    let components = try await location(item.identifier).standardizedFileURL.pathComponents
                    let isInside = components.starts(with: parents) && components.count > parents.count
                    let path = isInside ? components.dropFirst(parents.count).joined(separator: "/") : item.name
                    found[item.place] = ItemPaths.Answer(path: path, date: now)
                } catch EngineError.timedOut {
                    // The others would wait as long.
                    break
                } catch {
                    // Asked again the next time.
                    found[item.place] = nil
                }
            }
        }
        known.keep(found, of: domain)
        return items.map { found[$0.place]?.path ?? $0.name }
    }

    static func location(
        of identifier: NSFileProviderItemIdentifier, in manager: NSFileProviderManager
    ) async throws -> URL {
        try await Reply.value(within: requestLimit) { reply in
            manager.getUserVisibleURL(for: identifier) { @Sendable url, error in
                reply.finish(url.map { .success($0) } ?? .failure(error ?? NSFileProviderError(.noSuchItem)))
            }
        }
    }
}

struct PendingList: Sendable {
    var failed: [FailedItem] = []
    var waiting: Set<String> = []
    var folders: Set<String> = []
}

struct FailedItem: Sendable {
    let identifier: NSFileProviderItemIdentifier
    let name: String
    let error: NSError
    var parent = NSFileProviderItemIdentifier.rootContainer

    var place: ItemPlace { ItemPlace(identifier: identifier, parent: parent, name: name) }
}

/// What tells that an item was not renamed or moved. A renamed folder above it does not show here, so answers expire.
struct ItemPlace: Hashable, Sendable {
    let identifier, parent: NSFileProviderItemIdentifier
    let name: String
}

/// Where macOS said the waiting items are, by domain.
final class ItemPaths: Sendable {
    struct Answer: Sendable {
        static let lifetime: TimeInterval = 300

        let path: String
        let date: Date

        /// Not after the clock was set back.
        func isFresh(at now: Date) -> Bool { (0 ..< Self.lifetime).contains(now.timeIntervalSince(date)) }
    }

    private let known = Mutex<[String: [ItemPlace: Answer]]>([:])

    func paths(of domain: String) -> [ItemPlace: Answer] { known.withLock { $0[domain] ?? [:] } }

    /// Forgets the items which do not wait anymore.
    func keep(_ paths: [ItemPlace: Answer], of domain: String) { known.withLock { $0[domain] = paths } }
}

/// Collects the items of one page: those that wait, and why if it is an error.
final class FailedItemObserver: NSObject, NSFileProviderEnumerationObserver, Sendable {
    private struct State {
        var items: [FailedItem] = []
        var waiting: Set<String> = []
        var folders: Set<String> = []
        var reply: Reply<NSFileProviderPage?>?
    }

    private let state = Mutex(State())
    var items: [FailedItem] { state.withLock { $0.items } }
    var waiting: Set<String> { state.withLock { $0.waiting } }
    var folders: Set<String> { state.withLock { $0.folders } }
    var reply: Reply<NSFileProviderPage?>? {
        get { state.withLock { $0.reply } }
        set { state.withLock { $0.reply = newValue } }
    }

    func didEnumerate(_ updatedItems: [any NSFileProviderItem]) {
        let failed = updatedItems.compactMap { item in
            ((item.uploadingError ?? nil) ?? (item.downloadingError ?? nil)).map {
                FailedItem(identifier: item.itemIdentifier, name: item.filename, error: $0 as NSError, parent: item.parentItemIdentifier)
            }
        }
        // What stays on this Mac on purpose, or by a canceled upload, does not wait.
        let waiting = updatedItems.filter { item in
            guard let error = (item.uploadingError ?? nil) ?? (item.downloadingError ?? nil) else { return true }
            return SyncProblem(path: "", name: "", error: error) != nil
        }
        let folders = waiting.filter { $0.contentType?.conforms(to: .folder) == true }
        state.withLock {
            $0.items += failed
            $0.waiting.formUnion(waiting.map(\.itemIdentifier.rawValue))
            $0.folders.formUnion(folders.map(\.itemIdentifier.rawValue))
        }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { reply?.finish(.success(nextPage)) }
    func finishEnumeratingWithError(_ error: any Error) { reply?.finish(.failure(error)) }
}
