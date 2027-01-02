// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

/// macOS can take a request about a folder and never answer it.
@MainActor @Suite("A folder macOS does not answer about", .timeLimit(.minutes(1)))
struct UnansweredFolderTests {
    private let world: AccountWorld
    private let hung = StepGate()

    init() throws {
        world = try AccountWorld()
    }

    private func start() async throws -> (AppModel, AccountSession, AccountSession) {
        _ = try world.existingAccount(userID: "ana", password: "password of ana")
        _ = try world.existingAccount(userID: "bo", password: "password of bo")
        let model = AppModel(services: world.services)
        await model.start()
        let first = try #require(model.sessions.first), second = try #require(model.sessions.last)
        #expect(await eventually { first.isConnected && second.isConnected })
        world.journal.clear()
        return (model, first, second)
    }

    private func neverRemove(_ id: UUID) {
        world.folders.state.withLock { $0.whileRemoving = { [hung] removed in if removed == id { await hung.wait() } } }
    }

    /// A limit that has just been answered can still be waiting, so one pass is not sure to reach the one meant.
    private func passLimit(until done: () -> Bool) async {
        for _ in 0 ..< 5 where !done() { await world.folderClock.pass(unless: done) }
    }

    private func stop(_ model: AppModel) {
        model.sessions.forEach { $0.stop() }
    }

    private let rebuilds = AccountRemoval.Actions(ask: { _ in .rebuild }, openSystemSettings: {}, openFinder: { _ in })
    private let removes = AccountRemoval.Actions(ask: { _ in .remove }, openSystemSettings: {}, openFinder: { _ in })

    @Test(arguments: [FolderChange.rebuild, .removal])
    func itIsSaidAndTheOtherAccountCanStillBeChanged(change: FolderChange) async throws {
        let (model, first, second) = try await start()
        let removal = AccountRemoval(model: model)
        neverRemove(first.id)
        let running = Task {
            if change == .rebuild {
                await removal.rebuild(first, with: rebuilds)
            } else {
                await removal.remove(first, with: removes)
            }
        }
        #expect(await eventually { hung.isReached })

        await passLimit { !model.unfinishedFolders.isEmpty }

        #expect(removal.results.map(\.prompt) == [.notFinished(change)])
        #expect(!removal.isAtWork)
        await removal.remove(second, with: removes)
        #expect(model.sessions.map(\.id) == [first.id])

        hung.open()
        await running.value
        #expect(model.unfinishedFolders.isEmpty)
        #expect(removal.results.isEmpty)
        #expect(model.sessions.map(\.id) == (change == .rebuild ? [first.id] : []))
        stop(model)
    }

    @Test func theStartServesTheOtherAccount() async throws {
        let ana = try world.existingAccount(userID: "ana"), bo = try world.existingAccount(userID: "bo")
        world.folders.state.withLock {
            $0.enabled[ana.id] = nil
            $0.whileAdding = { [hung] in await hung.wait() }
        }
        let model = AppModel(services: world.services)

        let starting = Task { await model.start() }
        #expect(await eventually { hung.isReached && model.sessions.last?.isConnected == true })
        await passLimit { !model.unfinishedFolders.isEmpty }
        await starting.value

        #expect(model.unfinishedFolders[ana.id]?.change == .adding)
        #expect(model.unfinishedFolders[bo.id] == nil)
        hung.open()
        #expect(await eventually { model.unfinishedFolders.isEmpty && model.sessions.first?.isConnected == true })
        stop(model)
    }

    @Test(arguments: [false, true])
    func aWipeDeletesThePasswordWhateverMacOSDoes(keepsChanges: Bool) async throws {
        world.keepsChangesOnWipe = keepsChanges
        let (model, first, second) = try await start()
        neverRemove(first.id)
        world.servers.state.withLock { $0.ordersWipe = ["password of ana"] }

        await world.checkClock.settle()
        world.servers.state.withLock { $0.checkFailure = .unauthorized }
        await world.checkClock.pass { hung.isReached }
        #expect(await eventually { hung.isReached })
        await passLimit { world.passwords.saved[first.id] == nil }

        #expect(await eventually { world.passwords.saved[first.id] == nil && !model.unfinishedFolders.isEmpty })
        #expect(world.journal.entries.contains("delete support files"))
        #expect(world.journal.entries.contains("forget removals") == !keepsChanges)
        #expect(try world.wipes.load().map(\.isWiped) == [false])

        hung.open()
        #expect(await eventually { (try? world.wipes.load().isEmpty) == true })
        // macOS answered after all, so the server hears it, however long it took.
        #expect(world.journal.entries.contains("report wipe"))
        #expect(model.wipeNotices.first?.message?.contains("was not told") == false)
        #expect(model.sessions.map(\.id) == [second.id])
        stop(model)
    }

