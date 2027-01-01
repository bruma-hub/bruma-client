// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

@MainActor @Suite("Removing an account in Settings") struct AccountRemovalTests {
    private let world: AccountWorld
    private let model: AppModel
    private let removal: AccountRemoval
    private let preserved = URL(filePath: "/preserved")

    /// What the user was asked and told, with the answers still to give.
    @MainActor private final class User {
        var answers: [RemovalPrompt.Button]
        var asked: [RemovalPrompt] = []
        var openedFinder = 0
        var openedSystemSettings = 0
        var beforeAnswering: @MainActor () async -> Void = {}

        init(_ answers: [RemovalPrompt.Button]) {
            self.answers = answers
        }

        var actions: AccountRemoval.Actions {
            AccountRemoval.Actions(
                ask: { prompt in
                    self.asked.append(prompt)
                    await self.beforeAnswering()
                    return self.answers.isEmpty ? .cancel : self.answers.removeFirst()
                },
                openSystemSettings: { self.openedSystemSettings += 1 },
                openFinder: { _ in self.openedFinder += 1 }
            )
        }
    }

    init() throws {
        world = try AccountWorld()
        model = AppModel(services: world.services)
        removal = AccountRemoval(model: model)
    }

    private func startWithAccount() async throws -> AccountSession {
        _ = try world.existingAccount()
        await model.start()
        let session = try #require(model.sessions.first)
        #expect(await eventually { session.isConnected })
        world.journal.clear()
        return session
    }

    private func turnOff(_ session: AccountSession) async {
        world.folders.set(session.id, enabled: false)
        #expect(await eventually { !session.isFolderEnabled })
    }

    @Test func cancelKeepsTheAccount() async throws {
        let session = try await startWithAccount()
        let user = User([.cancel])

        await removal.remove(session, with: user.actions)

        #expect(user.asked == [.confirmation(name: "ana", server: "cloud.example.com", folder: .on)])
        #expect(model.sessions.map(\.id) == [session.id])
        #expect(world.journal.entries.isEmpty)
        session.stop()
    }

    @Test func saysWhereUnsentChangesAre() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock { $0.preserved = preserved }
        let user = User([.remove])

        await removal.remove(session, with: user.actions)

        #expect(model.sessions.isEmpty)
        #expect(user.asked.count == 1, "Only the question is asked on the window of Settings.")
        #expect(removal.results.map(\.prompt) == [.preserved(in: preserved)])
        #expect(removal.results.map(\.location) == [preserved])
        #expect(removal.removing == nil)

        removal.answer(try #require(removal.results.first), with: .done)
        #expect(removal.results.isEmpty)
    }

    @Test func saysNothingWhenThereWasNothingToKeep() async throws {
        let session = try await startWithAccount()
        let user = User([.remove])

        await removal.remove(session, with: user.actions)

        #expect(model.sessions.isEmpty)
        #expect(removal.results.isEmpty)
    }

    @Test(arguments: [RemovalPrompt.Button.openFinder, .openSystemSettings])
    func offersToTurnOnAFolderThatIsOffAndKeepsTheAccount(answer: RemovalPrompt.Button) async throws {
        let session = try await startWithAccount()
        await turnOff(session)
        let user = User([answer])

        await removal.remove(session, with: user.actions)

        #expect(user.asked == [.confirmation(name: "ana", server: "cloud.example.com", folder: .off)])
        #expect(user.openedFinder == (answer == .openFinder ? 1 : 0))
        #expect(user.openedSystemSettings == (answer == .openSystemSettings ? 1 : 0))
        #expect(model.sessions.map(\.id) == [session.id])
        #expect(!world.journal.entries.contains("remove folder"))
        session.stop()
    }

    @Test func asksAgainIfTheFolderIsTurnedOffWhileTheQuestionIsOpen() async throws {
        let session = try await startWithAccount()
        let user = User([.remove, .cancel])
        user.beforeAnswering = { [world] in
            if user.asked.count == 1 { world.folders.set(session.id, enabled: false) }
        }

        await removal.remove(session, with: user.actions)

        #expect(user.asked.map(\.buttons) == [[.remove, .cancel], [.openSystemSettings, .openFinder, .remove, .cancel]])
        #expect(model.sessions.map(\.id) == [session.id])
        #expect(!world.journal.entries.contains("remove folder"))
        session.stop()
    }

