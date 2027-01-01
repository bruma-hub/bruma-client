// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

@MainActor @Suite("A wipe ordered by the server") struct RemoteWipeTests {
    private let world: AccountWorld
    private let preserved = URL(filePath: "/preserved")

    init() throws {
        world = try AccountWorld()
    }

    private func start(_ accounts: [String] = ["ana"]) async throws -> AppModel {
        for userID in accounts { _ = try world.existingAccount(userID: userID, password: "password of \(userID)") }
        let model = AppModel(services: world.services)
        await model.start()
        #expect(await eventually { model.sessions.allSatisfy(\.isConnected) })
        await world.checkClock.settle()
        world.journal.clear()
        return model
    }

    private func order(_ userID: String = "ana") {
        world.servers.state.withLock { _ = $0.ordersWipe.insert("password of \(userID)") }
    }

    private func refuse(with error: ServerError = .unauthorized) async {
        world.servers.state.withLock { $0.checkFailure = error }
        // A wipe ends the checks of its account.
        await world.checkClock.pass { !waiting.isEmpty || world.passwords.saved.isEmpty }
    }

    private var waiting: [PendingWipe] { (try? world.wipes.load()) ?? [] }

    private var removals: [String] {
        world.journal.entries.filter { ["remove folder", "erase folder", "delete support files", "report wipe"].contains($0) }
    }

    @Test(arguments: [ServerError.unauthorized, .unexpectedResponse(403)])
    func erasesEverythingAndThenReports(refusal: ServerError) async throws {
        let model = try await start()
        order()

        await refuse(with: refusal)

        #expect(await eventually { !model.wipeNotices.isEmpty && waiting.isEmpty })
        #expect(world.passwords.saved.isEmpty)
        #expect(removals == ["erase folder", "delete support files", "report wipe"])
        #expect(world.journal.entries.first == "delete engine password")
        #expect(model.sessions.isEmpty)
        #expect(try world.store.load().isEmpty)
        #expect(world.servers.state.withLock { $0.reportedWipes } == ["password of ana"])
        #expect(waiting.isEmpty)
        let result = try #require(AccountRemoval(model: model).results.first)
        #expect(result.prompt.title == "Account removed by your server")
        #expect(result.prompt.message.contains("were erased"))
        #expect(model.preservedFiles.map(\.id) == [result.id])
    }

    @Test func keepsChangesWhereRemovalKeepsThemAndSaysWhere() async throws {
        world.keepsChangesOnWipe = true
        let model = try await start()
        world.folders.state.withLock { $0.preserved = preserved }
        order()

        await refuse()

        #expect(await eventually { waiting.isEmpty && model.sessions.isEmpty && !model.wipeNotices.isEmpty })
        #expect(removals == ["remove folder", "delete support files", "report wipe"])
        #expect(model.preservedFiles.contains { $0.location == preserved })
        #expect(model.wipeNotices.first?.location == preserved)
        let removal = AccountRemoval(model: model)
        let result = try #require(removal.results.first)
        removal.answer(result, with: .done)
        #expect(removal.results.isEmpty)
    }

    @Test func affectsOnlyThatAccount() async throws {
        let model = try await start(["ana", "bo"])
        let other = try #require(model.sessions.last).account
        order()

        await refuse()

        #expect(await eventually { world.servers.state.withLock { !$0.reportedWipes.isEmpty } })
        #expect(await eventually { waiting.isEmpty })
        #expect(model.sessions.map(\.id) == [other.id])
        #expect(try world.store.load() == [other])
        #expect(world.folders.ids == [other.id])
        #expect(world.passwords.saved == [other.id: "password of bo"])
    }

    /// An ordinary refusal, and a question about the order that gets no answer.
    @Test(arguments: [nil, ServerError.unreachable, .unavailable, .cancelled])
    func aRefusalWithoutAConfirmedOrderRemovesNothing(failure: ServerError?) async throws {
        let model = try await start()
        if failure != nil {
            order()
            world.servers.state.withLock { $0.wipeCheckFailure = failure }
        }

        await refuse()

        #expect(await eventually { world.servers.state.withLock { $0.wipeChecks > 0 } })
        try await Task.sleep(for: .milliseconds(50))
        #expect(removals.isEmpty)
        #expect(waiting.isEmpty)
        #expect(model.sessions.count == 1)
        #expect(world.passwords.saved.count == 1)
    }

