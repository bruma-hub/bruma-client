// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Synchronization
import Testing

@MainActor @Suite("Rebuilding a Finder folder", .timeLimit(.minutes(1)))
struct FolderRebuildTests {
    private let world: AccountWorld
    private let preserved = URL(filePath: "/preserved")

    init() throws {
        world = try AccountWorld()
    }

    private func start() async throws -> (AppModel, AccountSession, Account) {
        let account = try world.existingAccount()
        let model = AppModel(services: world.services)
        await model.start()
        let session = try #require(model.sessions.first)
        #expect(await eventually { session.isConnected })
        world.journal.clear()
        return (model, session, account)
    }

    private func stop(_ model: AppModel) {
        model.sessions.forEach { $0.stop() }
    }

    @Test func theFolderIsReplacedAndTheAccountStays() async throws {
        let (model, session, account) = try await start()

        #expect(try await model.rebuildFolder(of: session) == nil)

        #expect(await eventually { model.sessions.first?.isConnected == true })
        #expect(world.journal.entries == ["delete engine password", "remove folder to rebuild", "delete support files", "add folder", "configure"])
        #expect(model.sessions.map(\.id) == [account.id])
        #expect(model.sessions.first !== session)
        #expect(try world.store.load() == [account])
        #expect(world.passwords.saved == [account.id: "secret"])
        #expect(world.servers.revoked.isEmpty)
        stop(model)
    }

    @Test func whatWasKeptIsRecordedBeforeTheDatabaseIsDeleted() async throws {
        let (model, session, _) = try await start()
        let recorded = Mutex<[URL?]>([])
        let store = world.services.preservedFiles
        world.folders.state.withLock {
            $0.preserved = preserved
            $0.whileDeletingSupportFiles = { recorded.withLock { $0 = ((try? store.load()) ?? []).map(\.location) } }
        }

        #expect(try await model.rebuildFolder(of: session) == preserved)

        #expect(recorded.withLock { $0 } == [preserved])
        #expect(model.preservedFiles.map(\.location) == [preserved])
        stop(model)
    }

    @Test func aLocationThatCannotBeSavedIsStillSaid() async throws {
        try FileManager.default.createDirectory(at: world.preservedURL, withIntermediateDirectories: true)
        let (model, session, _) = try await start()
        world.folders.state.withLock { $0.preserved = preserved }

        await #expect(throws: AccountError.rebuiltButNotRecorded(preserved)) { try await model.rebuildFolder(of: session) }

        #expect(world.journal.entries.contains("add folder"))
        stop(model)
    }

    @Test func aFolderThatCannotBeRemovedStaysWithItsDatabase() async throws {
        let (model, session, _) = try await start()
        world.folders.state.withLock { $0.removalFailure = .notCopied(path: "Plan.txt") }

        let error = await #expect(throws: AccountError.self) { try await model.rebuildFolder(of: session) }

        #expect(error?.errorDescription?.hasPrefix("The Finder folder was not rebuilt, because “Plan.txt”") == true)
        #expect(await eventually { world.journal.entries.last == "configure" })
        #expect(world.journal.entries == ["delete engine password", "remove folder to rebuild", "configure"])
        #expect(model.sessions.first === session)
        stop(model)
    }

    @Test func aFolderThatIsTurnedOffIsLeftAlone() async throws {
        let (model, session, account) = try await start()
        world.folders.set(account.id, enabled: false)

        await #expect(throws: AccountError.self) { try await model.rebuildFolder(of: session) }

        #expect(!world.journal.entries.contains("delete engine password"))
        #expect(!world.journal.entries.contains("remove folder to rebuild"))
        stop(model)
    }

    /// Without it, an interruption would leave an account that the next launch drops.
    @Test func anAccountWithoutAPasswordKeepsItsFolder() async throws {
        let (model, session, account) = try await start()
        world.passwords.state.withLock { $0.saved[account.id] = nil }

        await #expect(throws: AccountError.noPasswordToRebuild) { try await model.rebuildFolder(of: session) }

        #expect(!world.journal.entries.contains("remove folder to rebuild"))
        stop(model)
    }