    @Test func aFailureKeepsTheAccountAndSaysWhy() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock { $0.refusesToRemove = true }
        let user = User([.remove])

        await removal.remove(session, with: user.actions)

        #expect(removal.results.map(\.prompt.title) == ["The account was not removed"])
        #expect(removal.results.map(\.prompt.buttons) == [[.ok]])
        #expect(model.sessions.map(\.id) == [session.id])
        session.stop()
    }

    @Test func aResultThatWasNotAnsweredStaysListed() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock { $0.refusesToRemove = true }
        await removal.remove(session, with: User([.remove]).actions)

        let result = try #require(removal.results.first)
        #expect(result.account == "ana — cloud.example.com")
        let next = AppModel(services: world.services)
        await next.start()
        #expect(next.preservedFiles.map(\.message) == [result.prompt.message])

        removal.answer(result, with: .ok)
        #expect(model.preservedFiles.isEmpty)
        next.sessions.forEach { $0.stop() }
        session.stop()
    }

    @Test func aPasswordThatStaysValidIsSaidBesideAnotherFailure() async throws {
        try Data("{ not json".utf8).write(to: world.directory.appending(path: "AccountsToRevoke.json"))
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.revocationFailure = .unreachable }
        world.folders.state.withLock { $0.preserved = preserved }
        // A list that cannot be read is not added to, so the location of the kept files is not saved.
        try Data().write(to: world.preservedURL)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: world.preservedURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: world.preservedURL.path) }

        await removal.remove(session, with: User([.remove]).actions)

        let message = try #require(removal.results.first).prompt.message
        #expect(message.contains("could not save this location"))
        #expect(message.contains("Its app password still works"))
    }

    @Test func aProblemAfterTheRemovalStillShowsTheFiles() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock {
            $0.preserved = preserved
            $0.lostItems = ["link"]
        }
        let user = User([.remove])

        await removal.remove(session, with: user.actions)

        #expect(model.sessions.isEmpty)
        let result = try #require(removal.results.first)
        #expect(result.prompt.title == "Remove Account")
        #expect(result.prompt.message.contains("could not be kept: link."))
        #expect(result.prompt.message.contains("“/preserved”"))
        #expect(result.location == preserved)
    }

    @Test func everyLossIsSaidBesideAnotherFailure() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock {
            $0.preserved = preserved
            $0.lostItems = ["link"]
        }
        try world.setListWritable(false)
        defer { try? world.setListWritable(true) }

        await removal.remove(session, with: User([.remove]).actions)

        let message = try #require(removal.results.first).prompt.message
        #expect(message.contains("could not be saved"))
        #expect(message.contains("could not be kept: link."))
    }

    @Test func aRepeatedRemovalStillNamesItsFolder() async throws {
        let removalID = UUID()
        try PreservedFilesStore(fileURL: world.preservedURL).add(PreservedFiles(
            accountName: "ana", server: "cloud.example.com", location: nil, notes: [.locationUnknown], removalID: removalID
        ))
        let session = try await startWithAccount()
        world.folders.state.withLock {
            $0.removalID = removalID
            $0.preserved = preserved
            $0.lostItems = ["link"]
        }

        await removal.remove(session, with: User([.remove]).actions)

        #expect(removal.results.map(\.location) == [preserved])
    }

    @Test func anAccountWithoutFolderIsNotSaidToBeTurnedOff() async throws {
        world.folders.state.withLock { $0.refusesToAdd = true }
        let account = try world.existingAccount()
        world.folders.state.withLock { $0.enabled = [:] }
        await model.start()
        let session = try #require(model.sessions.first)
        #expect(session.state == .folderMissing)
        let user = User([.cancel])

        await removal.remove(session, with: user.actions)

        #expect(user.asked == [.confirmation(name: account.displayName, server: "cloud.example.com", folder: .missing)])
        session.stop()
    }

    @Test func aSecondRequestWhileOneRunsIsDropped() async throws {
        let session = try await startWithAccount()
        let gate = StepGate()
        let first = User([.cancel])
        first.beforeAnswering = { await gate.wait() }
        let second = User([.remove])
        let running = Task { await removal.remove(session, with: first.actions) }
        #expect(await eventually { gate.isReached })

        await removal.remove(session, with: second.actions)
        gate.open()
        await running.value

        #expect(second.asked.isEmpty)
        #expect(model.sessions.map(\.id) == [session.id])
        session.stop()
    }
}
