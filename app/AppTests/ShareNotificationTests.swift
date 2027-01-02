// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import Foundation
import Testing

@MainActor @Suite("Notifications of new shares", .timeLimit(.minutes(1)))
struct ShareNotificationTests {
    private let world: AccountWorld
    private let account: Account
    private let events = IgnoredEvents()
    private let session: AccountSession

    init() throws {
        world = try AccountWorld()
        account = try world.existingAccount()
        session = AccountSession(account: account, services: world.services, events: events)
    }

    private var notifier: FakeNotifier { world.notifier }

    private var searches: Int { world.servers.state.withLock { $0.shareSearches } }

    private func share(_ id: String, _ name: String = "Site plan.pdf") -> SharedItem {
        SharedItem(id: id, ownerID: "bo", ownerName: "Ana Ruiz", path: "/\(name)", fileID: "345")
    }

    private func offer(_ shares: [SharedItem]) {
        world.servers.state.withLock { $0.shares = shares }
    }

    /// A search is over when the wait for the next one has begun.
    private func searched(_ count: Int) async -> Bool {
        await eventually { searches == count && world.shareClock.pauses.count == count && world.shareClock.isWaitedFor }
    }

    private func start(_ session: AccountSession) async throws {
        let count = searches
        await session.start()
        await world.checkClock.settle()
        try #require(await searched(count + 1))
    }

    /// The server's answer to the next check says that something changed.
    private func changeOnServer() async throws {
        let count = searches
        world.servers.state.withLock { $0.etag += "b" }
        await world.checkClock.pass()
        await world.shareClock.pass { searches > count }
        try #require(await searched(count + 1))
    }

    @Test func whatWasSharedBeforeIsNotAnnounced() async throws {
        offer([share("1")])

        try await start(session)

        #expect(notifier.announced.isEmpty)
        session.stop()
    }

    @Test func aNewShareIsAnnouncedOnceWithItsOwnerAndName() async throws {
        try await start(session)
        offer([share("1")])

        try await changeOnServer()
        try await changeOnServer()

        #expect(notifier.titles == ["Ana Ruiz shared “Site plan.pdf”"])
        #expect(notifier.announced.first?.identifier == "share.\(account.id.uuidString).1")
        session.stop()
    }

    @Test func nothingIsRepeatedAfterARestartOrASignIn() async throws {
        try await start(session)
        offer([share("1")])
        try await changeOnServer()
        await session.signInAgain(as: account)
        await world.checkClock.settle()
        try #require(await searched(3))
        session.stop()
        let later = AccountSession(account: account, services: world.services, events: events)

        try await start(later)
        #expect(notifier.titles.count == 1)
        later.stop()
    }

    @Test func aShareGivenAgainIsNew() async throws {
        try await start(session)
        offer([share("1")])
        try await changeOnServer()
        offer([])
        try await changeOnServer()
        // The server gives it a new identifier.
        offer([share("2")])

        try await changeOnServer()

        #expect(notifier.titles.count == 2)
        session.stop()
    }

    @Test func manySharesAtOnceBecomeOneNotification() async throws {
        try await start(session)
        offer((1 ... 4).map { share("\($0)", "\($0).txt") })

        try await changeOnServer()
        try await changeOnServer()

        #expect(notifier.titles == ["4 items were shared with you"])
        #expect(notifier.announced.first?.target == ShareTarget(account: account.id, path: nil, fileID: ""))
        session.stop()
    }

    @Test func threeSharesAreAnnouncedOneByOne() async throws {
        try await start(session)
        offer((1 ... 3).map { share("\($0)", "\($0).txt") })

        try await changeOnServer()

        #expect(notifier.titles.count == 3)
        session.stop()
    }

    @Test func aShareNotAcceptedYetIsAnnouncedOnceItIs() async throws {
        try await start(session)
        offer([share("1")])
        world.servers.state.withLock { $0.pendingShares = ["1"] }
        try await changeOnServer()
        #expect(notifier.announced.isEmpty)

        world.servers.state.withLock { $0.pendingShares = [] }
        try await changeOnServer()

        #expect(notifier.titles.count == 1)
        session.stop()
    }

    @Test func aNotificationThatWasNotAcceptedIsTriedAgain() async throws {
        try await start(session)
        offer([share("1")])
        notifier.result = .failed
        try await changeOnServer()
        notifier.result = .told
        let count = searches

        // Nothing changed on the server since.
        await world.checkClock.pass()
        await world.shareClock.pass { searches > count }

        try #require(await searched(count + 1))
        #expect(notifier.titles.count == 1)
        session.stop()
    }

