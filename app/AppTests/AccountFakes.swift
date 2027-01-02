// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import Foundation
import NextcloudFileProviderXPC
import Synchronization

struct Refused: Error {}

/// Holds a step until the test opens it. Cancellation does not open it.
final class StepGate: Sendable {
    private struct State {
        var isOpen = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())
    var isReached: Bool { state.withLock { !$0.waiting.isEmpty } }
    var isOpen: Bool { state.withLock { $0.isOpen } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock {
                if !$0.isOpen { $0.waiting.append(continuation) }
                return $0.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }
}

/// What happened, in order, across all fakes of one test.
final class Journal: Sendable {
    private let lines = Mutex<[String]>([])
    var entries: [String] { lines.withLock { $0 } }
    func note(_ line: String) { lines.withLock { $0.append(line) } }
    func clear() { lines.withLock { $0 = [] } }
}

final class FakePasswords: PasswordStore {
    struct State {
        var saved: [UUID: String] = [:]
        var refusesToSave = false
        var refusesToRead = false
        var whileSaving: (@Sendable () -> Void)?
        var refusesToDelete = false
    }

    let journal: Journal
    let state = Mutex(State())
    init(journal: Journal) { self.journal = journal }

    var saved: [UUID: String] { state.withLock { $0.saved } }

    func password(for account: UUID) throws -> String? {
        try state.withLock {
            if $0.refusesToRead { throw Refused() }
            return $0.saved[account]
        }
    }

    func save(_ password: String, for account: UUID) throws {
        journal.note("save password")
        state.withLock { $0.whileSaving }?()
        try state.withLock {
            if $0.refusesToSave { throw Refused() }
            $0.saved[account] = password
        }
    }

    func deletePassword(for account: UUID) throws {
        journal.note("delete password")
        try state.withLock {
            if $0.refusesToDelete { throw Refused() }
            $0.saved[account] = nil
        }
    }
}

/// Heard by whoever listens now, on a stream of their own. What nobody heard waits for the next listener.
final class Announcements<Element: Sendable>: Sendable {
    private struct State {
        var listeners: [UUID: AsyncStream<Element>.Continuation] = [:]
        var unheard: [Element] = []
    }

    private let state = Mutex(State())

    func stream() -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream.makeStream(of: Element.self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.listeners[id] = nil } }
        state.withLock { state in
            state.listeners[id] = continuation
            state.unheard.forEach { continuation.yield($0) }
            state.unheard = []
        }
        return stream
    }

    func send(_ element: Element) {
        state.withLock { state in
            if state.listeners.isEmpty { state.unheard.append(element) }
            state.listeners.values.forEach { $0.yield(element) }
        }
    }
}

final class FakeFolders: FolderService {
    struct State {
        var enabled: [UUID: Bool] = [:]
        var names: [UUID: String] = [:]
        var newFoldersAreEnabled = true
        var refusesToList = false
        var refusesToAdd = false
        var refusesToRemove = false
        var preserved: URL?
        var removalFailure: FolderRemovalError?
        var whileDeletingSupportFiles: (@Sendable () -> Void)?
        var lostItems: [String] = []
        var notes: Set<PreservedFiles.Note> = []
        /// Removals an earlier run of the app did not finish.
        var unfinished: [RemovedFolder] = []
        var logsKept: [Set<UUID>] = []
        var forgotten: [UUID] = []
        /// Of the next removal, to repeat one.
        var removalID: UUID?
        var whileAdding: (@Sendable () async -> Void)?
        /// macOS at work on the removal of a folder, which a test can leave unanswered.
        var whileRemoving: (@Sendable (UUID) async -> Void)?
        /// Work of the app before macOS is asked for a removal.
        var whileReadingItems: (@Sendable () async -> Void)?
        /// What the records of removals say.
        var traces: [UUID: FolderTraces] = [:]
        var onDisk: Set<String> = []
        /// A listing before a removal.
        var whileFinding: (@Sendable () async -> Void)?
        /// macOS answers a listing before a removal, or a removal, with an error.
        var failsRemoval = false
        var beforeListing: (@Sendable () async -> Void)?
        var afterListing: (@Sendable () async -> Void)?
        var afterRemoving: (@Sendable () async -> Void)?
        var pending = PendingItems(problems: [], isComplete: true)
        var refusesToListPending = false
        var pendingReads = 0
        var whileListingPending: (@Sendable () async -> Void)?
        var retries: [Set<NSFileProviderError.Code>] = []
        var refusesToRetry = false
        /// The items macOS was asked to offer again.
        var offeredAgain: [String] = []
        /// What macOS answers when it is asked to offer an item.
        var offerFailure: (any Error)?
        var whileOffering: (@Sendable () async -> Void)?
        /// Items without a state here are excluded.
        var reportedItems: [String: ReportedItemState] = [:]
        var refusesToFindItems = false
        var whileFindingItems: (@Sendable () async -> Void)?
        /// Why macOS does not say where an item is, by identifier.
        var unlocated: [String: any Error] = [:]
        var whileLocating: (@Sendable () async -> Void)?
        var refusesToDownload = false
        var whileStarting: (@Sendable () async -> Void)?
        var whileStopping: (@Sendable () async -> Void)?
        var watchLimit: Duration?
        var started: [String] = []
        /// The files whose progress macOS publishes.
        var downloading: Set<String> = []
        var stopped: [String] = []
        var watches = 0
        var files = ItemFiles { _ in throw Refused() }
    }