    @Test func aWipeOrderedMeanwhileIsCarriedOut() async throws {
        let (model, first, _) = try await start()
        neverRemove(first.id)
        let rebuilding = Task { await AccountRemoval(model: model).rebuild(first, with: rebuilds) }
        #expect(await eventually { hung.isReached })
        await passLimit { !model.unfinishedFolders.isEmpty }

        world.servers.state.withLock {
            $0.ordersWipe = ["password of ana"]
            $0.userFailure = .unauthorized
        }
        for _ in 0 ..< 5 where model.sessions.contains(where: { $0 === first }) {
            await world.wipeClock.pass { !model.sessions.contains { $0 === first } }
        }
        await passLimit { world.passwords.saved[first.id] == nil }
        #expect(await eventually { world.passwords.saved[first.id] == nil })

        hung.open()
        await rebuilding.value
        #expect(await eventually { (try? world.wipes.load().isEmpty) == true })
        #expect(!world.journal.entries.contains("add folder"))
        stop(model)
    }

    private func order(_ world: AccountWorld) async {
        await world.checkClock.settle()
        world.servers.state.withLock {
            $0.ordersWipe = ["password of ana"]
            $0.checkFailure = .unauthorized
        }
        await world.checkClock.pass { hung.isReached || !((try? world.wipes.load()) ?? []).isEmpty }
    }

    /// As after a restart: macOS no longer lists the folder, which is still on the disk.
    @Test(arguments: [false, true])
    func aFolderThatIsOnlyGoneFromTheListIsNotWiped(keepsChanges: Bool) async throws {
        world.keepsChangesOnWipe = keepsChanges
        let account = try world.existingAccount(password: "password of ana")
        world.folders.state.withLock {
            $0.enabled = [:]
            $0.refusesToAdd = true
            $0.traces[account.id] = FolderTraces(places: ["/CloudStorage/ana"], isUnanswered: true)
            $0.onDisk = ["/CloudStorage/ana"]
        }
        var wipe = PendingWipe(account: account, keepsChanges: keepsChanges)
        wipe.isRemovalUnanswered = true
        try world.wipes.save([wipe])
        let model = AppModel(services: world.services)

        await model.start()

        #expect(await eventually { model.preservedFiles.contains { $0.message?.contains("/CloudStorage/ana") == true } })
        #expect(!world.journal.entries.contains("report wipe"))
        #expect(model.wipeNotices.isEmpty)
        #expect(try world.wipes.load().map(\.isWiped) == [false])

        world.folders.state.withLock { $0.onDisk = [] }
        for _ in 0 ..< 5 where (try? world.wipes.load().isEmpty) != true {
            await world.wipeClock.pass { (try? world.wipes.load().isEmpty) == true }
        }

        #expect(await eventually { (try? world.wipes.load().isEmpty) == true })
        #expect(!model.wipeNotices.isEmpty)
    }

    @Test func aWipeDoesNotBelieveAListWithoutAnAnswerWhoseFolderNobodyKnows() async throws {
        let account = try world.existingAccount(password: "password of ana")
        world.folders.state.withLock { $0.enabled = [:] }
        var wipe = PendingWipe(account: account, keepsChanges: false)
        wipe.isRemovalUnanswered = true
        try world.wipes.save([wipe])
        let model = AppModel(services: world.services)

        await model.start()

        #expect(await eventually { !model.preservedFiles.isEmpty })
        #expect(!world.journal.entries.contains("report wipe"))
        #expect(try world.wipes.load().map(\.isWiped) == [false])
        stop(model)
    }

    @Test func anErasingWipeIsNotDoneWhileMacOSCanHaveKeptFilesElsewhere() async throws {
        let account = try world.existingAccount(password: "password of ana")
        world.folders.state.withLock {
            $0.enabled = [:]
            $0.traces[account.id] = FolderTraces(places: ["/CloudStorage/ana"], isUnanswered: true, mayKeepFiles: true)
        }
        try world.wipes.save([PendingWipe(account: account, keepsChanges: false)])
        let model = AppModel(services: world.services)

        await model.start()

        #expect(await eventually { model.preservedFiles.contains { $0.message?.contains("another folder") == true } })
        #expect(!world.journal.entries.contains("report wipe"))
        #expect(try world.wipes.load().map(\.isWiped) == [false])
        stop(model)
    }