    @Test func aShareWaitingForTheAnswerIsFoundAgainByTheNextChangeOnly() async throws {
        try await start(session)
        offer([share("1")])
        notifier.result = .unanswered
        try await changeOnServer()
        notifier.result = .told
        let count = searches

        // Nothing changed: no search for it, also once the minute since the last one is over.
        await world.checkClock.pass()
        await world.shareClock.pass { true }
        await world.checkClock.pass()
        #expect(searches == count)

        world.servers.state.withLock { $0.etag += "b" }
        await world.checkClock.pass()
        #expect(await eventually { notifier.titles.count == 1 })
        session.stop()
    }

    @Test func aSearchThatDidNotReachTheServerIsMadeAgain() async throws {
        try await start(session)
        offer([share("1")])
        world.servers.state.withLock { $0.shareFailure = .unreachable }
        try await changeOnServer()
        world.servers.state.withLock { $0.shareFailure = nil }
        let count = searches

        // Nothing changed on the server since.
        await world.checkClock.pass()
        await world.shareClock.pass { searches > count }

        try #require(await searched(count + 1))
        #expect(notifier.titles.count == 1)
        session.stop()
    }

    @Test func nothingIsSearchedWhileTheLastCheckFailed() async throws {
        world.servers.state.withLock { $0.pushEndpoint = URL(string: "wss://cloud.example.com/push/ws") }
        try await start(session)
        try #require(await eventually { world.push.sockets.last?.sent.count == 2 })
        world.servers.state.withLock { $0.checkFailure = .unavailable }
        await world.checkClock.pass()
        let count = searches

        // The message asks for a search, which has to wait for an answer.
        try #require(world.push.sockets.last).push("authenticated")
        await world.shareClock.pass { true }
        await world.checkClock.pass()
        #expect(searches == count)

        world.servers.state.withLock { $0.checkFailure = nil }
        await world.checkClock.pass()
        await world.shareClock.pass { searches > count }
        #expect(await eventually { searches > count })
        session.stop()
    }