    let journal: Journal
    let state = Mutex(State())
    private let stream = AsyncStream.makeStream(of: Void.self)
    private let pendingAnnouncements = Announcements<Void>()
    private let transferAnnouncements = Announcements<TransferProgress?>()
    init(journal: Journal) { self.journal = journal }

    var ids: Set<UUID> { state.withLock { Set($0.enabled.keys) } }

    func set(_ id: UUID, enabled: Bool) {
        state.withLock { $0.enabled[id] = enabled }
        stream.continuation.yield()
    }

    func folders() async throws -> [UUID: AccountFolder] {
        await state.withLock { $0.beforeListing }?()
        let folders = try state.withLock { state in
            if state.refusesToList { throw Refused() }
            return Dictionary(uniqueKeysWithValues: state.enabled.map { id, isEnabled in
                let domain = NSFileProviderDomain(identifier: .init(id.uuidString), displayName: "")
                return (id, AccountFolder(domain: domain, isEnabled: isEnabled))
            })
        }
        await state.withLock { $0.afterListing }?()
        return folders
    }

    func addFolder(id: UUID, displayName: String) async throws {
        journal.note("add folder")
        await state.withLock { $0.whileAdding }?()
        try state.withLock {
            if $0.refusesToAdd { throw Refused() }
            $0.enabled[id] = $0.newFoldersAreEnabled
            $0.names[id] = displayName
        }
    }

    func removeFolder(id: UUID, asking: @escaping MacOSRequest) async throws -> RemovedFolder {
        journal.note("remove folder")
        return try await remove(id: id, asking: asking)
    }

    private func remove(id: UUID, asking: MacOSRequest) async throws -> RemovedFolder {
        await state.withLock { $0.whileReadingItems }?()
        let macOS = state.withLock { $0.whileRemoving }
        let find = state.withLock { $0.whileFinding }
        try await asking { await find?() }
        if state.withLock({ $0.failsRemoval }) { throw CocoaError(.fileWriteUnknown) }
        state.withLock {
            var traces = $0.traces[id] ?? FolderTraces()
            traces.isUnanswered = true
            traces.mayKeepFiles = true
            traces.places = ["/CloudStorage/\(id)"]
            $0.traces[id] = traces
        }
        try await asking { await macOS?(id) }
        if state.withLock({ $0.failsRemoval }) {
            state.withLock {
                $0.traces[id]?.isUnanswered = false
                $0.traces[id]?.mayKeepFiles = false
            }
            throw CocoaError(.fileWriteUnknown)
        }
        state.withLock {
            $0.traces[id]?.isUnanswered = false
            $0.traces[id]?.mayKeepFiles = false
            if let preserved = $0.preserved { $0.traces[id]?.setAside.append(preserved.path(percentEncoded: false)) }
        }
        let removed = try state.withLock {
            if $0.refusesToRemove { throw Refused() }
            guard $0.enabled.removeValue(forKey: id) != nil else { return RemovedFolder(id: id, folderID: id, name: "") }
            return RemovedFolder(
                id: $0.removalID ?? UUID(), folderID: id, name: "Folder", preserved: $0.preserved, lostItems: $0.lostItems, notes: $0.notes
            )
        }
        await state.withLock { $0.afterRemoving }?()
        return removed
    }

    func traces(ofFolder id: UUID) -> FolderTraces { state.withLock { $0.traces[id] ?? FolderTraces() } }
    func isOnDisk(_ path: String) -> Bool {
        state.withLock { $0.onDisk.contains(path) } || FileManager.default.fileExists(atPath: path)
    }
    func forgetTraces(ofFolder id: UUID) throws { state.withLock { $0.traces[id] = nil } }
    func supportFilesPath(id: UUID) -> String { "/Support/\(id)" }
    func erase(_ path: String) throws {
        try FileManager.default.removeItem(atPath: path)
        state.withLock { _ = $0.onDisk.remove(path) }
    }

    func removeFolderToRebuild(id: UUID, asking: @escaping MacOSRequest) async throws -> RemovedFolder {
        journal.note("remove folder to rebuild")
        if let failure = state.withLock({ $0.removalFailure }) { throw failure }
        return try await remove(id: id, asking: asking)
    }

    func eraseFolder(id: UUID) async throws {
        journal.note("erase folder")
        await state.withLock { $0.whileRemoving }?(id)
        try state.withLock {
            if $0.refusesToRemove { throw Refused() }
            $0.enabled[id] = nil
        }
    }

    func forgetRemovals(ofFolder _: UUID) throws { journal.note("forget removals") }

    func finishRemovals(existing: Set<UUID>) async -> [RemovedFolder] {
        state.withLock { state in state.unfinished.filter { !existing.contains($0.folderID) && !state.forgotten.contains($0.id) } }
    }

    func forgetRemoval(_ id: UUID) throws { state.withLock { $0.forgotten.append(id) } }
    func deleteSupportFiles(id _: UUID) throws {
        state.withLock { $0.whileDeletingSupportFiles }?()
        journal.note("delete support files")
    }
    var logsKept: [Set<UUID>] { state.withLock { $0.logsKept } }
    func deleteLogs(keeping ids: Set<UUID>) throws { state.withLock { $0.logsKept.append(ids) } }
    func location(of _: AccountFolder) async throws -> URL { URL(filePath: "/folder") }
    func changes() -> AsyncStream<Void> { stream.stream }

    var retries: [Set<NSFileProviderError.Code>] { state.withLock { $0.retries } }
    var pendingReads: Int { state.withLock { $0.pendingReads } }