    /// The rebuild keeps files, and macOS answers only after the wipe was ordered.
    @Test(arguments: [false, true])
    func aWipeTakesWhatALateRebuildSetAside(keepsChanges: Bool) async throws {
        world.keepsChangesOnWipe = keepsChanges
        let (model, first, _) = try await start()
        let kept = world.directory.appending(path: "Preserved")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        world.folders.state.withLock { $0.preserved = kept }
        neverRemove(first.id)
        let rebuilding = Task { await AccountRemoval(model: model).rebuild(first, with: rebuilds) }
        #expect(await eventually { hung.isReached })
        await passLimit { !model.unfinishedFolders.isEmpty }
        world.servers.state.withLock {
            $0.ordersWipe = ["password of ana"]
            $0.userFailure = .unauthorized
        }
        for _ in 0 ..< 5 where model.sessions.contains(where: { $0 === first }) {
            await world.wipeClock.pass { !model.sessions.contains { $0 === first } }
        }
        #expect(await eventually { world.passwords.saved[first.id] == nil })
        // No second removal beside the first.
        #expect(!world.journal.entries.contains("erase folder") && !world.journal.entries.contains("remove folder"))

        hung.open()
        await rebuilding.value

        #expect(await eventually { (try? world.wipes.load().isEmpty) == true })
        #expect(FileManager.default.fileExists(atPath: kept.path) == keepsChanges)
        #expect(model.preservedFiles.contains { $0.location == kept } == keepsChanges)
        stop(model)
    }

    @Test func workOfTheAppIsNotTimedAsAWaitForMacOS() async throws {
        let (model, first, _) = try await start()
        world.folders.state.withLock { $0.whileReadingItems = { [hung] in await hung.wait() } }
        let rebuilding = Task { await AccountRemoval(model: model).rebuild(first, with: rebuilds) }
        #expect(await eventually { hung.isReached })
        await world.folderClock.settle()

        #expect(!world.folderClock.isWaitedFor)
        #expect(model.unfinishedFolders.isEmpty)
        hung.open()
        await rebuilding.value
        stop(model)
    }

    @Test func anAccountWhoseFolderIsNotAddedInTimeStays() async throws {
        world.folders.state.withLock { $0.whileAdding = { [hung] in await hung.wait() } }
        let model = AppModel(services: world.services)
        await model.start()
        let result = LoginResult(server: URL(string: "https://cloud.example.com")!, loginName: "ana", appPassword: "new")
        let adding = Task { try await model.addAccount(from: result) }
        #expect(await eventually { hung.isReached })

        await passLimit { !model.unfinishedFolders.isEmpty }
        let session = try await adding.value

        #expect(try world.store.load().map(\.id) == [session.id])
        #expect(world.passwords.saved == [session.id: "new"])
        #expect(world.servers.revoked.isEmpty)
        #expect(model.unfinishedFolders[session.id]?.change == .adding)
        hung.open()
        #expect(await eventually { model.unfinishedFolders.isEmpty })
        stop(model)
    }

    @Test func aStartWhoseFoldersAreNotListedInTimeSaysSo() async throws {
        _ = try world.existingAccount()
        world.folders.state.withLock { $0.beforeListing = { [hung] in await hung.wait() } }
        let model = AppModel(services: world.services)
        let starting = Task { await model.start() }
        #expect(await eventually { hung.isReached })

        await passLimit { model.startupProblem != nil }
        await starting.value

        #expect(model.startupProblem?.hasPrefix("macOS did not list") == true)
        hung.open()
    }

    @Test func theWindowHasItsEntriesInTheOrderTheyCame() async throws {
        let model = AppModel(services: world.services)
        let removal = AccountRemoval(model: model)
        removal.tell(.rebuildFailed("First", preserved: nil), account: "ana", location: nil)
        model.note("Second", accountName: "bo", server: "cloud.example.com", isWipeOrder: true)

        #expect(removal.results.map(\.prompt.message) == ["First", "Second"])
    }

    @Test func aListingBeforeARemovalThatIsNotAnsweredIsSaid() async throws {
        let (model, first, _) = try await start()
        world.folders.state.withLock { $0.whileFinding = { [hung] in await hung.wait() } }
        let rebuilding = Task { await AccountRemoval(model: model).rebuild(first, with: rebuilds) }
        #expect(await eventually { hung.isReached })

        await passLimit { !model.unfinishedFolders.isEmpty }

        #expect(model.unfinishedFolders[first.id]?.change == .rebuild)
        hung.open()
        await rebuilding.value
        stop(model)
    }

