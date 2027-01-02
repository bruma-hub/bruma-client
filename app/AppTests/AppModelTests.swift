// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import NextcloudFileProviderXPC
import Synchronization
import Testing

@MainActor @Suite("Accounts", .timeLimit(.minutes(1)))
struct AppModelTests {
    private let world: AccountWorld
    private let model: AppModel
    private let result = LoginResult(
        server: URL(string: "https://cloud.example.com")!, loginName: "ana@example.com", appPassword: "new"
    )

    init() throws {
        world = try AccountWorld()
        model = AppModel(services: world.services)
    }

    private func stopAll() { model.sessions.forEach { $0.stop() } }

    /// Starts with one connected account.
    private func startWithAccount() async throws -> AccountSession {
        _ = try world.existingAccount()
        await model.start()
        let session = try #require(model.sessions.first)
        #expect(await eventually { session.isConnected && world.clock.isWaitedFor })
        world.journal.clear()
        return session
    }

    private func expectNothingAdded() throws {
        #expect(model.sessions.isEmpty)
        #expect(try world.store.load().isEmpty)
        #expect(world.passwords.saved.isEmpty)
        #expect(world.folders.ids.isEmpty)
        #expect(world.servers.revoked == ["new"])
    }

    // MARK: - Deletion warning

    @Test func tellsTheEngineTheSavedWarningBeforeTheAccount() async throws {
        world.warning.value = .above10
        _ = try world.existingAccount()
        // Made now, as a launch reads the warning which was saved before it.
        let model = AppModel(services: world.services)
        await model.start()
        let session = try #require(model.sessions.first)
        #expect(await eventually { session.isConnected })

        #expect(model.deletionWarning == .above10)
        #expect(world.engine(of: session.id)?.warningsBeforeConfiguring == [.above10])
        session.stop()
    }

    @Test func aChangedWarningIsSavedAndSentToEveryAccount() async throws {
        _ = try world.existingAccount()
        _ = try world.existingAccount(userID: "ben")
        await model.start()
        #expect(await eventually { model.sessions.count == 2 && model.sessions.allSatisfy(\.isConnected) })

        model.deletionWarning = .never

        #expect(world.warning.value == .never)
        #expect(model.sessions.map { world.engine(of: $0.id)?.warnings.last } == [.never, .never])
        stopAll()
    }

    // MARK: - Ignored patterns

    @Test func addingAndRemovingSendsTheWholeListToEveryAccount() async throws {
        _ = try world.existingAccount()
        _ = try world.existingAccount(userID: "ben")
        await model.start()
        #expect(await eventually { model.sessions.count == 2 && model.sessions.allSatisfy(\.isConnected) })
        func lastLists() -> [[String]?] { model.sessions.map { world.engine(of: $0.id)?.ignoreLists.last } }

        #expect(model.addIgnoredPattern("*.log") == nil)
        #expect(lastLists() == [["*.tmp", "*.log", "#own:*.log"], ["*.tmp", "*.log", "#own:*.log"]])
        #expect(world.addedPatterns == ["*.log"])

        model.removeIgnoredPattern("*.log")
        #expect(lastLists() == [["*.tmp"], ["*.tmp"]])
        #expect(world.addedPatterns.isEmpty)
        stopAll()
    }

    @Test func aRefusedPatternIsNeitherSavedNorSent() async throws {
        let session = try await startWithAccount()
        let sent = world.engine(of: session.id)?.ignoreLists

        #expect(model.addIgnoredPattern("*") == .matchesEverything)

        #expect(world.addedPatterns.isEmpty)
        #expect(model.ignoredPatterns.all == ["*.tmp"])
        #expect(world.engine(of: session.id)?.ignoreLists == sent)
        stopAll()
    }

    @Test func aNewConnectionGetsTheAdditionsOfAnEarlierRun() async throws {
        world.addedPatterns = ["*.log"]
        _ = try world.existingAccount()
        // Made now, as a launch reads what was saved before it.
        let model = AppModel(services: world.services)
        await model.start()
        let session = try #require(model.sessions.first)
        #expect(await eventually { session.isConnected })

        #expect(model.ignoredPatterns.added == ["*.log"])
        #expect(world.engine(of: session.id)?.ignoreLists.first == ["*.tmp", "*.log", "#own:*.log"])
        session.stop()
    }

    // MARK: - Adding

    @Test func addsAnAccountInOrder() async throws {
        await model.start()
        let session = try await model.addAccount(from: result)

        #expect(await eventually { session.isConnected })
        #expect(world.journal.entries == ["save password", "add folder", "configure"])
        #expect(try world.store.load() == [session.account])
        #expect(session.account.userID == "ana")
        #expect(session.account.loginName == "ana@example.com")
        #expect(session.account.displayName == "Ana")
        #expect(world.passwords.saved == [session.id: "new"])
        #expect(world.folders.state.withLock { $0.names } == [session.id: "cloud.example.com (ana)"])
        #expect(world.servers.revoked.isEmpty)
        #expect(model.sessions.map(\.id) == [session.id])
        stopAll()
    }

    @Test func refusesAUserWhoIsAlreadyPresent() async throws {
        let session = try await startWithAccount()

        await #expect(throws: AccountError.alreadyAdded) { try await model.addAccount(from: result) }

        #expect(world.servers.revoked == ["new"])
        #expect(world.passwords.saved == [session.id: "secret"])
        #expect(model.sessions.count == 1)
        #expect(session.isConnected)
        stopAll()
    }

    @Test func addingTheSameUserTwiceAtOnceKeepsOne() async throws {
        await model.start()
        async let first = try? model.addAccount(from: result)
        async let second = try? model.addAccount(from: result)
        let added = await [first, second].compactMap { $0 }

        #expect(added.count == 1)
        #expect(try world.store.load().count == 1)
        #expect(world.folders.ids.count == 1)
        #expect(world.passwords.saved.count == 1)
        stopAll()
    }