    /// Without `announcing`, macOS has not told anybody yet.
    func setPending(_ problems: [SyncProblem], isComplete: Bool = true, announcing: Bool = true) {
        state.withLock { $0.pending = PendingItems(problems: problems, isComplete: isComplete) }
        if announcing { announcePendingItems() }
    }

    func announcePendingItems() { pendingAnnouncements.send(()) }
    func setTransfers(_ transfers: TransferProgress?) { transferAnnouncements.send(transfers) }

    func pendingItems(of _: AccountFolder) async throws -> PendingItems {
        let (pending, isRefused, wait) = state.withLock {
            $0.pendingReads += 1
            return ($0.pending, $0.refusesToListPending, $0.whileListingPending)
        }
        await wait?()
        if isRefused { throw Refused() }
        return pending
    }

    func pendingItemChanges() -> AsyncStream<Void> { pendingAnnouncements.stream() }
    func states(ofItemsAt paths: [String], in _: AccountFolder) async throws -> [String: ReportedItemState] {
        let (states, isRefused, wait) = state.withLock { ($0.reportedItems, $0.refusesToFindItems, $0.whileFindingItems) }
        await wait?()
        if isRefused { throw Refused() }
        return Dictionary(uniqueKeysWithValues: paths.map { ($0, states[$0] ?? .excluded) })
    }

    func transfers(of _: AccountFolder) -> AsyncStream<TransferProgress?> { transferAnnouncements.stream() }
    func clearRetries() { state.withLock { $0.retries = [] } }
    func retryItems(of _: AccountFolder, waitingFor errors: [NSFileProviderError.Code]) async -> Bool {
        state.withLock {
            $0.retries.append(Set(errors))
            return !$0.refusesToRetry
        }
    }

    var offeredAgain: [String] { state.withLock { $0.offeredAgain } }
    func offerAgain(_ identifier: String, in _: AccountFolder) async throws {
        await state.withLock { $0.whileOffering }?()
        try state.withLock {
            $0.offeredAgain.append(identifier)
            if let error = $0.offerFailure { throw error }
        }
    }

    func files(in _: AccountFolder) throws -> ItemFiles { state.withLock { $0.files } }

    /// The items macOS was asked to download.
    var started: [String] { state.withLock { $0.started } }
    /// The items whose progress was cancelled.
    var stopped: [String] { state.withLock { $0.stopped } }

    func location(ofItem identifier: String, in _: AccountFolder) async throws -> URL {
        await state.withLock { $0.whileLocating }?()
        if let error = state.withLock({ $0.unlocated[identifier] }) { throw error }
        return URL(filePath: "/folder/\(identifier)")
    }

    func startDownload(at location: URL) async throws {
        await state.withLock { $0.whileStarting }?()
        try Task.checkCancellation()
        try state.withLock {
            $0.started.append(location.lastPathComponent)
            if $0.refusesToDownload { throw Refused() }
        }
    }

    /// The watches that wait for a download to begin.
    var watches: Int { state.withLock { $0.watches } }

    func cancelDownload(at location: URL, within limit: Duration) async -> Bool {
        let isWatch = limit > .seconds(60)
        if isWatch {
            state.withLock {
                $0.watches += 1
                $0.watchLimit = limit
            }
        }
        await state.withLock { $0.whileStopping }?()
        if Task.isCancelled, !isWatch { return false }
        defer { if isWatch { state.withLock { $0.watches -= 1 } } }
        repeat {
            let isStopped = state.withLock {
                guard $0.downloading.remove(location.lastPathComponent) != nil else { return false }
                $0.stopped.append(location.lastPathComponent)
                return true
            }
            if isStopped { return true }
            if isWatch { try? await Task.sleep(for: .milliseconds(2)) }
        } while isWatch && !Task.isCancelled
        return false
    }
}

/// The server as every login sees it: which password gets which answer, by default `user`.
final class FakeServers: Sendable {
    struct State {
        var user = ServerUser(id: "ana", displayName: "Ana")
        var failure: ServerError?
        var requests = 0
        var etag = "a"
        var storage: Storage?
        var avatar: Data?
        var avatarFailure: ServerError?
        /// The passwords the picture was asked for with.
        var avatarRequests: [String] = []
        /// The answer to checks for changes; `failure` applies to them too.
        var checkFailure: ServerError?
        /// The answer to requests for the user alone.
        var userFailure: ServerError?
        /// Thrown by the question for the version.
        var versionFailure: ServerError?
        var versionChecks = 0
        var isVersionSaid = true
        var termsState = TermsState.signed
        var whileChecking: (@Sendable () async -> Void)?
        var checks = 0
        var revoked: [String] = []
        /// The app passwords the server orders to wipe.
        var ordersWipe: Set<String> = []
        var wipeCheckFailure: ServerError?
        var wipeChecks = 0
        var whileAskingAboutWipe: (@Sendable () -> Void)?
        var beforeAnsweringAboutWipe: (@Sendable () async -> Void)?
        var wipeReportFailure: ServerError?
        var pushEndpoint: URL?
        var endpointRequests = 0
        var shares: [SharedItem] = []
        var pendingShares: Set<String> = []
        var shareFailure: ServerError?
        var shareSearches = 0
        var whileSearchingShares: (@Sendable () async -> Void)?
        var reportedWipes: [String] = []
        /// The answer to a revocation.
        var revocationFailure: ServerError?
        var whileReading: (@Sendable () async -> Void)?
        var afterReading: (@Sendable () async -> Void)?
        var beforeRevoking: (@Sendable () async -> Void)?
        var afterRevoking: (@Sendable () async -> Void)?
    }