    /// What is going on with the account when the order comes.
    enum Before: CaseIterable {
        case nothing, rebuiltEarlier, removalFinding, removalHangs, rebuildFinding, rebuildHangsRemoving, rebuildHangsAdding,
             addingFolder
    }

    enum Then: CaseIterable {
        case noAnswer, lateAnswer, errorAnswer
        /// A restart after the order, once and twice.
        case restart, restartTwice
        /// A restart first, and the order to the app that runs then.
        case restartThenOrder
    }

    @Test(arguments: Before.allCases, Then.allCases)
    func anAccountIsCalledErasedOnlyOnceNothingOfItIsLeft(before: Before, then: Then) async throws {
        for keepsChanges in [false, true] {
            try await check(before, then, keepsChanges: keepsChanges)
        }
    }

    private func check(_ before: Before, _ then: Then, keepsChanges: Bool) async throws {
        let world = try AccountWorld(), hung = StepGate()
        world.keepsChangesOnWipe = keepsChanges
        let account = try world.existingAccount(userID: "ana", password: "password of ana")
        if before == .addingFolder {
            world.folders.state.withLock {
                $0.enabled[account.id] = nil
                $0.whileAdding = { await hung.wait() }
            }
        }
        var model = AppModel(services: world.services)
        let first = model
        let starting = Task { await first.start() }
        #expect(await eventually { model.sessions.first.map { $0.isConnected || before == .addingFolder } == true })
        let session = try #require(model.sessions.first)
        let kept = world.directory.appending(path: "Preserved")
        var isSetAside = ![.nothing, .addingFolder].contains(before)
        if isSetAside {
            try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
            world.folders.state.withLock { $0.preserved = kept }
        }
        let removal = AccountRemoval(model: model)
        var change: Task<Void, Never>?
        switch before {
            case .nothing:
                break
            case .addingFolder:
                change = starting
            case .rebuiltEarlier:
                await removal.rebuild(session, with: rebuilds)
            case .removalFinding, .removalHangs, .rebuildFinding, .rebuildHangsRemoving:
                world.folders.state.withLock {
                    if before == .removalFinding || before == .rebuildFinding {
                        $0.whileFinding = { await hung.wait() }
                    } else {
                        $0.whileRemoving = { _ in await hung.wait() }
                    }
                }
                let removes = before == .removalFinding || before == .removalHangs
                change = Task {
                    if removes {
                        await removal.remove(session, with: self.removes)
                    } else {
                        await removal.rebuild(session, with: rebuilds)
                    }
                }
            case .rebuildHangsAdding:
                world.folders.state.withLock { $0.whileAdding = { await hung.wait() } }
                change = Task { await removal.rebuild(session, with: rebuilds) }
        }
        let isHung = change != nil
        if isHung {
            #expect(await eventually { hung.isReached })
            for _ in 0 ..< 5 where model.unfinishedFolders.isEmpty {
                await world.folderClock.pass { !model.unfinishedFolders.isEmpty }
            }
        }

        let restart = { () async -> AppModel in
            model.sessions.forEach { $0.stop() }
            let removalWasAsked = before == .removalHangs || before == .rebuildHangsRemoving
            world.folders.state.withLock {
                $0.whileFinding = nil
                $0.whileRemoving = nil
                $0.whileAdding = nil
                if isHung, removalWasAsked { $0.enabled[account.id] = nil }
            }
            let next = AppModel(services: world.services)
            await next.start()
            return next
        }
        if then == .restartThenOrder { model = await restart() }

        world.servers.state.withLock {
            $0.ordersWipe = ["password of ana"]
            $0.checkFailure = .unauthorized
            $0.userFailure = .unauthorized
        }
        // A session is asked on one clock or the other, as far as it got.
        for _ in 0 ..< 10 where !model.sessions.isEmpty {
            _ = await eventually { world.checkClock.isWaitedFor || world.wipeClock.isWaitedFor }
            for clock in [world.checkClock, world.wipeClock] where clock.isWaitedFor {
                await clock.pass { model.sessions.isEmpty }
            }
        }
        #expect(await eventually { world.passwords.saved[account.id] == nil })

        // macOS set nothing aside if it was never asked to remove, or says that it did not.
        let isNeverAsked = before == .removalFinding || before == .rebuildFinding
        let refused = then == .errorAnswer && [.removalHangs, .rebuildHangsRemoving].contains(before)
        let lost = isNeverAsked && then != .lateAnswer && then != .noAnswer
        if refused || lost {
            try FileManager.default.removeItem(at: kept)
            world.folders.state.withLock { $0.preserved = nil }
            isSetAside = false
        }
        switch then {
            case .noAnswer, .restartThenOrder:
                break
            case .lateAnswer:
                hung.open()
                await change?.value
            case .errorAnswer:
                world.folders.state.withLock {
                    $0.failsRemoval = before != .rebuildHangsAdding && before != .addingFolder
                    $0.refusesToAdd = before == .rebuildHangsAdding || before == .addingFolder
                }
                hung.open()
                await change?.value
                world.folders.state.withLock { $0.failsRemoval = false }
            case .restart:
                model = await restart()
            case .restartTwice:
                model = await restart()
                model = await restart()
        }

        let isRestarted = [Then.restart, .restartTwice, .restartThenOrder].contains(then)
        // After a restart nobody learns where macOS put what an unanswered removal kept.
        let isUnknown = !keepsChanges && isRestarted && [.removalHangs, .rebuildHangsRemoving].contains(before)
        let isWaiting = isHung && then == .noAnswer
        let isDone = !isWaiting && !isUnknown
        let isOver = { (try? world.wipes.load().isEmpty) == true }
        if isDone {
            for _ in 0 ..< 5 where !isOver() { await world.wipeClock.pass(unless: isOver) }
            #expect(await eventually(isOver))
        } else if isUnknown {
            #expect(await eventually { model.preservedFiles.contains { $0.message?.contains("not done yet") == true } })
        }

        #expect(isOver() == isDone)
        let saysErased = model.preservedFiles.contains { $0.message?.contains("were erased") == true }
        if !isDone {
            #expect(!saysErased && !world.journal.entries.contains("report wipe"))
        }
        if isSetAside, saysErased || (!keepsChanges && world.journal.entries.contains("report wipe")) {
            #expect(!FileManager.default.fileExists(atPath: kept.path))
        }
        if isSetAside, keepsChanges {
            #expect(FileManager.default.fileExists(atPath: kept.path))
        }

        hung.open()
        await change?.value
        model.sessions.forEach { $0.stop() }
    }