    @Test(arguments: [ServerError.unreachable, .unavailable, .unexpectedResponse(500), .insecureRedirect])
    func anythingButARefusalDoesNotEvenAsk(answer: ServerError) async throws {
        let model = try await start()
        order()

        await refuse(with: answer)
        await world.checkClock.settle()

        #expect(world.servers.state.withLock { $0.wipeChecks } == 0)
        #expect(removals.isEmpty)
        #expect(model.sessions.count == 1)
    }

    @Test func nothingIsRemovedWhileTheOrderCannotBeSaved() async throws {
        let model = try await start()
        // The list was read at the launch; from here on it cannot be written.
        try FileManager.default.createDirectory(
            at: world.wipesURL.appending(path: "in the way"), withIntermediateDirectories: true
        )
        order()

        await refuse()

        #expect(await eventually { !model.preservedFiles.isEmpty })
        #expect(removals.isEmpty)
        #expect(model.sessions.count == 1)
        #expect(try world.store.load().count == 1)
        #expect(model.preservedFiles.first?.message?.contains("could not save the order") == true)
    }

    @Test func anUnfinishedWipeIsNotReportedAndGoesOnAfterARestart() async throws {
        let model = try await start()
        world.folders.state.withLock { $0.refusesToRemove = true }
        order()
        await refuse()
        #expect(await eventually { !model.preservedFiles.isEmpty })
        #expect(!world.journal.entries.contains("report wipe"))
        #expect(waiting.map(\.isWiped) == [false])
        #expect(world.passwords.saved.count == 1)

        world.folders.state.withLock { $0.refusesToRemove = false }
        world.journal.clear()
        let restarted = AppModel(services: world.services)
        await restarted.start()

        #expect(await eventually { waiting.isEmpty })
        #expect(removals == ["erase folder", "delete support files", "report wipe"])
        #expect(!world.journal.entries.contains("add folder"))
        #expect(restarted.sessions.isEmpty)
        #expect(!restarted.wipeNotices.isEmpty)
    }

    @Test func aReportTheServerDidNotTakeIsMadeAgain() async throws {
        let model = try await start()
        world.servers.state.withLock { $0.wipeReportFailure = .unavailable }
        order()
        await refuse()
        #expect(await eventually { world.journal.entries.contains("report wipe") })
        #expect(waiting.map(\.isWiped) == [true])
        #expect(world.passwords.saved.count == 1)
        #expect(!model.wipeNotices.isEmpty)

        world.servers.state.withLock { $0.wipeReportFailure = nil }
        // A pause of the stopped session can still be ending, so one pass is not sure to reach the retry.
        for _ in 0 ..< 5 where !waiting.isEmpty { await world.wipeClock.pass { waiting.isEmpty } }

        #expect(await eventually { waiting.isEmpty })
        #expect(world.passwords.saved.isEmpty)
    }

    @Test func anOrderIsHeardWhileTheFolderIsOff() async throws {
        let model = try await start()
        let session = try #require(model.sessions.first)
        world.folders.set(session.id, enabled: false)
        #expect(await eventually { !session.isFolderEnabled })
        order()
        world.servers.state.withLock { $0.userFailure = .unauthorized }

        await world.wipeClock.pass { model.sessions.isEmpty }

        #expect(await eventually { model.sessions.isEmpty && waiting.isEmpty })
    }

    @Test func signingInAgainDoesNotLoseAnOrder() async throws {
        let model = try await start()
        let session = try #require(model.sessions.first)
        world.servers.state.withLock { $0.wipeCheckFailure = .unreachable }
        order()
        await refuse()
        #expect(await eventually { session.isSignInRequired })
        world.servers.state.withLock { $0.wipeCheckFailure = nil }

        let result = LoginResult(server: session.account.server, loginName: "ana", appPassword: "new")
        await #expect(throws: AccountError.wipeOrdered) { try await model.signInAgain(session, with: result) }

        #expect(await eventually { model.sessions.isEmpty && waiting.isEmpty })
        #expect(world.servers.revoked == ["new"])
    }

