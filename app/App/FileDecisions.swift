// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import CryptoKit
@preconcurrency import FileProvider
import OSLog

/// Carries out what the user decides about versions that are on the server. The engine confirms the versions first, and
/// ends the question once it learns what happened here.
@MainActor final class FileDecisions {
    enum Failure: Error { case notConnected, unsupportedChoice }

    /// A question whose answer was begun.
    private struct Stage: Hashable {
        let item: String
        let revision: Int
        let progress: Question.Copy.Progress
    }

    private let files: () throws -> ItemFiles?
    private let engine: () -> (any EngineLink)?
    private var work: [UUID: Task<AnswerResult, any Error>] = [:]
    /// The stages this session looks after, so that no list begins them a second time.
    private var begun: Set<Stage> = []
    private var failed: Set<Stage> = []
    /// The stages that wait for the engine, and the list they were looked at with.
    private var waiting: Set<Stage> = []
    private var lastList: [Question] = []
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "FileDecisions")

    init(files: @escaping () throws -> ItemFiles?, engine: @escaping () -> (any EngineLink)?) {
        self.files = files
        self.engine = engine
    }

    /// What was begun goes on in the next session.
    func stop() {
        work.values.forEach { $0.cancel() }
        work = [:]
        begun = []
        failed = []
        waiting = []
        lastList = []
    }

    func serverFailed() {
        begun.subtract(failed)
        failed = []
    }

    // MARK: - Answers

    /// Throws `CancellationError` if the session ends meanwhile.
    func answer(_ question: Question, with choice: Question.Choice) async throws -> AnswerResult {
        guard question.choices.contains(choice) else { throw Failure.unsupportedChoice }
        let (files, engine) = try connected()
        return try await perform { [self] in
            switch (choice, question.copy) {
                case let (.keepMine, copy?):
                    return try await keepMine(copy, in: question, files: files, engine: engine)
                case let (.keepServers, copy?):
                    return try await confirmAndTrash(copy.id, having: .contents(copy.digest), for: question, with: choice, files: files, engine: engine)
                case (.deleteAnyway, _):
                    // The user knows then that something in the folder was not uploaded.
                    let version = question.situation == .folderHoldsUnsentChanges ? ItemFiles.Version.folder : .uploaded
                    return try await confirmAndTrash(question.id, having: version, for: question, with: choice, files: files, engine: engine)
                case (.discard, _):
                    let held = question.heldDigest.map(ItemFiles.Version.contents) ?? .folder
                    return try await confirmAndTrash(question.id, having: held, for: question, with: choice, files: files, engine: engine)
                default:
                    return try await engine.answerQuestion(of: question.id, revision: question.revision, with: choice)
            }
        }
    }

    private func confirmAndTrash(
        _ identifier: String, having version: ItemFiles.Version, for question: Question, with choice: Question.Choice, files: ItemFiles,
        engine: any EngineLink
    ) async throws -> AnswerResult {
        let result = try await engine.answerQuestion(of: question.id, revision: question.revision, with: choice)
        guard result == .accepted else { return result }
        try Task.checkCancellation()
        do {
            try await files.moveToTrash(identifier, having: version)
        } catch ItemFiles.Failure.otherContents {
            return .changed
        }
        return await isOpen(question, in: engine) ? .waiting : .accepted
    }

    private func keepMine(
        _ copy: Question.Copy, in question: Question, files: ItemFiles, engine: any EngineLink
    ) async throws -> AnswerResult {
        let stage = Stage(item: question.id, revision: question.revision, progress: .replacing)
        // Another answer to the same question is being carried out.
        guard begun.insert(stage).inserted else { return .changed }
        do {
            let result = try await engine.answerQuestion(of: question.id, revision: question.revision, with: .keepMine)
            guard result == .accepted else {
                begun.remove(stage)
                return result
            }
            let confirmed = try await engine.questions().first { $0.id == question.id && $0.revision == question.revision }
            guard let theirs = confirmed?.copy?.replacedDigest else { throw ItemFiles.Failure.otherContents }
            try await files.replace(question.id, having: theirs, with: copy.id, having: copy.digest)
        } catch {
            // The engine can be out of reach, or begin only now. Then the next list says so.
            _ = try? await engine.askAgain(about: question.id, revision: question.revision)
            begun.remove(stage)
            throw error
        }
        waiting.insert(stage)
        return await isOpen(question, in: engine) ? .waiting : .accepted
    }

    /// Unknown is taken for yes.
    private func isOpen(_ question: Question, in engine: any EngineLink) async -> Bool {
        guard let questions = try? await engine.questions() else { return true }
        return questions.contains { $0.id == question.id && $0.revision == question.revision }
    }

    private func connected() throws -> (ItemFiles, any EngineLink) {
        guard let files = try files(), let engine = engine() else { throw Failure.notConnected }
        return (files, engine)
    }

    private func perform(_ step: @escaping @MainActor () async throws -> AnswerResult) async throws -> AnswerResult {
        let id = UUID()
        let task = Task { try await step() }
        work[id] = task
        defer { work[id] = nil }
        return try await task.value
    }

    // MARK: - Going on

    /// Goes on where an earlier session was interrupted, and with what is left after an upload.
    func listChanged(_ questions: [Question]) {
        if questions != lastList {
            lastList = questions
            begun.subtract(waiting)
            waiting = []
        }
        for question in questions {
            guard let copy = question.copy, copy.progress != .asked else { continue }
            let stage = Stage(item: question.id, revision: question.revision, progress: copy.progress)
            guard begun.insert(stage).inserted else { continue }
            Task {
                do {
                    let (files, engine) = try connected()
                    _ = try await perform { [self] in try await goOn(with: question, copy, files: files, engine: engine) }
                    if begun.contains(stage) { waiting.insert(stage) }
                } catch {
                    guard begun.contains(stage), !(error is CancellationError) else { return }
                    failed.insert(stage)
                    let error = error as NSError
                    logger.error("Could not go on with a decision: \(error.domain, privacy: .public) \(error.code, privacy: .public), \(error.localizedDescription, privacy: .private)")
                }
            }
        }
    }

    private func goOn(with question: Question, _ copy: Question.Copy, files: ItemFiles, engine: any EngineLink) async throws -> AnswerResult {
        let holdsMine = copy.progress == .replaced ? copy.id : question.id
        let hasMine = try await files.digest(of: holdsMine) == copy.digest
        try Task.checkCancellation()
        switch copy.nextStep(hasMine: hasMine) {
            case nil, .waitForUpload: return .waiting
            case .askAgain: return try await engine.askAgain(about: question.id, revision: question.revision)
            case .keepBoth: return try await engine.answerQuestion(of: question.id, revision: question.revision, with: .keepBoth)
            case .moveCopyToTrash:
                do {
                    try await files.moveToTrash(copy.id, having: .contents(copy.digest))
                    return .waiting
                } catch ItemFiles.Failure.otherContents {
                    return try await engine.answerQuestion(of: question.id, revision: question.revision, with: .keepBoth)
                }
        }
    }
}