    @Test func anAccountRemovedWhileTheQuestionIsOpenShowsNoNames() async throws {
        let model = try await startModel()
        let gate = StepGate()
        notifier.whileAsking = { await gate.wait() }
        offer([share("1")])
        world.servers.state.withLock { $0.etag = "b" }
        await world.checkClock.pass()
        await world.shareClock.pass { gate.isReached }
        try #require(await eventually { gate.isReached })

        _ = try await model.removeAccount(try #require(model.sessions.first), isServerAsked: true)
        gate.open()

        try #require(await eventually { notifier.answeredRequests == 1 })
        #expect(notifier.announced.isEmpty)
        #expect(!isRemembered)
    }

    @Test func aLimitMetWhileSearchingHoldsBackEveryRequest() async throws {
        try await start(session)
        offer([share("1")])
        world.servers.state.withLock { $0.shareFailure = .throttled(retryAfter: .seconds(600)) }
        try await changeOnServer()
        #expect(await eventually { world.checkClock.pauses.last == .seconds(600) })
        world.servers.state.withLock { $0.shareFailure = nil }
        let count = searches

        await world.checkClock.pass()
        await world.shareClock.pass { searches > count }

        try #require(await searched(count + 1))
        #expect(notifier.titles.count == 1)
        session.stop()
    }

    @Test func aPushMessageSearchesWithoutAChangedFolder() async throws {
        world.servers.state.withLock { $0.pushEndpoint = URL(string: "wss://cloud.example.com/push/ws") }
        try await start(session)
        try #require(await eventually { world.push.sockets.last?.sent.count == 2 })
        offer([share("1")])
        let count = searches

        try #require(world.push.sockets.last).push("authenticated")
        await world.shareClock.pass { searches > count }

        #expect(await eventually { notifier.titles.count == 1 })
        session.stop()
    }

    private func startModel() async throws -> AppModel {
        let model = AppModel(services: world.services)
        await model.start()
        try #require(await searched(1))
        return model
    }

    private var isRemembered: Bool {
        // A list that is not there records what it is given and calls none of it new.
        (try? world.seenShares.news(of: [share("new")], for: account.id)) == [share("new")]
    }

    @Test func removingAnAccountForgetsWhatWasSeen() async throws {
        let model = try await startModel()
        #expect(isRemembered)

        _ = try await model.removeAccount(try #require(model.sessions.first), isServerAsked: true)

        #expect(notifier.withdrawn == [account.id])
        #expect(!isRemembered)
    }

    @Test func aWipeForgetsWhatWasSeen() async throws {
        let model = try await startModel()
        world.servers.state.withLock { $0.ordersWipe = ["secret"] }

        _ = try await model.removeAccount(try #require(model.sessions.first))

        #expect(await eventually { (try? world.wipes.load().isEmpty) == true && !notifier.withdrawn.isEmpty })
        #expect(notifier.withdrawn == [account.id])
        #expect(!isRemembered)
    }

    @Test func aNotificationTakenAfterTheAccountIsGoneIsWithdrawn() async throws {
        let model = try await startModel()
        let gate = StepGate()
        notifier.whileAnnouncing = { await gate.wait() }
        offer([share("1")])
        world.servers.state.withLock { $0.etag = "b" }
        await world.checkClock.pass()
        await world.shareClock.pass { gate.isReached }
        try #require(await eventually { gate.isReached })

        _ = try await model.removeAccount(try #require(model.sessions.first), isServerAsked: true)
        gate.open()

        #expect(await eventually { notifier.withdrawn == [account.id, account.id] })
        #expect(!isRemembered)
    }

    @Test func theModelAsksForThePermissionOnlyWhenToldTo() async throws {
        let model = try await startModel()
        defer { model.sessions.forEach { $0.stop() } }
        #expect(notifier.permissionRequests == 0)

        await model.requestNotificationPermission()

        #expect(notifier.permissionRequests == 1)
    }

    private var target: ShareTarget { ShareTarget(account: account.id, path: "/Site plan.pdf", fileID: "345") }

    @Test func showRevealsTheItemInTheFolder() async throws {
        world.folders.state.withLock { $0.reportedItems = ["/Site plan.pdf": .synced] }
        let model = try await startModel()
        defer { model.sessions.forEach { $0.stop() } }

        await model.show(target)

        #expect(notifier.revealed == ["/Site plan.pdf"])
        #expect(notifier.notThere.isEmpty)
    }

    @Test func showHasMacOSLookForAnItemItDoesNotKnow() async throws {
        world.folders.state.withLock { $0.reportedItems = ["/Site plan.pdf": .missing] }
        let model = try await startModel()
        defer { model.sessions.forEach { $0.stop() } }
        let engine = try #require(world.engine(of: account.id))
        try #require(await eventually { engine.signals > 0 })
        let signals = engine.signals

        let shown = Task { await model.show(target) }
        try #require(await eventually { world.lookClock.isWaitedFor })
        #expect(engine.signals == signals + 1)
        world.folders.state.withLock { $0.reportedItems = ["/Site plan.pdf": .synced] }
        await world.lookClock.pass { !notifier.revealed.isEmpty }
        await shown.value

        #expect(notifier.revealed == ["/Site plan.pdf"])
    }

    @Test func showInALaunchByTheClickAsksMacOSToLookOnceTheEngineConnects() async throws {
        world.folders.state.withLock { $0.reportedItems = ["/Site plan.pdf": .missing] }
        world.prepareEngine = { $0.isReachable = false }
        await session.start()
        await world.checkClock.settle()
        let engine = try #require(world.engine(of: account.id))
        try #require(await eventually { world.clock.isWaitedFor })
        let signals = engine.signals

        let shown = Task { await session.showInFinder(itemAt: "/Site plan.pdf") }
        try #require(await eventually { world.lookClock.isWaitedFor })
        #expect(engine.signals == signals)
        engine.isReachable = true
        await world.clock.pass { session.isConnected }
        try #require(await eventually { session.isConnected })
        let connected = engine.signals
        await world.lookClock.pass()

        #expect(engine.signals == connected + 1)
        world.folders.state.withLock { $0.reportedItems = ["/Site plan.pdf": .synced] }
        await world.lookClock.pass { !notifier.revealed.isEmpty }
        #expect(await shown.value)
        session.stop()
    }

    @Test func showSaysWhenTheItemIsNotThereYet() async throws {
        world.folders.state.withLock { $0.reportedItems = ["/Site plan.pdf": .missing] }
        let model = try await startModel()
        defer { model.sessions.forEach { $0.stop() } }

        let shown = Task { await model.show(target) }
        for look in 1 ... 4 {
            try #require(await eventually { world.lookClock.pauses.count == look && world.lookClock.isWaitedFor })
            await world.lookClock.pass { !notifier.notThere.isEmpty }
        }
        await shown.value

        #expect(notifier.revealed.isEmpty)
        #expect(notifier.notThere.map(\.name) == ["Site plan.pdf"])
        #expect(notifier.notThere.first?.browser?.absoluteString == "https://cloud.example.com/index.php/f/345")
    }
}

@MainActor @Suite("The permission for notifications", .timeLimit(.minutes(1)))
struct NotificationPermissionTests {
    private final class Asked {
        var value = false
    }

    private let system = FakeNotificationSystem()
    private let asked = Asked()

    private func notifier() -> SystemShareNotifier {
        SystemShareNotifier(system: system, hasAsked: { [asked] in asked.value }, saveHasAsked: { [asked] in asked.value = $0 })
    }

    private func notice(_ id: String) -> ShareNotice {
        ShareNotice(SharedItem(id: id, ownerID: "bo", ownerName: "Bo", path: "/a", fileID: "1"), account: UUID())
    }

    @Test func theFirstNotificationAsksAndIsShownIfAllowed() async {
        let notifier = notifier()
        #expect(system.requests == 0)
        let first = notice("1")

        #expect(await notifier.announce(first) == .told)

        #expect(system.requests == 1)
        #expect(system.delivered == [first.identifier])
    }

    @Test func askedAfterAddingAnAccountItIsNotAskedWithTheFirstShare() async {
        await notifier().requestPermission()
        #expect(system.requests == 1)

        await notifier().requestPermission()
        #expect(await notifier().announce(notice("1")) == .told)

        #expect(system.requests == 1)
        #expect(system.delivered.count == 1)
    }

    @Test func refusedAfterAddingAnAccountItIsNeverAskedAgain() async {
        system.answer = .refused
        await notifier().requestPermission()

        await notifier().requestPermission()
        #expect(await notifier().announce(notice("1")) == .told)

        #expect(system.requests == 1)
        #expect(system.delivered.isEmpty)
    }

    @Test func aRefusalCountsAsToldAndIsNotAskedAgain() async {
        system.answer = .refused
        let notifier = notifier()

        #expect(await notifier.announce(notice("1")) == .told)
        #expect(await notifier.announce(notice("2")) == .told)

        #expect(system.requests == 1)
        #expect(system.delivered.isEmpty)
    }

    @Test func anOpenQuestionIsNotPutAgainAlsoAfterARestart() async {
        system.answer = nil

        #expect(await notifier().announce(notice("1")) == .unanswered)
        #expect(await notifier().announce(notice("1")) == .unanswered)
        #expect(system.requests == 1)
        system.state = .allowed
        #expect(await notifier().announce(notice("1")) == .told)

        #expect(system.delivered.count == 1)
    }

    @Test func notificationsThatComeWhileTheQuestionIsOpenWaitForTheSameAnswer() async {
        let gate = StepGate()
        system.whileAsking = { await gate.wait() }
        let notifier = notifier()
        let first = Task { await notifier.announce(notice("1")) }
        #expect(await eventually { gate.isReached })
        var isSecondStarted = false
        // It runs up to its wait for the answer before this test goes on.
        let second = Task {
            isSecondStarted = true
            return await notifier.announce(notice("2"))
        }
        #expect(await eventually { isSecondStarted })

        gate.open()

        #expect(await first.value == .told)
        #expect(await second.value == .told)
        #expect(system.requests == 1)
        #expect(system.delivered.count == 2)
    }

    @Test func anItemThatIsNotThereIsSaidByANotification() async {
        let browser = URL(string: "https://cloud.example.com/index.php/f/345")

        await notifier().sayNotThereYet(name: "Site plan.pdf", account: UUID(), browser: browser)

        #expect(system.notices.map(\.title) == ["“Site plan.pdf”"])
        #expect(system.notices.map(\.body) == ["This item is not in Finder yet."])
        #expect(system.notices.first?.browser == browser)
    }

    @Test func aRequestMacOSRejectedIsMadeAgain() async {
        system.rejectsRequest = true
        let notifier = notifier()
        #expect(await notifier.announce(notice("1")) == .unanswered)
        system.rejectsRequest = false

        #expect(await notifier.announce(notice("1")) == .told)

        #expect(system.requests == 2)
    }
}