    let journal: Journal
    let state = Mutex(State())
    init(journal: Journal) { self.journal = journal }

    var revoked: [String] { state.withLock { $0.revoked } }
    var requests: Int { state.withLock { $0.requests } }
    var checks: Int { state.withLock { $0.checks } }

    func server(password: String) -> any AccountServer { Login(servers: self, password: password) }

    private struct Login: AccountServer {
        let servers: FakeServers
        let password: String

        func currentUser() async throws(ServerError) -> ServerUser {
            await servers.state.withLock { $0.whileReading }?()
            if Task.isCancelled { throw .cancelled }
            let (user, failure) = servers.state.withLock {
                $0.requests += 1
                return ($0.user, $0.userFailure ?? $0.failure)
            }
            if let failure { throw failure }
            await servers.state.withLock { $0.afterReading }?()
            return user
        }

        func requireSupportedVersion() async throws(ServerError) -> Bool {
            let (isSaid, failure) = servers.state.withLock {
                $0.versionChecks += 1
                return ($0.isVersionSaid, $0.versionFailure)
            }
            if let failure { throw failure }
            return isSaid
        }

        func termsState() async throws(ServerError) -> TermsState {
            servers.state.withLock { $0.termsState }
        }

        func rootFolder(userID _: String) async throws(ServerError) -> RootFolder {
            if Task.isCancelled { throw .cancelled }
            let (root, failure) = servers.state.withLock {
                $0.checks += 1
                return (RootFolder(etag: $0.etag, storage: $0.storage), $0.checkFailure ?? $0.failure)
            }
            await servers.state.withLock { $0.whileChecking }?()
            if let failure { throw failure }
            return root
        }

        func avatar(userID _: String) async throws(ServerError) -> Data? {
            let (avatar, failure) = servers.state.withLock {
                $0.avatarRequests.append(password)
                return ($0.avatar, $0.avatarFailure)
            }
            if let failure { throw failure }
            return avatar
        }

        func isWipeOrdered() async throws(ServerError) -> Bool {
            let (isOrdered, failure) = servers.state.withLock {
                $0.wipeChecks += 1
                return ($0.ordersWipe.contains(password), $0.wipeCheckFailure)
            }
            servers.state.withLock { $0.whileAskingAboutWipe }?()
            await servers.state.withLock { $0.beforeAnsweringAboutWipe }?()
            if let failure { throw failure }
            return isOrdered
        }

        func reportWipe() async throws(ServerError) {
            servers.journal.note("report wipe")
            let failure = servers.state.withLock { state in
                if state.wipeReportFailure == nil { state.reportedWipes.append(password) }
                return state.wipeReportFailure
            }
            if let failure { throw failure }
        }

        func pushEndpoint() async throws(ServerError) -> URL? {
            servers.state.withLock {
                $0.endpointRequests += 1
                return $0.pushEndpoint
            }
        }

        func sharedWithMe(userID _: String) async throws(ServerError) -> [SharedItem] {
            let (shares, failure) = servers.state.withLock {
                $0.shareSearches += 1
                return ($0.shares, $0.shareFailure)
            }
            await servers.state.withLock { $0.whileSearchingShares }?()
            if let failure { throw failure }
            return shares
        }

        func pendingShares() async throws(ServerError) -> Set<String> {
            servers.state.withLock { $0.pendingShares }
        }

        func revokePassword() async throws(ServerError) {
            if Task.isCancelled { throw .cancelled }
            await servers.state.withLock { $0.beforeRevoking }?()
            servers.journal.note("revoke password")
            let failure = servers.state.withLock { state in
                if state.revocationFailure == nil { state.revoked.append(password) }
                return state.revocationFailure
            }
            if let failure { throw failure }
            await servers.state.withLock { $0.afterRevoking }?()
        }
    }
}

/// A push connection which a test feeds.
final class FakePushSocket: PushSocket {
    private let messages = AsyncStream.makeStream(of: String.self)
    private let state = Mutex((sent: [String](), isClosed: false))
    var sent: [String] { state.withLock { $0.sent } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    func push(_ message: String) { messages.continuation.yield(message) }
    func send(_ text: String) async throws(ServerError) { state.withLock { $0.sent.append(text) } }

    func receive() async throws(ServerError) -> String {
        for await message in messages.stream { return message }
        throw .unreachable
    }

    func ping() async throws(ServerError) {}

    func close() {
        state.withLock { $0.isClosed = true }
        messages.continuation.finish()
    }
}

/// The push server, and the sleep and wake of this Mac.
final class FakePush: Sendable {
    private let state = Mutex((sockets: [FakePushSocket](), sleeps: [AsyncStream<SystemSleep>.Continuation]()))
    var sockets: [FakePushSocket] { state.withLock { $0.sockets } }

    func open() -> FakePushSocket {
        let socket = FakePushSocket()
        state.withLock { $0.sockets.append(socket) }
        return socket
    }

    func systemSleep() -> AsyncStream<SystemSleep> {
        let (stream, continuation) = AsyncStream.makeStream(of: SystemSleep.self)
        state.withLock { $0.sleeps.append(continuation) }
        return stream
    }

    func send(_ change: SystemSleep) {
        for continuation in state.withLock({ $0.sleeps }) { continuation.yield(change) }
    }
}

/// macOS as far as notifications and showing an item go.
@MainActor final class FakeNotifier: ShareNotifying {
    var result = AnnounceResult.told
    var whileAnnouncing: (@Sendable () async -> Void)?
    var whileAsking: (@Sendable () async -> Void)?
    private(set) var permissionRequests = 0
    /// Counted as the caller goes on, without a suspension in between.
    private(set) var answeredRequests = 0
    private(set) var announced: [ShareNotice] = []
    private(set) var withdrawn: [UUID] = []
    private(set) var revealed: [String] = []
    private(set) var notThere: [(name: String, browser: URL?)] = []
    private(set) var attention: [Attention] = []