    @Test func anOrderForAPasswordThatWasReplacedRemovesNothing() async throws {
        let model = try await start()
        let id = try #require(model.sessions.first).id
        order()
        world.servers.state.withLock {
            $0.whileAskingAboutWipe = { [passwords = world.passwords] in passwords.state.withLock { $0.saved[id] = "newer" } }
        }

        await refuse()

        #expect(await eventually { world.servers.state.withLock { $0.wipeChecks > 0 } })
        try await Task.sleep(for: .milliseconds(50))
        #expect(removals.isEmpty)
        #expect(waiting.isEmpty)
        #expect(model.sessions.count == 1)
    }

    @Test func aSavedOrderIsCarriedOutThoughTheListStillHasTheAccount() async throws {
        let account = try world.existingAccount()
        try world.wipes.save([PendingWipe(account: account, keepsChanges: false)])
        let model = AppModel(services: world.services)

        await model.start()

        #expect(await eventually { waiting.isEmpty })
        #expect(model.sessions.isEmpty)
        #expect(!world.journal.entries.contains("configure"))
        #expect(removals == ["erase folder", "delete support files", "report wipe"])
    }

    @Test func aSavedOrderIsCarriedOutThoughTheAccountListCannotBeRead() async throws {
        let account = try world.existingAccount()
        try world.wipes.save([PendingWipe(account: account, keepsChanges: false)])
        try Data("damaged".utf8).write(to: world.fileURL)
        let model = AppModel(services: world.services)

        await model.start()

        #expect(await eventually { waiting.isEmpty })
        #expect(removals == ["erase folder", "delete support files", "report wipe"])
    }

    @Test func theServerIsNotToldWhileTheExtensionKeepsThePassword() async throws {
        world.prepareEngine = { $0.deletesPassword = false }
        let model = try await start()
        order()
        await refuse()
        // The first failure holds the wipe back, as the extension goes with the folder.
        #expect(await eventually { !waiting.isEmpty && world.wipeClock.pauses.count > 1 })
        #expect(removals.isEmpty)

        for _ in 0 ..< 5 where !waiting.isEmpty { await world.wipeClock.pass { waiting.isEmpty } }

        #expect(await eventually { waiting.isEmpty })
        #expect(removals == ["erase folder", "delete support files"])
        #expect(world.passwords.saved.isEmpty)
        #expect(model.wipeNotices.first?.message?.contains("was not told") == true)
    }

    @Test func theNoticeStaysUntilItIsDismissed() async throws {
        let model = try await start()
        order()
        await refuse()
        #expect(await eventually { waiting.isEmpty && !model.wipeNotices.isEmpty })

        let later = AppModel(services: world.services)
        await later.start()
        let removal = AccountRemoval(model: later)
        let result = try #require(removal.results.first)
        #expect(result.account == "ana — cloud.example.com")
        removal.answer(result, with: .ok)

        #expect(removal.results.isEmpty)
        let last = AppModel(services: world.services)
        await last.start()
        #expect(last.wipeNotices.isEmpty)
    }

    /// Answers what a removal asks, and notes it.
    @MainActor private final class User {
        var asked: [RemovalPrompt] = []
        var answer = RemovalPrompt.Button.remove
        var beforeAnswering: @MainActor () async -> Void = {}

        var actions: AccountRemoval.Actions {
            AccountRemoval.Actions(
                ask: { prompt in
                    self.asked.append(prompt)
                    await self.beforeAnswering()
                    return prompt.buttons.contains(self.answer) ? self.answer : .ok
                },
                openSystemSettings: {}, openFinder: { _ in }
            )
        }
    }

    @Test(arguments: [false, true])
    func aRemovalSaysBeforehandWhatAnOrderWillDo(keeps: Bool) async throws {
        world.keepsChangesOnWipe = keeps
        let model = try await start()
        let session = try #require(model.sessions.first)
        order()
        let user = User()

        await AccountRemoval(model: model).remove(session, with: user.actions)

        #expect(user.asked == [.wipeAhead(name: "ana", server: "cloud.example.com", keepsChanges: keeps)])
        #expect(await eventually { waiting.isEmpty })
        #expect(removals.first == (keeps ? "remove folder" : "erase folder"))
    }

