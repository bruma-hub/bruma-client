// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Observation

/// What a problem report is made of, besides the accounts; replaced in tests.
struct ReportSources {
    /// Where the engine of an account writes its log files.
    let logsDirectory: (Account.ID) -> URL?
    /// Nil if the app's own messages cannot be read.
    let appLog: @Sendable () async -> [AppLogEntry]?
    let appVersion, systemVersion: String
}

/// The problem report the user is about to save. Nothing of it is sent anywhere.
@MainActor @Observable final class ReportModel {
    var text = "" {
        didSet { if text != oldValue { discard() } }
    }
    var includesNames = false {
        didSet { if includesNames != oldValue { discard() } }
    }
    /// The problem the window was opened from.
    private(set) var subject: ActivityRow?
    /// Kept until something it was made of is changed, so that what was shown is what is saved.
    private(set) var report: Report?
    private(set) var isCreating = false
    /// From the press of Save until the report is written, or not.
    private(set) var isSaving = false
    private(set) var problem: String?

    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var closings = 0
    @ObservationIgnored private var creation: Task<Report?, Never>?
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let sources: ReportSources

    init(model: AppModel, sources: ReportSources) {
        self.model = model
        self.sources = sources
    }

    func ask(about row: ActivityRow?) {
        subject = row
        discard()
    }

    /// To be called when the window closes: the next report starts anew, without names.
    func close() {
        cancel()
        isSaving = false
        closings += 1
        text = ""
        includesNames = false
        subject = nil
        discard()
    }

    private func discard() {
        revision += 1
        report = nil
        problem = nil
    }

    /// Nil if the wait was cancelled.
    func create() async -> Report? {
        if let report { return report }
        let task = Task { await build() }
        creation = task
        isCreating = true
        let created = await task.value
        guard creation == task else { return nil }
        creation = nil
        isCreating = false
        report = created
        return created
    }

    func cancel() {
        creation?.cancel()
        creation = nil
        isCreating = false
    }

    private func build() async -> Report? {
        while !Task.isCancelled {
            let asked = revision
            guard let input = await input(), let created = try? await Self.build(input) else { break }
            if asked == revision { return Task.isCancelled ? nil : created }
        }
        return nil
    }

    /// `choose` asks where, and returns nil if the user does not save. What is saved is what the window shows then.
    func save(choosing choose: () async -> URL?) async {
        // One panel at most.
        guard !isSaving else { return }
        isSaving = true
        let window = closings
        // A save left behind by a closed window must not free the next one.
        defer { if closings == window { isSaving = false } }
        // Before the panel, so that the wait is in the window.
        guard await create() != nil else { return }
        let closingsBefore = closings
        guard let destination = await choose(), closings == closingsBefore, let report = await create() else { return }
        await save(report, to: destination)
    }

    func save(_ report: Report, to destination: URL) async {
        problem = nil
        do {
            try await Self.write(report, to: destination)
        } catch {
            problem = "The report could not be saved: \(error.localizedDescription)"
        }
    }

    /// Nil if cancelled, which also ends the requests to the engine.
    private func input() async -> ReportInput? {
        var input = ReportInput(date: .now)
        input.text = text
        input.includesNames = includesNames
        input.subject = subject
        input.appVersion = sources.appVersion
        input.systemVersion = sources.systemVersion
        input.appProblems = [model.startupProblem, model.preservedFilesProblem].compactMap(\.self)
        input.preserved = model.preservedFiles
        for session in model.sessions {
            if Task.isCancelled { return nil }
            input.accounts.append(await session.reportAccount(logsDirectory: sources.logsDirectory(session.id)))
        }
        if Task.isCancelled { return nil }
        let (credentials, hasEveryPassword) = await model.reportCredentials()
        input.credentials = credentials
        input.hasUnreadPasswords = !hasEveryPassword
        if Task.isCancelled { return nil }
        input.appLog = await sources.appLog()
        return Task.isCancelled ? nil : input
    }

    // Off the main actor: log files can be large.
    @concurrent private static func build(_ input: ReportInput) async throws -> Report {
        try Report(input, checking: Task.checkCancellation)
    }

    @concurrent private static func write(_ report: Report, to destination: URL) async throws {
        try report.zipped().write(to: destination, options: .atomic)
    }
}