    func notify(_ attention: Attention) async -> AnnounceResult {
        if result == .told { self.attention.append(attention) }
        return result
    }

    var titles: [String] { announced.map(\.title) }

    func requestPermission() async {
        permissionRequests += 1
        await whileAsking?()
        answeredRequests += 1
    }

    func announce(_ notice: ShareNotice) async -> AnnounceResult {
        await whileAnnouncing?()
        if result == .told { announced.append(notice) }
        return result
    }

    func withdraw(account: UUID) async { withdrawn.append(account) }
    func reveal(itemAt path: String, in _: URL) { revealed.append(path) }
    func sayNotThereYet(name: String, account _: UUID, browser: URL?) async { notThere.append((name, browser)) }
}

/// The permission and the delivery of notifications.
@MainActor final class FakeNotificationSystem: NotificationSystem {
    var state = NotificationPermission.notDetermined
    /// What the person answers; nil to leave the question open.
    var answer: NotificationPermission? = .allowed
    var rejectsRequest = false
    var whileAsking: (@Sendable () async -> Void)?
    private(set) var requests = 0
    private(set) var delivered: [String] = []
    private(set) var notices: [ShareNotice] = []

    func permission() async -> NotificationPermission { state }

    func requestPermission() async throws {
        requests += 1
        await whileAsking?()
        if rejectsRequest { throw Refused() }
        if let answer { state = answer }
    }

    func deliver(_ attention: Attention) async throws {
        delivered.append(attention.identifier)
    }

    func deliver(_ notice: ShareNotice) async throws {
        delivered.append(notice.identifier)
        notices.append(notice)
    }
}

final class SavedKeepsChanges: Sendable {
    private let saved = Mutex(false)

    var value: Bool {
        get { saved.withLock { $0 } }
        set { saved.withLock { $0 = newValue } }
    }
}

/// What the app saved, shared with the closures of its services.
final class SavedDeletionWarning: Sendable {
    private let saved = Mutex(DeletionWarning.standard)

    var value: DeletionWarning {
        get { saved.withLock { $0 } }
        set { saved.withLock { $0 = newValue } }
    }
}

@MainActor final class FakeEngine: EngineLink {
    enum Setup {
        case answer(AccountSetupError.Code?)
        case never
        case interruption
    }

    let journal: Journal
    var onInterruption: (() -> Void)?
    var isReachable = true
    var isAnswering = true
    var deletesPassword = true
    var whileDeletingPassword: (@Sendable () async -> Void)?
    var afterDeletingPassword: (@Sendable () async -> Void)?
    var setup = Setup.answer(nil)
    var canSignal = true
    var whileConfiguring: (@Sendable () async -> Void)?
    /// What the engine tells every new connection.
    var activity: EngineActivity? = .idle
    var onActivity: (EngineActivity) -> Void = { _ in }
    private(set) var signals = 0
    private(set) var forgets = 0
    private(set) var isLinked = false
    private(set) var connects = 0
    private(set) var configured: [EngineCredentials] = []
    private(set) var warnings: [DeletionWarning] = []
    /// What the engine had been told when the account was first sent.
    private(set) var warningsBeforeConfiguring: [DeletionWarning] = []

    func warnBeforeDeleting(_ warning: DeletionWarning) {
        guard isLinked else { return }
        warnings.append(warning)
    }

    init(journal: Journal) { self.journal = journal }

    /// Every list of ignored patterns the engine got, alone or before an account.
    private(set) var ignoreLists: [[String]] = []

    func ignore(_ patterns: [String]) {
        if isLinked { ignoreLists.append(patterns) }
    }

    func connect() async throws {
        connects += 1
        isLinked = false
        await Task.yield()
        try Task.checkCancellation()
        guard isReachable else { throw EngineError.serviceUnavailable }
        isLinked = true
        if let activity { onActivity(activity) }
    }

    func configure(_ credentials: EngineCredentials, ignoring patterns: [String]) async throws {
        guard isLinked else { throw EngineError.notConnected }
        ignoreLists.append(patterns)
        journal.note("configure")
        if configured.isEmpty { warningsBeforeConfiguring = warnings }
        configured.append(credentials)
        await whileConfiguring?()
        switch setup {
            case let .answer(code): if let code { throw AccountSetupError(code) }
            case .never: try await Task.sleep(for: .seconds(3600))
            case .interruption:
                interrupt()
                throw EngineError.notConnected
        }
    }

    func isAlive() async -> Bool { isLinked && isAnswering }

    /// The pauses and resumes the engine confirmed, in order.
    private(set) var syncPauses: [Bool] = []
    /// A pause or resume is not answered.
    var refusesToPause = false

    /// Why the engine was told to send nothing, in order; nil lets it go on.
    private(set) var serverHolds: [String?] = []

    func setServerHold(_ reason: String?) async throws {
        guard isLinked else { throw EngineError.notConnected }
        if let reason { journal.note("hold \(reason)") }
        serverHolds.append(reason)
    }

    /// As when the extension ended while nothing was listening.
    func loseLink() { isLinked = false }

