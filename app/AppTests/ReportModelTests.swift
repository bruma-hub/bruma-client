// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import NextcloudFileProviderXPC
import Synchronization
import Testing

@MainActor @Suite("Problem reports", .timeLimit(.minutes(1)))
struct ReportModelTests {
    private let world: AccountWorld
    private let model: AppModel

    init() throws {
        world = try AccountWorld()
        model = AppModel(services: world.services)
    }

    private func reports(appLog: [AppLogEntry]? = [], reading: @escaping @Sendable () -> Void = {}) -> ReportModel {
        let directory = world.directory
        return ReportModel(model: model, sources: ReportSources(
            logsDirectory: { directory.appending(path: "\($0.uuidString)/Logs") },
            appLog: {
                reading()
                return appLog
            }, appVersion: "0.1 (1)", systemVersion: "26.0"
        ))
    }

    private func startWithAccount() async throws -> AccountSession {
        _ = try world.existingAccount(password: "Kp4Xq-9mTz2-Ab7cD-eF8gH-jK3Lm")
        await model.start()
        let session = try #require(model.sessions.first)
        // The monitor's first check is over too, so that nothing asks the server by itself any more.
        try #require(await eventually { session.isConnected && world.clock.isWaitedFor && world.checkClock.isWaitedFor })
        return session
    }

    private func stopAll() { model.sessions.forEach { $0.stop() } }

    private func text(_ report: Report) -> String {
        report.files.map { String(decoding: $0.contents, as: UTF8.self) }.joined()
    }

    @Test func aReportCanBeMadeWithoutAnAccount() async throws {
        await model.start()
        let reports = reports(appLog: nil)
        reports.text = "Nothing works."

        let report = try #require(await reports.create())

        #expect(text(report).contains("No account is connected."))
        #expect(text(report).contains("Nothing works."))
        #expect(text(report).contains("The app’s messages could not be read."))
    }

    @Test func thePasswordOfAnAccountNeverPasses() async throws {
        let session = try await startWithAccount()
        let reports = reports()
        reports.text = "My password is Kp4Xq-9mTz2-Ab7cD-eF8gH-jK3Lm."
        reports.includesNames = true

        let report = try #require(await reports.create())

        #expect(!text(report).contains("Kp4Xq"))
        #expect(text(report).contains(session.account.userID))
        stopAll()
    }

    @Test func makingAReportChangesNothing() async throws {
        let session = try await startWithAccount()
        let engine = try #require(world.engine(of: session.id))
        let (requests, checks, signals) = (world.servers.requests, world.servers.checks, engine.signals)
        world.journal.clear()

        _ = await reports().create()

        #expect(world.journal.entries.isEmpty)
        #expect(world.servers.requests == requests && world.servers.checks == checks)
        #expect(engine.signals == signals && engine.connects == 1 && engine.cancelled.isEmpty && engine.uploaded.isEmpty)
        stopAll()
    }

    @Test func anEngineThatDoesNotAnswerIsSaid() async throws {
        let session = try await startWithAccount()
        try #require(world.engine(of: session.id)).facts = nil

        let report = try #require(await reports().create())

        #expect(text(report).contains("account-1: the engine did not answer."))
        stopAll()
    }

    @Test func whatTheEngineSaysIsInTheReport() async throws {
        let session = try await startWithAccount()
        let engine = try #require(world.engine(of: session.id))
        engine.facts = EngineFacts(failures: [], total: 0, serverVersion: "31.0.4")
        engine.setUploads(queued: [QueueItem(id: "7", name: "Plan.pdf", path: "Plan.pdf", state: .inProgress, kind: .upload)])

        let report = try #require(await reports().create())

        #expect(text(report).contains("Server version: 31.0.4"))
        #expect(text(report).contains("name-1.pdf"))
        stopAll()
    }

