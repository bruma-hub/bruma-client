// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import OSLog

/// The queue and the questions of one account: starts failed downloads again once the server answers, cancels, and
/// passes on what the user decides.
@MainActor final class PendingActionsController {
    enum Failure: Error { case notConnected, stillRunning, notCancellable }

    private struct Watch {
        let cancelled: QueueItem?
        let task: Task<Void, Never>
    }

    /// macOS publishes the progress of a running download at once.
    private static let progressLimit = Duration.seconds(3)
    /// Short, because it also cancels the file if the user opens it: macOS does not tell who asked for a download.
    private static let watchLimit = Duration.seconds(600)

    private let folders: any FolderService
    private let folder: () -> AccountFolder?
    private let engine: () -> (any EngineLink)?
    private let now: () -> Date
    /// Nil while the engine cannot tell.
    private var waiting: [QueueItem]?
    private var isListComplete = false
    private var retries = DownloadRetries()
    private var cancelling: Set<String> = []
    private var cancellations: [UUID: Task<CancelResult, any Error>] = [:]
    /// An item that failed again can have two for a moment.
    private var starts: [QueueItem: Task<Void, Never>] = [:]
    private var check: Task<Void, Never>?
    private let decisions: FileDecisions
    /// Cancelled before macOS began them.
    private var watches: [String: Watch] = [:]
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "PendingActions")

    init(
        folders: any FolderService, folder: @escaping () -> AccountFolder?, engine: @escaping () -> (any EngineLink)?,
        now: @escaping () -> Date = { .now }
    ) {
        self.folders = folders
        self.folder = folder
        self.engine = engine
        self.now = now
        decisions = FileDecisions(files: { try folder().map(folders.files) }, engine: engine)
    }

    /// Nothing starts after this until the server answers a new session.
    func stop() {
        waiting = nil
        retries.stop()
        check?.cancel()
        starts.values.forEach { $0.cancel() }
        starts = [:]
        cancellations.values.forEach { $0.cancel() }
        watches.values.forEach { $0.task.cancel() }
        watches = [:]
        decisions.stop()
    }

    // MARK: - Starting

    func listChanged(_ report: EngineReport?) {
        waiting = report?.waitingDownloads
        isListComplete = report?.isComplete ?? false
        for item in waiting ?? [] {
            // Somebody opened it again, so it is wanted.
            if let watch = watches[item.id], watch.cancelled != item { endWatch(of: item.id) }
        }
        startDueDownloads()
        decisions.listChanged(report?.questions ?? [])
    }

    /// - Parameter error: Nil if the server accepted the account. The list is read after that.
    func serverAnswered(_ error: ServerError?) {
        guard error == nil else {
            retries.serverFailed()
            decisions.serverFailed()
            return
        }
        let asked = now()
        retries.serverAnswered(at: asked)
        guard retries.hasHandedOver else { return }
        check?.cancel()
        check = Task {
            guard let running = try? await engine()?.runningDownloads(), !Task.isCancelled else { return }
            retries.engineRuns(Set(running.map(\.id)), asked: asked)
            startDueDownloads()
        }
    }

    private func startDueDownloads() {
        guard let waiting else { return }
        for item in retries.next(of: waiting, isComplete: isListComplete, except: cancelling) {
            starts[item] = Task {
                await start(item)
                if !Task.isCancelled { starts[item] = nil }
            }
        }
    }

    private func start(_ item: QueueItem) async {
        let location: URL
        do {
            guard let folder = folder() else { throw Failure.notConnected }
            location = try await folders.location(ofItem: item.id, in: folder)
        } catch {
            if !Task.isCancelled { await postpone(item, because: error) }
            return
        }
        guard !Task.isCancelled else { return }
        guard !cancelling.contains(item.id), waiting?.contains(item) == true else {
            retries.postpone(item)
            return
        }
        retries.handedOver(item, at: now())
        do {
            try await folders.startDownload(at: location)
        } catch is CancellationError {
            // The session ended before macOS was asked.
            retries.postpone(item)
        } catch {
            log("macOS did not start a download", error)
            retries.refused(item)
            startDueDownloads()
        }
    }

    private func postpone(_ item: QueueItem, because error: any Error) async {
        do {
            guard (error as? NSFileProviderError)?.code == .noSuchItem else { throw error }
            guard let engine = engine() else { throw Failure.notConnected }
            _ = try await engine.cancelDownload(of: item.id)
        } catch {
            guard !Task.isCancelled else { return }
            log("A waiting download was not found, or not forgotten", error)
            retries.postpone(item)
            startDueDownloads()
        }
    }

    /// The description of an error can name the file.
    private func log(_ event: StaticString, _ error: any Error) {
        let error = error as NSError
        logger.error("\(event, privacy: .public): \(error.domain, privacy: .public) \(error.code, privacy: .public), \(error.localizedDescription, privacy: .private)")
    }

    // MARK: - The queue

    /// The running downloads, uploads and changes, then the waiting downloads. Asks the engine, which can answer before the server accepted the account.
    func items() async throws -> [QueueItem] {
        guard let engine = engine() else { throw Failure.notConnected }
        let running = try await engine.runningDownloads() + engine.changes()
        guard let waiting = await engine.openFailures()?.waitingDownloads else { throw Failure.notConnected }
        return running + waiting.filter { item in !running.contains { $0.id == item.id && $0.kind == .download } }
    }

    /// What runs now besides downloads. Throws if the engine does not say.
    func changes() async throws -> [QueueItem] {
        guard let engine = engine() else { throw Failure.notConnected }
        return try await engine.changes()
    }

    /// Throws `CancellationError` if the session ends meanwhile.
    func cancel(_ identifier: String) async throws -> CancelResult {
        guard let folder = folder(), let engine = engine() else { throw Failure.notConnected }
        let id = UUID()
        let cancellation = Task { try await cancel(identifier, in: folder, with: engine) }
        cancellations[id] = cancellation
        defer { cancellations[id] = nil }
        return try await cancellation.value
    }

    private func cancel(
        _ identifier: String, in folder: AccountFolder, with engine: any EngineLink
    ) async throws -> CancelResult {
        if let change = try await engine.changes().first(where: { $0.id == identifier }) {
            return try await cancel(change, in: folder, with: engine)
        }
        cancelling.insert(identifier)
        defer { cancelling.remove(identifier) }

        let isRunning = try await isRunning(identifier, in: engine)
        let canBeginLater = !isRunning && retries.canBeginLater(identifier)
        var unbegun: URL?
        if isRunning || canBeginLater {
            let location = try await folders.location(ofItem: identifier, in: folder)
            try Task.checkCancellation()
            let isStopped = await folders.cancelDownload(at: location, within: Self.progressLimit)
            try Task.checkCancellation()
            if isStopped {
                // The failure from before stays listed until the engine answers macOS.
                _ = try await engine.cancelDownload(of: identifier)
                waiting?.removeAll { $0.id == identifier }
                return .cancelled
            }
            if try await self.isRunning(identifier, in: engine) { throw Failure.stillRunning }
            if canBeginLater { unbegun = location }
        }
        let result = try await engine.cancelDownload(of: identifier)
        try Task.checkCancellation()
        let cancelled = waiting?.first { $0.id == identifier }
        waiting?.removeAll { $0.id == identifier }
        guard result == .cancelled, let unbegun else { return result }
        watch(identifier, at: unbegun, cancelled: cancelled)
        return .cancelledWhenItBegins
    }

    private func cancel(
        _ change: QueueItem, in folder: AccountFolder, with engine: any EngineLink
    ) async throws -> CancelResult {
        guard change.canCancel else { throw Failure.notCancellable }
        let result = try await engine.cancel(change)
        try Task.checkCancellation()
        if case .deletion = change.kind {
            // macOS brings the item back once it hears that its deletion is refused, also if the server can still do it.
            if result != .alreadyFinished {
                _ = await folders.retryItems(of: folder, waitingFor: [.serverUnreachable, .notAuthenticated, .cannotSynchronize])
            }
            return result
        }
        guard result == .unconfirmed, try await !isQuestion(change.id, in: engine) else { return result }
        // An offer would wait for a call that still runs.
        guard try await !engine.changes().contains(where: { $0.id == change.id && $0.state == .inProgress }) else { return result }
        do {
            // The engine looks on the server when it gets the item again.
            try await folders.offerAgain(change.id, in: folder)
        } catch {
            try Task.checkCancellation()
            log("An offer to look for an upload ended with an error", error)
        }
        if try await engine.onlyHere().contains(where: { $0.id == change.id }) { return .cancelled }
        let isOpen = try await isQuestion(change.id, in: engine)
        let isWaiting = try await engine.changes().contains { $0.id == change.id }
        return isOpen || isWaiting ? .unconfirmed : .alreadyFinished
    }

    private func isQuestion(_ identifier: String, in engine: any EngineLink) async throws -> Bool {
        try await engine.questions().contains { $0.id == identifier && $0.isHeld }
    }

    private func watch(_ identifier: String, at location: URL, cancelled: QueueItem?) {
        endWatch(of: identifier)
        let task = Task {
            _ = await folders.cancelDownload(at: location, within: Self.watchLimit)
            if !Task.isCancelled { watches[identifier] = nil }
        }
        watches[identifier] = Watch(cancelled: cancelled, task: task)
    }

    private func endWatch(of identifier: String) { watches.removeValue(forKey: identifier)?.task.cancel() }

    private func isRunning(_ identifier: String, in engine: any EngineLink) async throws -> Bool {
        try await engine.runningDownloads().contains { $0.id == identifier }
    }

    // MARK: - Only on this Mac

    /// The latest first.
    func onlyHere() async throws -> [OnlyHere] {
        guard let engine = engine() else { throw Failure.notConnected }
        return try await engine.onlyHere()
    }

    /// Uploads a file whose upload was canceled. It stays listed until macOS has offered it, so this can be repeated.
    func upload(_ identifier: String) async throws -> AnswerResult {
        guard let folder = folder(), let engine = engine() else { throw Failure.notConnected }
        guard let item = try await engine.onlyHere().first(where: { $0.id == identifier }) else { return .changed }
        let result = try await engine.upload(item)
        guard result == .accepted else { return result }
        return try await offerAgain(identifier, in: folder) { try await engine.onlyHere().contains(item) }
    }

    /// - Parameter isStillListed: Whether the engine did not get the item since. Otherwise an error is only what became of it.
    private func offerAgain(
        _ identifier: String, in folder: AccountFolder, isStillListed: () async throws -> Bool
    ) async throws -> AnswerResult {
        do {
            try await folders.offerAgain(identifier, in: folder)
        } catch {
            try Task.checkCancellation()
            guard try await isStillListed() else { return .accepted }
            guard case EngineError.timedOut = error else { throw error }
            return .waiting
        }
        return .accepted
    }

    // MARK: - Questions

    func showNextQuestions() async throws {
        guard let engine = engine() else { throw Failure.notConnected }
        try await engine.showNextQuestions()
    }

    func questions() async throws -> [Question] {
        guard let engine = engine() else { throw Failure.notConnected }
        return try await engine.questions()
    }

    /// A question stays listed until macOS has offered the item again or deleted it, so an answer that gets no further can be repeated.
    func answerQuestion(of identifier: String, revision: Int, with choice: Question.Choice) async throws -> AnswerResult {
        guard let folder = folder(), let engine = engine() else { throw Failure.notConnected }
        let asked = try await engine.questions().first { $0.id == identifier && $0.revision == revision }
        if let asked, !asked.isHeld || choice == .discard { return try await decisions.answer(asked, with: choice) }
        // Without the question, nothing would be done with the files, so the answer would count for nothing.
        if asked == nil, [.keepMine, .keepServers, .deleteAnyway, .discard].contains(choice) { return .changed }
        let result = try await engine.answerQuestion(of: identifier, revision: revision, with: choice)
        guard result == .accepted, [.tryAgain, .uploadAgain].contains(choice) else { return result }
        return try await offerAgain(identifier, in: folder) {
            // Once macOS offers the item, the engine drops the question or asks it again with another date.
            guard let asked else { return true }
            return try await engine.questions().contains(asked)
        }
    }
}