    @Test func aRemovalAsksTheServerOnce() async throws {
        let model = try await start()
        let session = try #require(model.sessions.first)
        let user = User()

        await AccountRemoval(model: model).remove(session, with: user.actions)

        #expect(user.asked == [.confirmation(name: "ana", server: "cloud.example.com", folder: .on)])
        #expect(world.servers.state.withLock { $0.wipeChecks } == 1)
        #expect(await eventually { world.questionClock.pauses == [.seconds(5)] })
    }

    @Test func aRemovalGoesOnWhenTheServerDoesNotAnswerInTime() async throws {
        let model = try await start()
        let session = try #require(model.sessions.first)
        let gate = StepGate()
        world.servers.state.withLock { $0.beforeAnsweringAboutWipe = { await gate.wait() } }
        defer { gate.open() }
        let removal = AccountRemoval(model: model)
        let user = User()
        user.answer = .cancel

        let removing = Task { await removal.remove(session, with: user.actions) }
        #expect(await eventually { removal.asking == session.id })
        await world.questionClock.pass { removal.asking == nil }
        await removing.value

        #expect(user.asked == [
            .confirmation(name: "ana", server: "cloud.example.com", folder: .on, isServerSilent: true)
        ])
        #expect(removal.asking == nil)
    }

    @Test(arguments: [false, true])
    func signingInWhileARemovalIsDecidedLeavesTheOrderToTheDecision(removes: Bool) async throws {
        let model = try await start()
        let session = try #require(model.sessions.first)
        order()
        model.holdOrders(of: session.id)

        let result = LoginResult(server: session.account.server, loginName: "ana", appPassword: "new")
        await #expect(throws: AccountError.wipeOrdered) { try await model.signInAgain(session, with: result) }

        #expect(removals.isEmpty)
        #expect(waiting.isEmpty)
        if removes {
            _ = try await model.removeAccount(session, isServerAsked: true)
        }
        await model.releaseOrders(of: session.id)
        #expect(await eventually { waiting.isEmpty && model.sessions.isEmpty && !model.wipeNotices.isEmpty })
        #expect(removals.first == (removes ? "remove folder" : "erase folder"))
    }

    @Test(arguments: [false, true])
    func anOrderAfterADamagedListKeepsTheChanges(isAlreadyPutAside: Bool) async throws {
        try Data("damaged".utf8).write(to: world.wipesURL)
        // As an earlier run leaves it once it has saved a new list.
        if isAlreadyPutAside { _ = try world.wipes.load() }
        let model = try await start()
        #expect(removals.isEmpty)
        order()

        await refuse()

        #expect(await eventually { waiting.isEmpty && !model.wipeNotices.isEmpty })
        #expect(removals == ["remove folder", "delete support files", "report wipe"])
        #expect(model.wipeNotices.first?.message?.contains("list of wipes was damaged") == true)
    }

    @Test func theSettingShowsWhatWasChosen() async throws {
        let model = try await start()
        #expect(!model.isWipeListDamaged && !model.shownKeepsChangesOnWipe)

        model.chooseKeepsChangesOnWipe(true)

        #expect(world.keepsChangesOnWipe && model.shownKeepsChangesOnWipe)
    }

    @Test func aDamagedListShowsThatChangesAreKept() async throws {
        try Data("damaged".utf8).write(to: world.wipesURL)
        let model = try await start()

        #expect(model.isWipeListDamaged && model.shownKeepsChangesOnWipe)
        #expect(!world.keepsChangesOnWipe)
    }

    @Test(arguments: [false, true])
    func aChoiceAfterADamagedListCounts(keeps: Bool) async throws {
        try Data("damaged".utf8).write(to: world.wipesURL)
        let model = try await start()

        model.chooseKeepsChangesOnWipe(keeps)

        #expect(!model.isWipeListDamaged && !world.wipes.hasBeenDamaged)
        #expect(model.shownKeepsChangesOnWipe == keeps)
        order()
        await refuse()
        #expect(await eventually { waiting.isEmpty && !model.wipeNotices.isEmpty })
        #expect(removals.first == (keeps ? "remove folder" : "erase folder"))
    }

    @Test func aChoiceDoesNotEraseWhatAWaitingWipeKeeps() async throws {
        try Data("damaged".utf8).write(to: world.wipesURL)
        let model = try await start()
        world.folders.state.withLock { $0.refusesToRemove = true }
        order()
        await refuse()
        // The first try has failed, so the order still waits.
        #expect(await eventually { !model.preservedFiles.isEmpty })

        model.chooseKeepsChangesOnWipe(false)
        world.folders.state.withLock { $0.refusesToRemove = false }
        world.journal.clear()
        let restarted = AppModel(services: world.services)
        await restarted.start()

        #expect(await eventually { waiting.isEmpty })
        #expect(removals == ["remove folder", "delete support files", "report wipe"])
    }

    @Test func anOrderLostWithItsListIsAskedForAgain() async throws {
        // Kept, as a model which is gone hears no order.
        let model = try await start()
        world.folders.state.withLock { $0.refusesToRemove = true }
        order()
        await refuse()
        #expect(await eventually { !model.preservedFiles.isEmpty })
        #expect(waiting.count == 1)
        #expect(try world.store.load().count == 1)

        try Data("damaged".utf8).write(to: world.wipesURL)
        world.folders.state.withLock { $0.refusesToRemove = false }
        world.journal.clear()
        let restarted = AppModel(services: world.services)
        await restarted.start()

        #expect(await eventually { !restarted.wipeNotices.isEmpty && waiting.isEmpty })
        #expect(removals == ["remove folder", "delete support files", "report wipe"])
        #expect(try world.store.load().isEmpty)
    }

    @Test func theEntryAboutAnUnsavedOrderGoesOnceItIsSaved() async throws {
        let model = try await start()
        let id = try #require(model.sessions.first).id
        let obstacle = world.wipesURL.appending(path: "in the way")
        try FileManager.default.createDirectory(at: obstacle, withIntermediateDirectories: true)
        order()
        await refuse()
        #expect(await eventually { model.preservedFiles.contains { $0.id == id } })

        try FileManager.default.removeItem(at: world.wipesURL)
        for _ in 0 ..< 5 where !model.sessions.isEmpty { await world.checkClock.pass { model.sessions.isEmpty } }

        #expect(await eventually { waiting.isEmpty && !model.wipeNotices.isEmpty })
        #expect(!model.preservedFiles.contains { $0.id == id })
    }

    @Test func aPasswordTheExtensionKeptStaysKnownWhenTheFolderIsTurnedOff() async throws {
        world.prepareEngine = { $0.deletesPassword = false }
        let model = try await start()
        let id = try #require(model.sessions.first).id
        order()
        await refuse()
        #expect(await eventually { !waiting.isEmpty && world.wipeClock.pauses.count > 1 })

        world.folders.set(id, enabled: false)
        for _ in 0 ..< 5 where !waiting.isEmpty { await world.wipeClock.pass { waiting.isEmpty } }

        #expect(await eventually { waiting.isEmpty })
        #expect(!world.journal.entries.contains("report wipe"))
    }

    @Test(arguments: [RemovalPrompt.Button.remove, .cancel])
    func anOrderHeardWhileTheUserDecidesWaitsForTheDecision(answer: RemovalPrompt.Button) async throws {
        let model = try await start()
        let session = try #require(model.sessions.first)
        let user = User()
        user.answer = answer
        user.beforeAnswering = {
            order()
            await refuse()
            #expect(await eventually { world.servers.state.withLock { $0.wipeChecks > 1 } })
            try? await Task.sleep(for: .milliseconds(50))
            #expect(removals.isEmpty)
        }

        await AccountRemoval(model: model).remove(session, with: user.actions)

        #expect(await eventually { waiting.isEmpty && model.sessions.isEmpty })
        #expect(removals.first == (answer == .remove ? "remove folder" : "erase folder"))
    }

    @Test func removingASignedOutAccountCarriesOutAnOrderNotHeardYetAndKeepsChanges() async throws {
        let model = try await start()
        let session = try #require(model.sessions.first)
        world.servers.state.withLock { $0.wipeCheckFailure = .unreachable }
        order()
        await refuse()
        #expect(await eventually { session.isSignInRequired })
        world.servers.state.withLock { $0.wipeCheckFailure = nil }
        world.journal.clear()

        _ = try await model.removeAccount(session)

        #expect(await eventually { waiting.isEmpty })
        #expect(removals == ["remove folder", "delete support files", "report wipe"])
    }
}