    /// The order comes while the app itself reads the folder: it waits for the rebuild and takes what it set aside.
    @Test(arguments: [false, true])
    func anOrderWhileTheAppCopiesWaitsForTheRebuild(keepsChanges: Bool) async throws {
        world.keepsChangesOnWipe = keepsChanges
        let (model, first, _) = try await start()
        let kept = world.directory.appending(path: "Preserved")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        world.folders.state.withLock {
            $0.preserved = kept
            $0.whileReadingItems = { [hung] in await hung.wait() }
        }
        let rebuilding = Task { await AccountRemoval(model: model).rebuild(first, with: rebuilds) }
        #expect(await eventually { hung.isReached })
        world.servers.state.withLock { $0.ordersWipe = ["password of ana"] }
        #expect(try world.wipes.load().isEmpty)

        hung.open()
        await rebuilding.value
        await order(world)

        let isOver = { (try? world.wipes.load().isEmpty) == true && world.journal.entries.contains("report wipe") }
        for _ in 0 ..< 5 where !isOver() { await world.wipeClock.pass(unless: isOver) }
        #expect(await eventually(isOver))
        #expect(FileManager.default.fileExists(atPath: kept.path) == keepsChanges)
        stop(model)
    }

    /// The app ends while the wipe itself waits for macOS to remove the folder.
    @Test(arguments: [false, true])
    func aRestartWhileTheWipeWaitsLosesNothing(keepsChanges: Bool) async throws {
        world.keepsChangesOnWipe = keepsChanges
        let (model, first, _) = try await start()
        neverRemove(first.id)
        await order(world)
        await passLimit { world.passwords.saved[first.id] == nil }
        #expect(await eventually { world.passwords.saved[first.id] == nil })
        #expect(try world.wipes.load().map(\.isWiped) == [false])
        stop(model)
        world.folders.state.withLock { $0.whileRemoving = nil }

        let next = AppModel(services: world.services)
        await next.start()

        #expect(await eventually { (try? world.wipes.load().isEmpty) == true })
        stop(next)
        hung.open()
    }
}