    @Test func aSessionTheEngineDidNotForgetIsAskedAboutAgainBeforeItIsSetUp() async throws {
        world.prepareEngine = { $0.deletesPassword = false }
        let (model, session, _) = try await start()

        _ = try await model.rebuildFolder(of: session)

        #expect(await eventually { world.journal.entries.last == "configure" })
        #expect(world.journal.entries == [
            "delete engine password", "delete engine password", "remove folder to rebuild", "delete support files", "add folder",
            "delete engine password", "configure",
        ])
        stop(model)
    }

    @Test func aFolderThatIsNotAddedIsSaidAndAddedAtTheNextLaunch() async throws {
        let (model, session, account) = try await start()
        world.folders.state.withLock {
            $0.preserved = preserved
            $0.refusesToAdd = true
        }

        await #expect(throws: AccountError.folderNotAdded(preservedFiles: preserved)) {
            try await model.rebuildFolder(of: session)
        }
        #expect(model.sessions.map(\.id) == [account.id])
        stop(model)

        world.folders.state.withLock { $0.refusesToAdd = false }
        let next = AppModel(services: world.services)
        await next.start()
        #expect(world.folders.ids == [account.id])
        stop(next)
    }

    @Test func aRebuildInterruptedAfterTheRemovalIsFinishedAtTheNextLaunch() async throws {
        let account = try world.existingAccount()
        world.folders.state.withLock {
            $0.enabled = [:]
            $0.unfinished = [RemovedFolder(id: UUID(), folderID: account.id, name: "Folder", preserved: preserved)]
        }
        let model = AppModel(services: world.services)

        await model.start()

        #expect(model.preservedFiles.map(\.location) == [preserved])
        #expect(world.folders.ids == [account.id])
        stop(model)
    }

    @Test(arguments: [ServerError.unreachable, .unavailable, .unauthorized])
    func aFolderIsNotRebuiltWithoutTheServersAnswer(failure: ServerError) async throws {
        let (model, session, _) = try await start()
        world.servers.state.withLock { $0.userFailure = failure }

        await #expect(throws: AccountError.rebuildWithoutServer(isRefused: failure == .unauthorized)) {
            try await model.rebuildFolder(of: session)
        }

        #expect(!world.journal.entries.contains("delete engine password"))
        #expect(!world.journal.entries.contains("remove folder to rebuild"))
        stop(model)
    }

    @Test(arguments: [true, false])
    func whatCouldNotBeKeptIsSaidAlsoWithoutALocation(hasALocation: Bool) async throws {
        let (model, session, _) = try await start()
        world.folders.state.withLock {
            $0.preserved = hasALocation ? preserved : nil
            $0.lostItems = ["Sub/link"]
        }
        let removal = AccountRemoval(model: model)

        await removal.rebuild(session, with: AccountRemoval.Actions(ask: { _ in .rebuild }, openSystemSettings: {}, openFinder: { _ in }))

        let messages = removal.results.map(\.prompt.message)
        #expect(messages.count == 1)
        #expect(messages.first?.contains("could not be kept: Sub/link.") == true)
        stop(model)
    }

    @Test func nothingHappensWithoutTheAnswer() async throws {
        let (model, session, _) = try await start()
        let asked = try await ask(about: session, in: model, answering: .cancel)

        #expect(asked == [.rebuild(name: "ana", server: "cloud.example.com")])
        #expect(world.journal.entries.isEmpty)
        stop(model)
    }

    @Test func anOrderedWipeWinsOverTheRebuild() async throws {
        let (model, session, _) = try await start()
        world.servers.state.withLock { $0.ordersWipe = ["secret"] }

        let asked = try await ask(about: session, in: model, answering: .rebuild)

        #expect(asked == [.wipeAhead(name: "ana", server: "cloud.example.com", keepsChanges: false)])
        #expect(model.sessions.isEmpty)
        // The wipe goes on by itself, and here to its end.
        #expect(await eventually { world.journal.entries.contains("delete password") })
        #expect(!world.journal.entries.contains("add folder"))
    }

    private func ask(
        about session: AccountSession, in model: AppModel, answering answer: RemovalPrompt.Button
    ) async throws -> [RemovalPrompt] {
        @MainActor final class Asked { var prompts: [RemovalPrompt] = [] }
        let asked = Asked()
        await AccountRemoval(model: model).rebuild(session, with: AccountRemoval.Actions(
            ask: { prompt in
                asked.prompts.append(prompt)
                return answer
            },
            openSystemSettings: {}, openFinder: { _ in }
        ))
        return asked.prompts
    }
}