    func setSyncPaused(_ paused: Bool) async throws {
        guard isLinked else { throw EngineError.notConnected }
        if refusesToPause { throw Refused() }
        // Only what changes something, as every connection sends the choice.
        if paused != (syncPauses.last ?? false) { journal.note(paused ? "pause" : "resume") }
        syncPauses.append(paused)
    }

    func signalChanges() async -> Bool {
        // Only where the order with a pause matters.
        if syncPauses.contains(true) { journal.note("signal") }
        signals += 1
        return canSignal
    }

    func forgetAccount() -> Bool {
        if isLinked { forgets += 1 }
        return isLinked
    }

    /// Nil if the engine cannot tell.
    var report: EngineReport? = EngineReport(problems: [], total: 0, hasReadRemoteChanges: true)
    var whileListing: (@Sendable () async -> Void)?
    private(set) var listings = 0

    func openFailures() async -> EngineReport? {
        listings += 1
        let answer = isLinked ? report.map {
            EngineReport(
                problems: $0.problems, waitingDownloads: $0.waitingDownloads, questions: openQuestions ?? [], onlyHere: canceledUploads, total: $0.total,
                hasReadRemoteChanges: $0.hasReadRemoteChanges, isAwaitingImport: $0.isAwaitingImport, itemCount: $0.itemCount,
                unlistedQuestions: $0.unlistedQuestions, unlistedWaiting: $0.unlistedWaiting, unlistedWaitingForServer: $0.unlistedWaitingForServer
            )
        } : nil
        await whileListing?()
        return answer
    }

    /// The items beyond the cut lists which the engine counts.
    var countedItems: Set<String> = []

    var whileCounting: (@Sendable () async -> Void)?
    private(set) var countings = 0

    func items(countedAmong identifiers: [String]) async -> Set<String>? {
        countings += 1
        let answer = isLinked ? countedItems.intersection(identifiers) : nil
        await whileCounting?()
        return answer
    }

    /// Nil if the engine does not answer.
    var recent: [RecentTransfer]? = []

    func recentTransfers() async -> [RecentTransfer]? { isLinked ? recent : nil }

    var keepsEverything = false
    var keepFailure: (any Error)?
    var whileKeeping: (@Sendable () async -> Void)?

    func keepsEverythingDownloaded() async -> Bool? { isLinked ? keepsEverything : nil }

    func setKeepsEverythingDownloaded(_ keeps: Bool) async throws {
        guard isLinked else { throw EngineError.notConnected }
        journal.note("keep everything \(keeps)")
        await whileKeeping?()
        if let keepFailure { throw keepFailure }
        keepsEverything = keeps
    }

    private(set) var pagesShown = 0

    func showNextQuestions() async throws {
        guard isLinked else { throw EngineError.notConnected }
        pagesShown += 1
    }

    /// Nil if the engine cannot tell.
    var running: [String]? = []
    var whileListingRunning: (@Sendable () async -> Void)?
    var whileCancelling: (@Sendable () async -> Void)?
    var refusesToCancel = false
    /// The items whose failure was removed.
    private(set) var cancelled: [String] = []

    /// Nil if the engine does not answer.
    var facts: EngineFacts? = EngineFacts(failures: [], total: 0, serverVersion: nil)

    /// The engine takes the question and never answers.
    var isSilent = false
    private(set) var factsAsked = 0

    func reportFacts() async throws -> EngineFacts {
        factsAsked += 1
        if isSilent { try await Task.sleep(for: .seconds(3600)) }
        guard isLinked, let facts else { throw EngineError.notConnected }
        return facts
    }

    func runningDownloads() async throws -> [QueueItem] {
        let answer = running
        await whileListingRunning?()
        guard isLinked, let running = answer else { throw EngineError.notConnected }
        return running.map { QueueItem(id: $0, name: $0, path: $0, state: .inProgress) }
    }

    func cancelDownload(of identifier: String) async throws -> CancelResult {
        await whileCancelling?()
        guard isLinked, !refusesToCancel else { throw EngineError.notConnected }
        guard let waiting = report?.waitingDownloads, waiting.contains(where: { $0.id == identifier }) else { return .alreadyFinished }
        cancelled.append(identifier)
        listDownloads(waiting.filter { $0.id != identifier })
        return .cancelled
    }

    /// Uploads and deletions.
    var queuedChanges: [QueueItem] = []
    var canceledUploads: [OnlyHere] = []
    var changeCancellation = CancelResult.cancelled
    private(set) var cancelledChanges: [QueueItem] = []
    private(set) var uploaded: [OnlyHere] = []

    func setUploads(queued: [QueueItem] = [], onlyHere: [OnlyHere] = [], questions: [Question] = []) {
        (queuedChanges, canceledUploads, openQuestions) = (queued, onlyHere, questions)
    }

    func changes() async throws -> [QueueItem] {
        guard isLinked else { throw EngineError.notConnected }
        return queuedChanges
    }

    func onlyHere() async throws -> [OnlyHere] {
        guard isLinked else { throw EngineError.notConnected }
        return canceledUploads
    }

    func cancel(_ change: QueueItem) async throws -> CancelResult {
        guard isLinked else { throw EngineError.notConnected }
        cancelledChanges.append(change)
        return changeCancellation
    }

    func upload(_ item: OnlyHere) async throws -> AnswerResult {
        guard isLinked else { throw EngineError.notConnected }
        guard canceledUploads.contains(item) else { return .changed }
        uploaded.append(item)
        return .accepted
    }

    var fault: DatabaseProblem?
    var faultLosses: DatabaseProblem.Losses? = DatabaseProblem.Losses()
    private(set) var databaseAnswers: [DatabaseProblem.Choice] = []