    @Test func undoesNothingButTheLoginWhenTheUserCannotBeRead() async throws {
        await model.start()
        world.servers.state.withLock { $0.failure = .unavailable }
        await #expect(throws: ServerError.unavailable) { try await model.addAccount(from: result) }
        try expectNothingAdded()
        #expect(world.journal.entries == ["revoke password"])
    }

    @Test func undoesAFailedPasswordSave() async throws {
        await model.start()
        world.passwords.state.withLock { $0.refusesToSave = true }
        await #expect(throws: Refused.self) { try await model.addAccount(from: result) }
        try expectNothingAdded()
    }

    @Test func undoesAFailedAccountSave() async throws {
        await model.start()
        try world.setListWritable(false)
        await #expect(throws: CocoaError.self) { try await model.addAccount(from: result) }
        try expectNothingAdded()
    }

    @Test func undoesAFailedFolder() async throws {
        await model.start()
        world.folders.state.withLock { $0.refusesToAdd = true }
        await #expect(throws: Refused.self) { try await model.addAccount(from: result) }
        try expectNothingAdded()
    }

    @Test func aFailedAddKeepsTheOtherAccounts() async throws {
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.user = ServerUser(id: "bea", displayName: "Bea") }
        world.folders.state.withLock { $0.refusesToAdd = true }
        await #expect(throws: Refused.self) { try await model.addAccount(from: result) }
        #expect(try world.store.load() == [session.account])
        #expect(world.passwords.saved == [session.id: "secret"])
        stopAll()
    }

    @Test func aCancelledAddIsNoErrorAndStillRevokesThePassword() async throws {
        await model.start()
        let adding = Task { try await model.addAccount(from: result) }
        adding.cancel()
        await #expect(throws: CancellationError.self) { try await adding.value }
        try expectNothingAdded()
    }

    @Test func aCancelDuringEachStepUndoesTheAdd() async throws {
        await model.start()
        let steps: [(StepGate) -> Void] = [
            { gate in world.servers.state.withLock { $0.whileReading = nil; $0.afterReading = { await gate.wait() } } },
            { gate in
                world.servers.state.withLock { $0.afterReading = nil }
                world.folders.state.withLock { $0.whileAdding = { await gate.wait() } }
            },
        ]
        for prepare in steps {
            let gate = StepGate()
            prepare(gate)
            let adding = Task { try await model.addAccount(from: result) }
            #expect(await eventually { gate.isReached })
            adding.cancel()
            gate.open()
            await #expect(throws: CancellationError.self) { try await adding.value }
            try expectNothingAdded()
            world.servers.state.withLock { $0.revoked = [] }
        }
    }

    @Test func aFolderThatFailedIsNotAddedAtTheNextLaunch() async throws {
        await model.start()
        let gate = StepGate()
        world.folders.state.withLock {
            $0.refusesToAdd = true
            $0.whileAdding = { await gate.wait() }
        }
        let adding = Task { try await model.addAccount(from: result) }
        #expect(await eventually { gate.isReached })
        try world.setListWritable(false)
        gate.open()
        await #expect(throws: Refused.self) { try await adding.value }
        #expect(try world.store.load().count == 1)

        try world.setListWritable(true)
        world.folders.state.withLock { $0.refusesToAdd = false }
        let next = AppModel(services: world.services)
        await next.start()
        #expect(next.sessions.isEmpty)
        #expect(world.folders.ids.isEmpty)
        #expect(try world.store.load().isEmpty)
    }

    @Test func aPasswordThatCannotBeDeletedDoesNotBringAFailedAddBack() async throws {
        await model.start()
        world.folders.state.withLock { $0.refusesToAdd = true }
        world.passwords.state.withLock { $0.refusesToDelete = true }
        await #expect(throws: Refused.self) { try await model.addAccount(from: result) }
        #expect(world.servers.revoked == ["new"])

        world.folders.state.withLock { $0.refusesToAdd = false }
        let next = AppModel(services: world.services)
        await next.start()
        #expect(next.sessions.isEmpty)
        #expect(world.folders.ids.isEmpty)
    }

    @Test func anAddDuringTheLaunchWaitsForIt() async throws {
        let gate = StepGate()
        world.folders.state.withLock { $0.beforeListing = { await gate.wait() } }
        let launch = Task { await model.start() }
        #expect(await eventually { gate.isReached })
        let adding = Task { try await model.addAccount(from: result) }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        await launch.value
        let session = try await adding.value
        #expect(model.sessions.map(\.id) == [session.id])
        #expect(world.servers.revoked.isEmpty)
        stopAll()
    }

    // MARK: - Starting

    @Test func startsTheSavedAccounts() async throws {
        let accounts = [try world.existingAccount(), try world.existingAccount(userID: "bea")]
        await model.start()

        #expect(model.startupProblem == nil)
        #expect(model.sessions.map(\.account) == accounts)
        #expect(await eventually { model.sessions.allSatisfy(\.isConnected) })
        #expect(!world.journal.entries.contains { $0.hasSuffix("folder") })
        stopAll()
    }

    @Test func oneAccountWithoutAnswerDoesNotHoldUpAnother() async throws {
        let silent = try world.existingAccount()
        let other = try world.existingAccount(userID: "bea")
        world.prepareEngine = { [weak world] in if world?.engine(of: silent.id) == nil { $0.setup = .never } }
        await model.start()
        #expect(await eventually { model.sessions.filter(\.isConnected).count == 1 })
        #expect(model.sessions.map(\.id) == [silent.id, other.id])
        stopAll()
    }

    @Test func anUnreadableListChangesNoFolder() async throws {
        let account = try world.existingAccount()
        let contents = Data("{ not json".utf8)
        try contents.write(to: world.fileURL)

        await model.start()

        #expect(model.startupProblem != nil)
        #expect(model.sessions.isEmpty)
        #expect(world.folders.ids == [account.id])
        #expect(world.journal.entries.isEmpty)

        await #expect(throws: AccountError.accountsNotLoaded) { try await model.addAccount(from: result) }
        #expect(try Data(contentsOf: world.fileURL) == contents)
        #expect(world.folders.ids == [account.id])
    }

    @Test func aMissingListWithFoldersChangesNoFolder() async throws {
        let account = try world.existingAccount()
        try FileManager.default.removeItem(at: world.fileURL)
        await model.start()
        #expect(model.startupProblem != nil)
        #expect(world.folders.ids == [account.id])
        #expect(world.journal.entries.isEmpty)
        #expect(!world.store.fileExists)
    }

    @Test func aMissingListWithoutFoldersIsAFirstLaunch() async throws {
        await model.start()
        #expect(model.startupProblem == nil)
        #expect(model.sessions.isEmpty)
    }

    @Test func foldersThatCannotBeListedAreAProblem() async throws {
        _ = try world.existingAccount()
        world.folders.state.withLock { $0.refusesToList = true }
        await model.start()
        #expect(model.startupProblem != nil)
        #expect(world.journal.entries.isEmpty)
    }

    @Test func filesKeptFromARemovedAccountNeedAttention() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock { $0.preserved = URL(filePath: "/preserved") }

        _ = try await model.removeAccount(session)
        #expect(model.state == .needsAttention)

        try model.dismissPreservedFiles(try #require(model.preservedFiles.first).id)
        #expect(model.state == .noAccount)
    }

    @Test func asksForTheFoldersAgainUntilMacOSListsThem() async throws {
        _ = try world.existingAccount()
        world.folders.state.withLock { $0.refusesToList = true }
        await model.start()
        #expect(model.startupProblem != nil)
        #expect(!model.isLoaded)

        await world.clock.pass()
        #expect(model.sessions.isEmpty)
        world.folders.state.withLock { $0.refusesToList = false }
        await world.clock.pass()

        #expect(await eventually { model.isLoaded && model.sessions.count == 1 })
        #expect(model.startupProblem == nil)
        stopAll()
    }

    @Test func addsMissingFoldersAndRemovesThoseWithoutAccount() async throws {
        let account = try world.existingAccount()
        let orphan = UUID()
        let preserved = URL(filePath: "/preserved")
        world.folders.state.withLock {
            $0.enabled = [orphan: true]
            $0.preserved = preserved
        }
        await model.start()
        #expect(world.folders.ids == [account.id])
        #expect(model.preservedFiles.map(\.location) == [preserved])
        #expect(model.preservedFiles.first?.server == nil)
        #expect(await eventually { model.sessions.first?.isConnected == true })
        stopAll()
    }

    @Test func aFolderThatCannotBeAddedKeepsItsAccount() async throws {
        let account = try world.existingAccount()
        world.folders.state.withLock {
            $0.enabled = [:]
            $0.refusesToAdd = true
        }
        await model.start()
        #expect(model.sessions.map(\.id) == [account.id])
        #expect(try world.store.load() == [account])
        stopAll()
    }

    @Test func followsFoldersThatAreTurnedOnAndOff() async throws {
        let session = try await startWithAccount()
        world.folders.set(session.id, enabled: false)
        #expect(await eventually { !session.isFolderEnabled && !session.isConnected })
        world.folders.set(session.id, enabled: true)
        #expect(await eventually { session.isFolderEnabled })
        stopAll()
    }

    // MARK: - Removing

    @Test func removesAnAccountInOrder() async throws {
        let session = try await startWithAccount()
        let preserved = URL(filePath: "/preserved")
        world.folders.state.withLock { $0.preserved = preserved }

        #expect(try await model.removeAccount(session) == preserved)

        #expect(world.journal.entries == [
            "delete engine password", "remove folder", "delete support files", "revoke password", "delete password",
        ])
        #expect(world.servers.revoked == ["secret"])
        #expect(model.sessions.isEmpty)
        #expect(try world.store.load().isEmpty)
        #expect(world.store.fileExists)
        #expect(world.passwords.saved.isEmpty)
    }

    @Test func aFolderThatCannotBeRemovedKeepsTheAccountAndConfiguresItAgain() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock { $0.refusesToRemove = true }

        await #expect(throws: Refused.self) { try await model.removeAccount(session) }

        #expect(await eventually { session.isConnected })
        #expect(world.journal.entries == ["delete engine password", "remove folder", "configure"])
        #expect(model.sessions.map(\.id) == [session.id])
        #expect(try world.store.load() == [session.account])
        #expect(world.passwords.saved == [session.id: "secret"])
        #expect(world.servers.revoked.isEmpty)

        world.folders.state.withLock { $0.refusesToRemove = false }
        _ = try await model.removeAccount(session)
        #expect(model.sessions.isEmpty)
    }

    @Test(arguments: [false, true])
    func anEngineThatCannotDeleteItsPasswordDoesNotPreventRemoval(isReachable: Bool) async throws {
        let session = try await startWithAccount()
        let engine = try #require(world.engine(of: session.id))
        engine.isReachable = isReachable
        engine.deletesPassword = false
        if !isReachable { engine.invalidate() }
        world.folders.state.withLock { $0.preserved = URL(filePath: "/preserved") }

        #expect(try await model.removeAccount(session) == URL(filePath: "/preserved"))
        #expect(world.servers.revoked == ["secret"])
        #expect(model.sessions.isEmpty)
    }

    @Test func connectsOnceMoreToDeleteTheEnginePassword() async throws {
        let session = try await startWithAccount()
        try #require(world.engine(of: session.id)).invalidate()
        _ = try await model.removeAccount(session)
        #expect(world.journal.entries.first == "delete engine password")
    }

    @Test func removesAnAccountWhoseFolderIsOff() async throws {
        let session = try await startWithAccount()
        world.folders.set(session.id, enabled: false)
        #expect(await eventually { !session.isConnected })
        _ = try await model.removeAccount(session)
        #expect(world.folders.ids.isEmpty)
        #expect(model.sessions.isEmpty)
    }

    @Test func failuresAfterTheFolderIsGoneDoNotStopTheRemoval() async throws {
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.revocationFailure = .unreachable }
        world.passwords.state.withLock { $0.refusesToDelete = true }
        _ = try await model.removeAccount(session)
        #expect(model.sessions.isEmpty)
        #expect(try world.store.load().isEmpty)
        #expect(world.journal.entries == ["delete engine password", "remove folder", "delete support files", "revoke password"])
    }

    @Test(arguments: [ServerError.unreachable, .unavailable, .unexpectedResponse(429), .throttled(retryAfter: nil)])
    func aPasswordThatCouldNotBeRevokedIsRevokedLater(failure: ServerError) async throws {
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.revocationFailure = failure }
        _ = try await model.removeAccount(session)
        #expect(world.passwords.saved == [session.id: "secret"])

        await world.clock.pass()
        #expect(world.passwords.saved == [session.id: "secret"])

        world.servers.state.withLock { $0.revocationFailure = nil }
        await world.clock.pass { world.passwords.saved.isEmpty }
        #expect(await eventually { world.passwords.saved.isEmpty })
        #expect(world.servers.revoked == ["secret"])
        // The list is saved after the password is gone.
        #expect(await eventually { (try? world.accountsToRevoke.load().isEmpty) == true })
        try await Task.sleep(for: .milliseconds(50))
        #expect(!world.clock.isWaitedFor)
    }

    @Test func aPasswordTheServerRefusesNeedsNoRevocation() async throws {
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.revocationFailure = .unauthorized }
        _ = try await model.removeAccount(session)
        #expect(world.passwords.saved.isEmpty)
        #expect(try world.accountsToRevoke.load().isEmpty)
        #expect(!world.clock.isWaitedFor)
    }

    /// - Parameter isRemovalSaved: Otherwise the list of accounts still has it.
    @Test(arguments: [false, true])
    func aPasswordIsRevokedAfterARestart(isRemovalSaved: Bool) async throws {
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.revocationFailure = .throttled(retryAfter: nil) }
        _ = try await model.removeAccount(session)
        if !isRemovalSaved { try world.store.save([session.account]) }
        let list = try String(contentsOf: world.directory.appending(path: "AccountsToRevoke.json"), encoding: .utf8)
        #expect(!list.contains("secret"))

        world.servers.state.withLock { $0.revocationFailure = nil }
        let next = AppModel(services: world.services)
        await next.start()

        #expect(await eventually { world.passwords.saved.isEmpty })
        #expect(world.servers.revoked == ["secret"])
        #expect(next.sessions.isEmpty)
        #expect(world.folders.ids.isEmpty)
        // The list is saved after the password is gone.
        #expect(await eventually { (try? world.accountsToRevoke.load().isEmpty) == true })
    }

    @Test func anUnreadableListOfPasswordsToRevokeIsNeverReplaced() async throws {
        let fileURL = world.directory.appending(path: "AccountsToRevoke.json")
        let damaged = Data("{ not json".utf8)
        try damaged.write(to: fileURL)
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.revocationFailure = .unreachable }

        await #expect(throws: AccountError.passwordNotRevoked(server: "cloud.example.com")) { try await model.removeAccount(session) }

        #expect(model.sessions.isEmpty)
        #expect(try Data(contentsOf: fileURL) == damaged)
        #expect(world.passwords.saved == [session.id: "secret"])

        // The file can be read again, with an account removed in an earlier run.
        let earlier = Account(server: result.server, loginName: "bea", userID: "bea", displayName: "Bea")
        world.passwords.state.withLock { $0.saved[earlier.id] = "earlier" }
        try world.accountsToRevoke.save([earlier])
        await world.clock.pass()
        #expect(try Set(world.accountsToRevoke.load().map(\.id)) == [earlier.id, session.id])
        world.servers.state.withLock { $0.revocationFailure = nil }
        await world.clock.pass { world.passwords.saved.isEmpty }

        #expect(await eventually { world.passwords.saved.isEmpty })
        #expect(Set(world.servers.revoked) == ["earlier", "secret"])
        // The list is saved after the password is gone.
        #expect(await eventually { (try? world.accountsToRevoke.load().isEmpty) == true })
    }

    @Test func aPasswordThatStaysValidIsListedUntilDismissed() async throws {
        try Data("{ not json".utf8).write(to: world.directory.appending(path: "AccountsToRevoke.json"))
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.revocationFailure = .unreachable }
        await #expect(throws: AccountError.self) { try await model.removeAccount(session) }

        let next = AppModel(services: world.services)
        await next.start()
        let warning = try #require(next.preservedFiles.first)
        #expect(warning.message?.contains("Revoke it in the security settings on cloud.example.com.") == true)
        try next.dismissPreservedFiles(warning.id)
        #expect(next.preservedFiles.isEmpty)
    }

    @Test func aRevokedPasswordNeedsNoList() async throws {
        let fileURL = world.directory.appending(path: "AccountsToRevoke.json")
        let damaged = Data("{ not json".utf8)
        try damaged.write(to: fileURL)
        let session = try await startWithAccount()

        _ = try await model.removeAccount(session)

        #expect(world.servers.revoked == ["secret"])
        #expect(world.passwords.saved.isEmpty)
        #expect(try Data(contentsOf: fileURL) == damaged)
    }

    /// Adding the same user again uses another password.
    @Test func aNewAccountKeepsItsPasswordWhileAnOldOneIsRevoked() async throws {
        let session = try await startWithAccount()
        world.servers.state.withLock { $0.revocationFailure = .unreachable }
        _ = try await model.removeAccount(session)
        let added = try await model.addAccount(from: result)
        #expect(world.passwords.saved == [session.id: "secret", added.id: "new"])

        world.servers.state.withLock { $0.revocationFailure = nil }
        await world.clock.pass()
        #expect(await eventually { world.passwords.saved == [added.id: "new"] })
        #expect(world.servers.revoked == ["secret"])
        stopAll()
    }

    @Test func aRemovalThatCannotBeSavedReportsWhereTheFilesAre() async throws {
        let session = try await startWithAccount()
        let preserved = URL(filePath: "/preserved")
        world.folders.state.withLock { $0.preserved = preserved }
        try world.setListWritable(false)

        await #expect(throws: AccountError.removalNotSaved(preservedFiles: preserved)) {
            try await model.removeAccount(session)
        }
        #expect(model.sessions.isEmpty)

        try world.setListWritable(true)
        let next = AppModel(services: world.services)
        await next.start()
        #expect(next.sessions.isEmpty)
        #expect(world.folders.ids.isEmpty)
        #expect(try world.store.load().isEmpty)
    }

    /// - Parameter isListSaved: Otherwise the error is about something else, and only the record names the items.
    @Test(arguments: [true, false])
    func itemsLostWithTheFolderAreReported(isListSaved: Bool) async throws {
        let session = try await startWithAccount()
        let preserved = URL(filePath: "/preserved")
        world.folders.state.withLock {
            $0.preserved = preserved
            $0.lostItems = ["Run.app/Contents/link"]
        }
        // Only the list of accounts is in this folder.
        world.preservedURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: world.preservedURL) }
        let model = AppModel(services: world.services)
        await model.start()
        try world.setListWritable(isListSaved)

        let error = await #expect(throws: AccountError.self) {
            try await model.removeAccount(#require(model.sessions.first))
        }
        if isListSaved {
            #expect(error?.errorDescription?.contains("Run.app/Contents/link") == true)
        } else {
            #expect(error == .removalNotSaved(preservedFiles: preserved))
        }
        let files = try #require(model.preservedFiles.first)
        #expect(files.location == preserved)
        #expect(files.problem?.contains("Run.app/Contents/link") == true)
        #expect(world.folders.state.withLock { $0.forgotten } == [], "The next launch tries to put them back.")

        try model.dismissPreservedFiles(files.id)
        #expect(world.folders.state.withLock { $0.forgotten } == [files.removalID])
        try world.setListWritable(true)
    }

    @Test func aFolderThatWasTurnedOffIsSaidToBeUnchecked() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock { $0.notes = [.notChecked] }
        let error = await #expect(throws: AccountError.self) { try await model.removeAccount(session) }
        #expect(error?.errorDescription?.contains("turned off") == true)
        #expect(model.sessions.isEmpty)
        #expect(model.preservedFiles.map(\.notes) == [[.notChecked]])
        #expect(world.folders.state.withLock { $0.forgotten } == model.preservedFiles.map(\.removalID))
    }

    @Test func aFolderWithoutAccountSaysWhatWasLost() async throws {
        let orphan = UUID()
        world.folders.state.withLock {
            $0.enabled = [orphan: true]
            $0.lostItems = ["link"]
        }
        try world.store.save([])
        await model.start()
        #expect(model.preservedFiles.map(\.lostItems) == [["link"]])
        #expect(model.preservedFiles.first?.accountName == "Folder")
    }

    /// The account came back after the first removal was interrupted.
    @Test func anEarlierProblemIsNotTheOneOfACleanRemoval() async throws {
        let account = try world.existingAccount()
        world.folders.state.withLock {
            $0.enabled = [:]
            $0.unfinished = [RemovedFolder(id: account.id, folderID: account.id, name: "Folder", notes: [.locationUnknown])]
        }
        await model.start()
        let session = try #require(model.sessions.first)

        #expect(try await model.removeAccount(session) == nil)
        #expect(model.preservedFiles.map(\.notes) == [[.locationUnknown]])
    }

    @Test func aRemovalFinishedAtTheNextLaunchIsRecordedOnce() async throws {
        let account = try world.existingAccount()
        let removalID = UUID()
        let folder = URL(filePath: "/preserved")
        world.folders.state.withLock {
            $0.enabled = [:]
            $0.unfinished = [RemovedFolder(
                id: removalID, folderID: account.id, name: "Folder", preserved: nil, lostItems: ["link"], notes: [.locationUnknown]
            )]
        }
        await model.start()
        let first = try #require(model.preservedFiles.first)
        #expect(first.accountName == account.displayName)
        #expect(first.problem?.contains("macOS did not say where") == true)
        #expect(world.folders.state.withLock { $0.forgotten } == [])
        stopAll()

        world.folders.state.withLock {
            $0.enabled = [:]
            $0.unfinished[0].lostItems = []
            $0.unfinished[0].preserved = folder
        }
        let next = AppModel(services: world.services)
        await next.start()
        #expect(next.preservedFiles.map(\.id) == [first.id])
        #expect(next.preservedFiles.first?.lostItems == [])
        #expect(world.folders.state.withLock { $0.forgotten } == [removalID])
        next.sessions.forEach { $0.stop() }
    }

    @Test func aFolderThatMustStayRemovedIsNotAddedInThisLaunch() async throws {
        let account = try world.existingAccount()
        world.folders.state.withLock {
            $0.enabled = [:]
            $0.unfinished = [RemovedFolder(
                id: UUID(), folderID: account.id, name: "Folder", notes: [.locationUnknown], mustStayRemoved: true
            )]
        }
        await model.start()
        #expect(!world.journal.entries.contains("add folder"))
        #expect(world.folders.ids.isEmpty)
        #expect(model.sessions.map(\.id) == [account.id])
        #expect(try world.store.load() == [account])
        stopAll()
    }

    /// As `FolderRemover` does with a removal that is only planned.
    @Test func theFakeKnowsAFolderByItsIdentifier() async throws {
        let account = try world.existingAccount()
        world.folders.state.withLock {
            $0.unfinished = [RemovedFolder(id: UUID(), folderID: account.id, name: "Folder", notes: [.locationUnknown])]
        }
        await model.start()
        #expect(model.preservedFiles.isEmpty)
        stopAll()
    }

    /// An earlier build named a removal after its folder.
    @Test func aLocationOfAnEarlierBuildIsNotReplacedByAnother() async throws {
        let account = try world.existingAccount()
        let earlier = URL(filePath: "/earlier"), later = URL(filePath: "/preserved")
        try PreservedFilesStore(fileURL: world.preservedURL).add(PreservedFiles(
            accountName: "ana", server: "cloud.example.com", location: earlier, removalID: account.id
        ))
        world.folders.state.withLock {
            $0.enabled = [:]
            $0.unfinished = [RemovedFolder(
                id: account.id, folderID: account.id, name: "Folder", preserved: later, lostItems: ["link"]
            )]
        }
        await model.start()
        #expect(model.preservedFiles.map(\.location) == [earlier, later])
        stopAll()

        world.folders.state.withLock { $0.enabled = [:] }
        let next = AppModel(services: world.services)
        await next.start()
        #expect(next.preservedFiles.map(\.location) == [earlier, later])
        next.sessions.forEach { $0.stop() }

        // The record stays while an entry of it is listed.
        try next.dismissPreservedFiles(try #require(next.preservedFiles.first).id)
        #expect(world.folders.state.withLock { $0.forgotten } == [])
        try next.dismissPreservedFiles(try #require(next.preservedFiles.first).id)
        #expect(world.folders.state.withLock { $0.forgotten } == [account.id])
    }

    @Test func aLocationThatCannotBeRecordedIsReported() async throws {
        let location = URL(filePath: "/preserved")
        _ = try world.existingAccount()
        // Below a file nothing can be saved.
        world.preservedURL = world.fileURL.appending(path: "PreservedFiles.json")
        let model = AppModel(services: world.services)
        await model.start()
        world.folders.state.withLock { $0.preserved = location }

        await #expect(throws: AccountError.preservedFilesNotRecorded(location)) {
            try await model.removeAccount(#require(model.sessions.first))
        }
        #expect(model.preservedFiles.map(\.location) == [location])
        #expect(model.sessions.isEmpty)
        #expect(try world.store.load().isEmpty)
        #expect(model.preservedFilesProblem?.contains("could not be saved") == true)

        try model.dismissPreservedFiles(#require(model.preservedFiles.first).id)
        #expect(model.preservedFiles.isEmpty)
        #expect(model.preservedFilesProblem?.contains("could not be saved") != true)
    }

    @Test func theLaunchDoesNotStartASessionAgain() async throws {
        _ = try world.existingAccount(userID: "bea")
        let second = try world.existingAccount()
        let listing = StepGate()
        world.folders.state.withLock {
            // The first reading belongs to the launch, the next ones to the first session.
            let reads = Mutex(0)
            $0.afterListing = {
                let count = reads.withLock { $0 += 1; return $0 }
                if count > 1 { await listing.wait() }
            }
        }
        let launch = Task { await model.start() }
        #expect(await eventually { listing.isReached })
        world.folders.state.withLock { $0.afterListing = nil }
        let session = try #require(model.sessions.last)
        await session.start()
        #expect(await eventually { session.isConnected })

        listing.open()
        await launch.value

        #expect(session.isConnected)
        #expect(world.engine(of: second.id)?.connects == 1)
        stopAll()
    }

    enum RemovalStep: CaseIterable {
        case engineDeletion, folderRemoval, record, savedList, revocation, end
    }

    @Test(arguments: RemovalStep.allCases)
    func aRemovalThatIsCutOffContinuesOrRestoresTheAccount(after step: RemovalStep) async throws {
        let session = try await startWithAccount()
        let gate = StepGate()
        let location = URL(filePath: "/preserved")
        let engine = try #require(world.engine(of: session.id))
        world.folders.state.withLock { $0.preserved = location }
        switch step {
            case .engineDeletion: engine.afterDeletingPassword = { await gate.wait() }
            case .folderRemoval: world.folders.state.withLock { $0.afterRemoving = { await gate.wait() } }
            case .record, .savedList: world.servers.state.withLock { $0.beforeRevoking = { await gate.wait() } }
            case .revocation: world.servers.state.withLock { $0.afterRevoking = { await gate.wait() } }
            case .end: gate.open()
        }
        let removal = Task { try await model.removeAccount(session) }
        if step == .end { _ = try await removal.value } else { #expect(await eventually { gate.isReached }) }
        // Both lists are saved right after the record, so that moment is recreated.
        if step == .record {
            try world.store.save([session.account])
            try world.accountsToRevoke.save([])
        }

        world.folders.state.withLock { $0.afterRemoving = nil }
        let next = AppModel(services: world.services)
        await next.start()

        let isRemoved = [.savedList, .revocation, .end].contains(step)
        #expect(next.startupProblem == nil)
        #expect(next.sessions.map(\.id) == (isRemoved ? [] : [session.id]))
        #expect(world.folders.ids == (isRemoved ? [] : [session.id]))
        #expect(await eventually { next.sessions.allSatisfy(\.isConnected) })
        let isRecorded = isRemoved || step == .record
        #expect(next.preservedFiles.map(\.location) == (isRecorded ? [location] : []))
        if isRecorded {
            #expect(next.preservedFiles.first?.accountName == "ana")
            #expect(next.preservedFiles.first?.server == "cloud.example.com")
        }

        next.sessions.forEach { $0.stop() }
        gate.open()
        _ = try? await removal.value
    }

    @Test func preservedFilesStayUntilTheyAreDismissed() async throws {
        let session = try await startWithAccount()
        world.folders.state.withLock { $0.preserved = URL(filePath: "/preserved") }
        _ = try await model.removeAccount(session)
        let files = try #require(model.preservedFiles.first)

        try model.dismissPreservedFiles(files.id)

        #expect(model.preservedFiles.isEmpty)
        let next = AppModel(services: world.services)
        await next.start()
        #expect(next.preservedFiles.isEmpty)
    }

    @Test func aRemovalFinishesAlthoughItsCallerIsCancelled() async throws {
        let session = try await startWithAccount()
        let gate = StepGate()
        try #require(world.engine(of: session.id)).whileDeletingPassword = { await gate.wait() }
        let removal = Task { try await model.removeAccount(session) }
        #expect(await eventually { gate.isReached })

        removal.cancel()
        gate.open()
        _ = try await removal.value

        #expect(world.journal.entries == [
            "delete engine password", "remove folder", "delete support files", "revoke password", "delete password",
        ])
        #expect(model.sessions.isEmpty)
        #expect(try world.store.load().isEmpty)
    }

    @Test func anAccountRemovedDuringACheckIsNotTouchedAgain() async throws {
        let session = try await startWithAccount()
        let engine = try #require(world.engine(of: session.id))
        await world.checkClock.settle()
        let signals = engine.signals
        let gate = StepGate()
        world.servers.state.withLock {
            $0.etag = "b"
            $0.whileChecking = { await gate.wait() }
        }
        let check = Task { await model.checkForChanges() }
        #expect(await eventually { gate.isReached })
        let monitoring = session.monitoring

        _ = try await model.removeAccount(session)
        gate.open()
        await check.value
        await monitoring?.value

        #expect(engine.signals == signals)
        #expect(!session.isStarted)
        #expect(!session.isConnected)
        #expect(!world.journal.entries.contains("configure"))
        #expect(model.state == .noAccount)
    }

    @Test func aPasswordThatCannotBeReadDoesNotStopTheRemoval() async throws {
        let session = try await startWithAccount()
        world.passwords.state.withLock { $0.refusesToRead = true }
        _ = try await model.removeAccount(session)
        #expect(model.sessions.isEmpty)
        #expect(world.passwords.saved == [session.id: "secret"])

        world.passwords.state.withLock { $0.refusesToRead = false }
        await world.clock.pass { world.passwords.saved.isEmpty }
        #expect(await eventually { world.passwords.saved.isEmpty })
        #expect(world.servers.revoked == ["secret"])
    }

    @Test func aSessionBeingRemovedIsNotStartedByTheLaunch() async throws {
        _ = try world.existingAccount()
        let second = try world.existingAccount(userID: "bea")
        let listing = StepGate(), removing = StepGate()
        world.folders.state.withLock {
            $0.afterRemoving = { await removing.wait() }
            // The first reading belongs to the launch, the next ones to the first session.
            let reads = Mutex(0)
            $0.afterListing = {
                let count = reads.withLock { $0 += 1; return $0 }
                if count > 1 { await listing.wait() }
            }
        }
        let launch = Task { await model.start() }
        #expect(await eventually { listing.isReached })
        let session = try #require(model.sessions.last)
        let removal = Task { try await model.removeAccount(session) }
        #expect(await eventually { removing.isReached })
        world.folders.set(second.id, enabled: true)

        listing.open()
        await launch.value
        await world.clock.settle()
        #expect(world.engine(of: second.id) == nil)

        removing.open()
        _ = try await removal.value
        #expect(model.sessions.count == 1)
        stopAll()
    }

    @Test(arguments: [false, true])
    func aSignInDuringTheLaunchLeavesTheSessionStarted(succeeds: Bool) async throws {
        _ = try world.existingAccount(userID: "bea")
        let second = try world.existingAccount()
        let listing = StepGate()
        let isSaving = Mutex(false)
        let saving = DispatchSemaphore(value: 0)
        world.folders.state.withLock {
            // The first reading belongs to the launch, the next ones to the first session.
            let reads = Mutex(0)
            $0.afterListing = {
                let count = reads.withLock { $0 += 1; return $0 }
                if count > 1 { await listing.wait() }
            }
        }
        world.passwords.state.withLock {
            $0.whileSaving = {
                if isSaving.withLock({ let first = !$0; $0 = true; return first }) { saving.wait() }
            }
        }
        let launch = Task { await model.start() }
        #expect(await eventually { listing.isReached })
        let session = try #require(model.sessions.last)
        let signIn = Task { try await model.signInAgain(session, with: result) }
        #expect(await eventually { isSaving.withLock { $0 } })
        listing.open()
        await launch.value
        #expect(world.engine(of: second.id) == nil)

        if !succeeds { try world.setListWritable(false) }
        saving.signal()
        let outcome = await signIn.result
        #expect(((try? outcome.get()) != nil) == succeeds)

        #expect(await eventually { session.isConnected })
        #expect(world.engine(of: second.id)?.configured.last?.password == (succeeds ? "new" : "secret"))
        stopAll()
    }

    @Test func aRefusedRemovalDuringTheLaunchLeavesTheSessionStarted() async throws {
        let session = try await startWithAccount()
        session.stop()
        _ = try world.existingAccount(userID: "bea")
        await #expect(throws: AccountError.accountListChanged) { try await model.removeAccount(session) }
        #expect(await eventually { session.isConnected })
        stopAll()
    }

    @Test func unreadableRecordsOfPreservedFilesAreReported() async throws {
        try Data("{ not json".utf8).write(to: world.preservedURL)
        await model.start()
        #expect(model.preservedFilesProblem != nil)
        #expect(model.startupProblem == nil)

        try FileManager.default.removeItem(at: world.preservedURL)
        let next = AppModel(services: world.services)
        await next.start()
        #expect(next.preservedFilesProblem == nil)
    }

    // MARK: - Another copy of the app

    @Test func aListChangedByAnotherCopyIsNotReplaced() async throws {
        let session = try await startWithAccount()
        let foreign = try world.existingAccount(userID: "bea")
        let list = try world.store.load()
        world.servers.state.withLock { $0.user = ServerUser(id: "eva", displayName: "Eva") }

        await #expect(throws: AccountError.accountListChanged) { try await model.addAccount(from: result) }
        #expect(try world.store.load() == list)
        #expect(world.folders.ids == [session.id, foreign.id])
        #expect(world.passwords.saved == [session.id: "secret", foreign.id: "secret"])
        #expect(world.servers.revoked == ["new"])

        world.journal.clear()
        await #expect(throws: AccountError.accountListChanged) { try await model.removeAccount(session) }
        #expect(world.journal.entries.isEmpty)
        #expect(session.isConnected)
        #expect(try world.store.load() == list)
        stopAll()
    }

    @Test func anAccountAddedWhileTheFoldersAreListedIsNoOrphan() async throws {
        _ = try world.existingAccount()
        let added = Account(server: result.server, loginName: "bea", userID: "bea", displayName: "Bea")
        let isAdded = Mutex(false)
        // Before the launch sees either, the other copy has saved the account and added its folder.
        world.folders.state.withLock { [store = world.store, passwords = world.passwords, folders = world.folders] in
            $0.beforeListing = {
                guard isAdded.withLock({ let first = !$0; $0 = true; return first }) else { return }
                passwords.state.withLock { $0.saved[added.id] = "secret" }
                try? store.save(store.load() + [added])
                folders.set(added.id, enabled: true)
            }
        }
        await model.start()
        #expect(world.folders.ids.contains(added.id))
        #expect(world.passwords.saved[added.id] == "secret")
        #expect(!world.journal.entries.contains("remove folder"))
        #expect(model.sessions.count == 2)
        world.folders.state.withLock { $0.beforeListing = nil }
        stopAll()
    }

    @Test func theAccountIsNotSentAgainWhileItIsRemoved() async throws {
        let session = try await startWithAccount()
        let engine = try #require(world.engine(of: session.id))
        await world.clock.pass()
        engine.setup = .never
        engine.interrupt()
        #expect(await eventually { world.journal.entries == ["configure"] })

        _ = try await model.removeAccount(session)

        #expect(world.journal.entries.filter { $0 == "configure" }.count == 1)
        #expect(!world.clock.isWaitedFor)
    }

    // MARK: - Signing in again

    @Test func signsInAgainWithANewLogin() async throws {
        let session = try await startWithAccount()
        try await model.signInAgain(session, with: result)

        #expect(await eventually { session.isConnected })
        let engine = try #require(world.engine(of: session.id))
        #expect(engine.configured.last?.password == "new")
        #expect(engine.configured.last?.loginName == "ana@example.com")
        #expect(world.passwords.saved == [session.id: "new"])
        #expect(try world.store.load() == [session.account])
        #expect(session.account.loginName == "ana@example.com")
        #expect(await eventually { world.servers.revoked == ["secret"] })
        #expect(world.folders.ids == [session.id])
        stopAll()
    }

    @Test func theFormerPasswordWorksUntilTheExtensionHasTheNewOne() async throws {
        let session = try await startWithAccount()
        #expect(await eventually { session.isConnected })
        let gate = StepGate()
        world.prepareEngine = { $0.whileConfiguring = { await gate.wait() } }
        world.engine(of: session.id)?.whileConfiguring = { await gate.wait() }

        try await model.signInAgain(session, with: result)

        #expect(await eventually { gate.isReached })
        #expect(world.servers.revoked.isEmpty)
        gate.open()
        #expect(await eventually { world.servers.revoked == ["secret"] })
        stopAll()
    }

    @Test func signingInAgainEndsSignInRequired() async throws {
        world.prepareEngine = { $0.setup = .answer(.invalidCredentials) }
        world.servers.state.withLock { $0.failure = .unauthorized }
        let account = try world.existingAccount()
        await model.start()
        let session = try #require(model.sessions.first)
        #expect(await eventually { session.isSignInRequired })

        world.servers.state.withLock { $0.failure = nil }
        world.engine(of: account.id)?.setup = .answer(nil)
        try await model.signInAgain(session, with: result)

        #expect(!session.isSignInRequired)
        #expect(await eventually { session.isConnected })
        stopAll()
    }

    @Test(arguments: ["https://cloud.example.com", "https://other.example.com"])
    func refusesToSignInAgainAsSomebodyElse(address: String) async throws {
        let session = try await startWithAccount()
        let isOtherServer = address != "https://cloud.example.com"
        world.servers.state.withLock { $0.user = ServerUser(id: isOtherServer ? "ana" : "bea", displayName: "") }
        let login = LoginResult(server: URL(string: address)!, loginName: "x", appPassword: "new")

        await #expect(throws: AccountError.differentUser(expected: "ana on cloud.example.com")) {
            try await model.signInAgain(session, with: login)
        }
        #expect(world.servers.revoked == ["new"])
        #expect(world.passwords.saved == [session.id: "secret"])
        #expect(session.isConnected)
        #expect(session.account.loginName == "ana")
        stopAll()
    }

    @Test func aSignInThatCannotBeSavedKeepsTheOldPassword() async throws {
        let session = try await startWithAccount()
        try world.setListWritable(false)
        await #expect(throws: CocoaError.self) { try await model.signInAgain(session, with: result) }
        #expect(world.passwords.saved == [session.id: "secret"])
        #expect(world.servers.revoked == ["new"])
        #expect(session.account.loginName == "ana")
        stopAll()
    }

    @Test func aSignInThatEndsDuringTheRemovalIsDropped() async throws {
        let session = try await startWithAccount()
        world.servers.state.withLock { [model] state in
            state.whileReading = { _ = try? await model.removeAccount(session) }
        }
        await #expect(throws: CancellationError.self) { try await model.signInAgain(session, with: result) }
        #expect(model.sessions.isEmpty)
        #expect(world.passwords.saved.isEmpty)
        #expect(world.servers.revoked.contains("new"))
        // Ends the cycle that would keep the test's folder.
        world.servers.state.withLock { $0.whileReading = nil }
    }

    // MARK: - Links

    @Test func linksToAFileByItsID() async throws {
        let account = try world.existingAccount()
        #expect(AppModel.address(ofFile: "42", on: account)?.absoluteString == "https://cloud.example.com/index.php/f/42")
        #expect(AppModel.address(ofFile: "../x", on: account) == nil)
    }

    @Test func opensAllFilesForTheMainFolderOfAServerBelowAPath() throws {
        let account = Account(server: URL(string: "https://example.com/cloud")!, loginName: "ana", userID: "ana", displayName: "Ana")
        #expect(AppModel.address(toOpen: "", on: account)?.absoluteString == "https://example.com/cloud/index.php/apps/files")
        #expect(AppModel.address(toOpen: "42", on: account)?.absoluteString == "https://example.com/cloud/index.php/f/42")
        #expect(AppModel.address(toOpen: "../x", on: account) == nil)
    }

    @Test func everyErrorHasAMessage() {
        let errors: [AccountError] = [
            .alreadyAdded, .differentUser(expected: "ana"), .accountsNotLoaded, .removalNotSaved(preservedFiles: nil),
            .accountListChanged, .preservedFilesNotRecorded(URL(filePath: "/x")),
        ]
        #expect(errors.allSatisfy { $0.errorDescription != nil })
    }
}