/// The files of an account as the user sees them. Changes are coordinated like those of Finder.
struct ItemFiles: Sendable {
    enum Failure: Error {
        /// The file does not have the version the user decided about.
        case otherContents
    }

    /// The URL is security-scoped.
    let locate: @Sendable (_ identifier: String) async throws -> URL
    var trash: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    /// False while macOS has a change of the file that is not on the server.
    var isUploaded: @Sendable (URL) -> Bool = { location in
        (try? location.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey]))?.ubiquitousItemIsUploaded ?? true
    }

    /// macOS downloads the file for this if necessary.
    @concurrent func digest(of identifier: String) async throws -> String {
        try await read(identifier, Self.digest)
    }

    /// The version the user decided about.
    enum Version {
        /// Of a folder, which has no contents to compare.
        case folder
        /// Only an edit that was not uploaded counts as another one.
        case uploaded
        /// With this SHA-256, in Base64.
        case contents(String)
    }

    @concurrent func moveToTrash(_ identifier: String, having version: Version) async throws {
        try await write(identifier, options: .forDeleting) { location in
            let isDecidedVersion = switch version {
                case .folder: try location.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                case .uploaded: isUploaded(location)
                // Nobody edited a file whose contents are not here, and a download cannot begin now.
                case let .contents(digest): try Self.isDataless(location) || Self.digest(location) == digest
            }
            guard isDecidedVersion else { throw Failure.otherContents }
            try trash(location)
        }
    }

    /// Puts a copy where the user asked for it, replacing what the user agreed to replace there.
    @concurrent func copy(_ identifier: String, to destination: URL) async throws {
        let manager = FileManager.default
        let holding = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: holding) }
        let copy = holding.appending(path: destination.lastPathComponent)
        try await read(identifier) { try manager.copyItem(at: $0, to: copy) }
        if manager.fileExists(atPath: destination.path(percentEncoded: false)) {
            _ = try manager.replaceItemAt(destination, withItemAt: copy)
        } else {
            try manager.moveItem(at: copy, to: destination)
        }
    }

    /// Replaces the contents of an item, after a duplicate of its version was put in the Trash of this Mac.
    @concurrent func replace(
        _ item: String, having digest: String, with copy: String, having copyDigest: String
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // The user sees the name of the duplicate in the Trash.
        let mine = try await duplicate(copy, having: copyDigest, in: directory.appending(path: "copy"))
        let theirs = try await duplicate(item, having: digest, in: directory.appending(path: "item"))
        try Task.checkCancellation()
        try trash(theirs)
        try Task.checkCancellation()
        try await write(item, options: .forReplacing) { location in
            // Somebody can have saved it since.
            guard try Self.digest(location) == digest else { throw Failure.otherContents }
            _ = try FileManager.default.replaceItemAt(location, withItemAt: mine)
        }
    }

    private func duplicate(_ identifier: String, having digest: String, in directory: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let duplicate = try await read(identifier) { location in
            let duplicate = directory.appending(path: location.lastPathComponent)
            try FileManager.default.copyItem(at: location, to: duplicate)
            return duplicate
        }
        guard try Self.digest(duplicate) == digest else { throw Failure.otherContents }
        return duplicate
    }

    private static func isDataless(_ location: URL) throws -> Bool {
        var status = stat()
        guard lstat(location.path(percentEncoded: false), &status) == 0 else { throw CocoaError(.fileReadUnknown) }
        return status.st_flags & UInt32(SF_DATALESS) != 0
    }

    private static func digest(_ location: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: location)
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1 << 20), !bytes.isEmpty { hash.update(data: bytes) }
        return Data(hash.finalize()).base64EncodedString()
    }

    private func read<Value>(_ identifier: String, _ work: (URL) throws -> Value) async throws -> Value {
        try await locate(identifier).whileAccessing { location in
            var refusal: NSError?
            var result: Result<Value, any Error>?
            NSFileCoordinator().coordinate(readingItemAt: location, options: [], error: &refusal) { url in
                result = Result { try work(url) }
            }
            return try (result ?? .failure(refusal ?? CocoaError(.fileReadUnknown))).get()
        }
    }

    private func write(_ identifier: String, options: NSFileCoordinator.WritingOptions, _ work: (URL) throws -> Void) async throws {
        try await locate(identifier).whileAccessing { location in
            var refusal: NSError?
            var result: Result<Void, any Error>?
            NSFileCoordinator().coordinate(writingItemAt: location, options: options, error: &refusal) { url in
                result = Result { try work(url) }
            }
            try (result ?? .failure(refusal ?? CocoaError(.fileWriteUnknown))).get()
        }
    }
}

private extension URL {
    func whileAccessing<Value>(_ work: (URL) throws -> Value) rethrows -> Value {
        let isAccessing = startAccessingSecurityScopedResource()
        defer { if isAccessing { stopAccessingSecurityScopedResource() } }
        return try work(self)
    }
}

extension DomainService {
    func files(in folder: AccountFolder) throws -> ItemFiles {
        let manager = try manager(of: folder)
        return ItemFiles { try await Self.location(of: NSFileProviderItemIdentifier($0), in: manager) }
    }
}