    func databaseProblem() async throws -> DatabaseProblem? {
        guard isLinked else { throw EngineError.notConnected }
        return fault
    }

    /// What the engine stores until the app has shown it.
    var unseenLosses: DatabaseProblem.Losses?
    var whileAnswering: (@Sendable () async -> Void)?
    var losesTheReply = false

    func answerDatabaseProblem(_: DatabaseProblem, with choice: DatabaseProblem.Choice) async throws -> DatabaseProblem.Losses? {
        guard isLinked else { throw EngineError.notConnected }
        databaseAnswers.append(choice)
        let connection = connects
        await whileAnswering?()
        if let faultLosses {
            (fault, setup) = (nil, .answer(nil))
            if !faultLosses.isEmpty { unseenLosses = faultLosses }
        }
        // An ended or renewed connection drops what it waited for.
        guard isLinked, connection == connects, !losesTheReply else { throw EngineError.notConnected }
        return faultLosses
    }

    private(set) var requestsForItems = 0

    func offerItemsAgain() async throws {
        guard isLinked else { throw EngineError.notConnected }
        requestsForItems += 1
    }

    func databaseLosses() async throws -> DatabaseProblem.Losses? {
        guard isLinked else { throw EngineError.notConnected }
        return unseenLosses
    }

    func acknowledgeDatabaseLosses(_ losses: DatabaseProblem.Losses) async throws {
        guard isLinked else { throw EngineError.notConnected }
        if unseenLosses == losses { unseenLosses = nil }
    }

    /// Nil if the engine cannot tell.
    var openQuestions: [Question]? = []
    private(set) var answers: [Question.Choice] = []

    func setQuestions(_ questions: [Question]) { openQuestions = questions }

    /// What the server has in the item of a question, as the engine tells it.
    var serverDigest = ""
    /// What the engine answers in place of accepting.
    var refusal: Result<AnswerResult, any Error>?

    /// The same question with its copy so far.
    func advance(_ identifier: String, to progress: Question.Copy.Progress, revision: Int? = nil) {
        openQuestions = openQuestions?.map { question in
            guard question.id == identifier, let copy = question.copy else { return question }
            return Question(
                id: question.id, situation: .changedOnBothSides(Question.Copy(
                    id: copy.id, name: copy.name, path: copy.path, digest: copy.digest,
                    replacedDigest: progress == .replacing ? serverDigest : nil, progress: progress
                )), name: question.name, path: question.path, revision: revision ?? question.revision, date: question.date
            )
        }
    }

    func askAgain(about identifier: String, revision: Int) async throws -> AnswerResult {
        guard let copy = try await questions().first(where: { $0.id == identifier && $0.revision == revision })?.copy, [.replacing, .refused].contains(copy.progress) else { return .changed }
        advance(identifier, to: .asked, revision: revision + 1)
        return .accepted
    }

    func questions() async throws -> [Question] {
        guard isLinked, let openQuestions else { throw EngineError.notConnected }
        return openQuestions
    }

    /// Questions the engine has on another page.
    var questionsOnOtherPages: [Question] = []

    func answerQuestion(of identifier: String, revision: Int, with choice: Question.Choice) async throws -> AnswerResult {
        let asked = try await questions() + questionsOnOtherPages
        guard asked.contains(where: { $0.id == identifier && $0.revision == revision }) else { return .changed }
        if let refusal { return try refusal.get() }
        answers.append(choice)
        if choice == .keepMine { advance(identifier, to: .replacing) }
        if [.cancel, .keepBoth, .keep].contains(choice) { openQuestions?.removeAll { $0.id == identifier } }
        return .accepted
    }

    func listDownloads(_ waiting: [QueueItem]) {
        report = EngineReport(
            problems: waiting.map { SyncProblem(path: $0.path, name: $0.name, failure: .serverUnreachable, itemIdentifier: $0.id) },
            waitingDownloads: waiting, total: waiting.count, hasReadRemoteChanges: true
        )
    }

    func list(_ problems: [SyncProblem], hasReadRemoteChanges: Bool = true) {
        report = EngineReport(problems: problems, total: problems.count, hasReadRemoteChanges: hasReadRemoteChanges)
    }

    func deletePassword() async -> Bool {
        guard isLinked else { return false }
        await whileDeletingPassword?()
        // The connection gives up on a request when its caller is cancelled.
        if Task.isCancelled { return false }
        journal.note("delete engine password")
        await afterDeletingPassword?()
        return deletesPassword
    }

    func invalidate() { isLinked = false }

    func interrupt() {
        isLinked = false
        onInterruption?()
    }
}

/// Time that passes only when a test says so.
@MainActor final class FakeClock {
    private(set) var pauses: [Duration] = []
    private var sleepers: [Int: CheckedContinuation<Void, Never>] = [:]

    var isWaitedFor: Bool { !sleepers.isEmpty }

    func sleep(_ duration: Duration) async {
        pauses.append(duration)
        let id = pauses.count
        await withTaskCancellationHandler {
            await withCheckedContinuation { sleepers[id] = $0 }
        } onCancel: {
            Task { @MainActor in self.sleepers.removeValue(forKey: id)?.resume() }
        }
    }

    /// Ends the current pause and waits until the next one begins.
    /// Where that work can end for good, `isDone` says so, as no further pause would come.
    func pass(unless isDone: () -> Bool = { false }) async {
        _ = await eventually { self.isWaitedFor || isDone() }
        let ended = sleepers
        sleepers = [:]
        ended.values.forEach { $0.resume() }
        _ = await eventually { self.isWaitedFor || isDone() }
    }