    @Test func theShownReportIsTheSavedOne() async throws {
        await model.start()
        let reports = reports()
        reports.text = "First"
        let shown = try #require(await reports.create())
        let destination = world.directory.appending(path: "report.zip")

        await reports.save(shown, to: destination)

        #expect(await reports.create() == shown)
        #expect(reports.problem == nil)
        let unzip = Process()
        unzip.executableURL = URL(filePath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", destination.path, world.directory.path]
        try unzip.run()
        unzip.waitUntilExit()
        for file in shown.files {
            let saved = world.directory.appending(path: "\(Report.folderName)/\(file.name)")
            #expect(try Data(contentsOf: saved) == file.contents, "\(file.name)")
        }
    }

    @Test func aChangeMakesAnotherReport() async throws {
        await model.start()
        let reports = reports()
        reports.text = "First"
        _ = await reports.create()

        reports.text = "Second"

        #expect(reports.report == nil)
        let second = try #require(await reports.create())
        #expect(text(second).contains("Second"))
        reports.includesNames = true
        #expect(reports.report == nil)
    }

    @Test func theProblemAReportWasStartedFromIsInIt() async throws {
        await model.start()
        let reports = reports()
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.problems = [SyncProblem(path: "Plan.pdf", name: "Plan.pdf", failure: .refused, itemIdentifier: "7")]
        reports.ask(about: ActivityRow.rows(of: [account]).first)

        let report = try #require(await reports.create())

        #expect(text(report).contains("About: name-1.pdf"))
    }

    @Test func aDestinationThatCannotBeWrittenIsSaidAndNothingIsLost() async throws {
        await model.start()
        let reports = reports()
        reports.text = "Kept"
        reports.includesNames = true
        let shown = try #require(await reports.create())

        await reports.save(shown, to: world.directory.appending(path: "missing/report.zip"))

        #expect(reports.problem?.hasPrefix("The report could not be saved: ") == true)
        #expect(reports.text == "Kept" && reports.includesNames && reports.report == shown)
    }

    @Test func closingTheWindowEndsTheReport() async {
        await model.start()
        let reports = reports()
        reports.text = "Mine"
        reports.includesNames = true
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.problems = [SyncProblem(path: "Plan.pdf", name: "Plan.pdf", failure: .refused, itemIdentifier: "7")]
        reports.ask(about: ActivityRow.rows(of: [account]).first)
        _ = await reports.create()

        reports.close()

        #expect(reports.text.isEmpty && !reports.includesNames && reports.subject == nil && reports.report == nil)
    }

    @Test func theWaitForAReportCanBeCancelled() async throws {
        let session = try await startWithAccount()
        let engine = try #require(world.engine(of: session.id))
        engine.isSilent = true
        let reports = reports()
        let creation = Task { await reports.create() }
        #expect(await eventually { engine.factsAsked == 1 })
        #expect(reports.isCreating)

        reports.cancel()

        #expect(!reports.isCreating)
        #expect(await creation.value == nil)
        #expect(reports.report == nil)
        stopAll()
    }

    @Test func aCancelledReportReadsNothingMore() async throws {
        let session = try await startWithAccount()
        let engine = try #require(world.engine(of: session.id))
        engine.isSilent = true
        let read = ReadCount()
        let reports = reports { read.note() }
        let creation = Task { await reports.create() }
        #expect(await eventually { engine.factsAsked == 1 })

        reports.cancel()
        _ = await creation.value

        #expect(read.count == 0)
        stopAll()
    }

    private func summary(in zip: URL) throws -> String {
        let unzip = Process()
        unzip.executableURL = URL(filePath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, world.directory.path]
        try unzip.run()
        unzip.waitUntilExit()
        return try String(contentsOf: world.directory.appending(path: "\(Report.folderName)/Summary.txt"), encoding: .utf8)
    }

    @Test func whatIsSavedIsWhatTheWindowShowsWhenTheUserChoosesWhere() async throws {
        await model.start()
        let reports = reports()
        reports.includesNames = true
        let destination = world.directory.appending(path: "report.zip")

        await reports.save(choosing: {
            reports.includesNames = false
            return destination
        })

        #expect(try summary(in: destination).contains("replaced by stand-ins"))
    }

    @Test func nothingIsSavedOnceTheWindowIsClosed() async {
        await model.start()
        let reports = reports()
        reports.includesNames = true
        let destination = world.directory.appending(path: "report.zip")

        await reports.save(choosing: {
            reports.close()
            return destination
        })

        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aSecondPressOfSaveDoesNotAskAgain() async {
        await model.start()
        let reports = reports()
        let gate = StepGate()
        var asked = 0
        let first = Task {
            await reports.save(choosing: {
                asked += 1
                await gate.wait()
                return nil
            })
        }
        #expect(await eventually { gate.isReached })
        #expect(reports.isSaving)

        await reports.save(choosing: {
            asked += 1
            return nil
        })
        gate.open()
        await first.value

        #expect(asked == 1)
        #expect(!reports.isSaving)
    }

    @Test func aSaveLeftByAClosedWindowDoesNotFreeTheNextOne() async {
        await model.start()
        let reports = reports()
        let (old, new) = (StepGate(), StepGate())
        let first = Task { await reports.save(choosing: { await old.wait(); return nil }) }
        #expect(await eventually { old.isReached })

        reports.close()
        let second = Task { await reports.save(choosing: { await new.wait(); return nil }) }
        #expect(await eventually { new.isReached })
        old.open()
        await first.value

        #expect(reports.isSaving)
        new.open()
        await second.value
    }

    @Test func theLogsAreSweptBeforeAnAccountCanBeAdded() async throws {
        _ = try world.existingAccount()
        world.folders.state.withLock { $0.enabled = [:] }
        let gate = StepGate()
        world.folders.state.withLock { $0.whileAdding = { await gate.wait() } }
        let start = Task { await model.start() }
        #expect(await eventually { gate.isReached })

        #expect(world.folders.logsKept.count == 1)

        gate.open()
        await start.value
        stopAll()
    }

    @Test func aLaunchDeletesTheLogsWhichNoFolderOrAccountHas() async throws {
        let session = try await startWithAccount()

        #expect(world.folders.logsKept == [[session.id]])
        stopAll()
    }
}

private final class ReadCount: Sendable {
    private let reads = Mutex(0)
    var count: Int { reads.withLock { $0 } }
    func note() { reads.withLock { $0 += 1 } }
}