    /// Waits until everything rests in a pause.
    func settle() async { _ = await eventually { self.isWaitedFor } }
}

/// Waits for a condition that other tasks make true.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0 ..< 500 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(4))
    }
    return condition()
}

/// An account list on disk and everything around it, as one test needs it.
@MainActor final class AccountWorld {
    let journal = Journal()
    let clock = FakeClock()
    let checkClock = FakeClock()
    let wipeClock = FakeClock()
    let questionClock = FakeClock()
    let pushClock = FakeClock()
    let shareClock = FakeClock()
    let lookClock = FakeClock()
    /// The limit for what macOS does with a folder.
    let folderClock = FakeClock()
    let notifier = FakeNotifier()
    var seenShares: SeenShares { SeenShares(fileURL: directory.appending(path: "SeenShares.json")) }
    let push = FakePush()
    let savedKeepsChanges = SavedKeepsChanges()
    var isSavedPaused = false
    var toldAttention: Set<String> = []
    var now = Date(timeIntervalSinceReferenceDate: 0)
    var keepsChangesOnWipe: Bool {
        get { savedKeepsChanges.value }
        set { savedKeepsChanges.value = newValue }
    }
    let passwords: FakePasswords
    let folders: FakeFolders
    let servers: FakeServers
    let directory = FileManager.default.temporaryDirectory.appending(path: "AppTests-\(UUID().uuidString)")
    var prepareEngine: (FakeEngine) -> Void = { _ in }
    private(set) var engines: [String: FakeEngine] = [:]

    init() throws {
        passwords = FakePasswords(journal: journal)
        folders = FakeFolders(journal: journal)
        servers = FakeServers(journal: journal)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    let warning = SavedDeletionWarning()
    var addedPatterns: [String] = []
    var fileURL: URL { directory.appending(path: "Accounts.json") }
    var store: AccountStore { AccountStore(fileURL: fileURL) }
    var accountsToRevoke: AccountStore { AccountStore(fileURL: directory.appending(path: "AccountsToRevoke.json")) }
    var wipesURL: URL { directory.appending(path: "Wipes.json") }
    var wipes: WipeStore { WipeStore(fileURL: wipesURL) }
    lazy var preservedURL = directory.appending(path: "PreservedFiles.json")

    var services: AccountServices {
        AccountServices(
            store: store, preservedFiles: PreservedFilesStore(fileURL: preservedURL), accountsToRevoke: accountsToRevoke,
            passwords: passwords, folders: folders, ignoredPatterns: { ["*.tmp"] },
            server: { [servers] _, _, password in servers.server(password: password) },
            // Strong: a model can still be at work when its test returns.
            engine: { [self] domain, events in
                let engine = FakeEngine(journal: journal)
                engine.onActivity = { [weak events] activity in
                    let report = switch activity {
                        case .syncing: "SYNC_STARTED"
                        case .failed: "SYNC_FAILED"
                        case .idle, .unknown: "SYNC_FINISHED"
                    }
                    events?.engineReported(status: report, domain: domain.identifier.rawValue)
                }
                prepareEngine(engine)
                engines[domain.identifier.rawValue] = engine
                return engine
            },
            sleep: { [clock] in await clock.sleep($0) },
            sleepBetweenServerChecks: { [checkClock] in await checkClock.sleep($0) },
            savedAddedPatterns: { [self] in addedPatterns }, saveAddedPatterns: { [self] in addedPatterns = $0 },
            savedDeletionWarning: { [warning] in warning.value },
            saveDeletionWarning: { [warning] in warning.value = $0 },
            wipes: wipes, keepsChangesOnWipe: { [savedKeepsChanges] in savedKeepsChanges.value },
            saveKeepsChangesOnWipe: { [savedKeepsChanges] in savedKeepsChanges.value = $0 },
            sleepBetweenWipeChecks: { [wipeClock] in await wipeClock.sleep($0) },
            sleepBeforeGivingUpOnRemovalQuestion: { [questionClock] in await questionClock.sleep($0) },
            sleepBeforeSayingMacOSIsSlow: { [folderClock] in await folderClock.sleep($0) },
            openPushSocket: { [push] _ throws(ServerError) in push.open() },
            systemSleep: { [push] in push.systemSleep() },
            sleepForPush: { [pushClock] in await pushClock.sleep($0) }, pushJitter: { 1 },
            seenShares: seenShares, notifier: notifier, savedAttention: { [self] in toldAttention }, saveAttention: { [self] in toldAttention = $0 },
            sleepBetweenShareSearches: { [shareClock] in await shareClock.sleep($0) },
            sleepBeforeLookingAgain: { [lookClock] in await lookClock.sleep($0) },
            savedIsPaused: { [self] in isSavedPaused }, saveIsPaused: { [self] in isSavedPaused = $0 },
            now: { [self] in now }
        )
    }

    func engine(of id: UUID) -> FakeEngine? { engines[id.uuidString] }

    func setListWritable(_ isWritable: Bool) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: isWritable ? 0o700 : 0o500], ofItemAtPath: directory.path
        )
    }

    /// An account that was added in an earlier run.
    func existingAccount(userID: String = "ana", password: String? = "secret") throws -> Account {
        let account = Account(
            server: URL(string: "https://cloud.example.com")!, loginName: userID, userID: userID, displayName: userID
        )
        try store.save(store.load() + [account])
        if let password { passwords.state.withLock { $0.saved[account.id] = password } }
        folders.state.withLock { $0.enabled[account.id] = true }
        return account
    }
}
