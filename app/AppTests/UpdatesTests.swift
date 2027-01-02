// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Testing

@MainActor private final class UpdaterFake: UpdaterLink {
    var checksAutomatically = false
    private(set) var starts = 0
    private(set) var checks = 0

    func start() { starts += 1 }
    func check() { checks += 1 }
}

@MainActor struct UpdatesTests {
    private nonisolated static let feed = "https://example.invalid/appcast.xml"
    // 32 bytes in base64.
    private nonisolated static let key = String(repeating: "A", count: 43) + "="
    private let updater = UpdaterFake()

    private func updates(feed: String = feed, publicKey: String = key, isDebug: Bool = false, made: () -> Void = {}) -> Updates {
        Updates(feed: feed, publicKey: publicKey, isDebug: isDebug) {
            made()
            return updater
        }
    }

    @Test(arguments: [
        ("", key, false), ("http://example.invalid/appcast.xml", key, false), ("https://", key, false),
        (feed, "", false), (feed, "key", false), (feed, "AAAA", false), (feed, key, true)
    ])
    func anIncompleteBuildMakesNoUpdater(feed: String, publicKey: String, isDebug: Bool) {
        var made = 0
        let updates = updates(feed: feed, publicKey: publicKey, isDebug: isDebug) { made += 1 }
        updates.start()
        updates.check()
        updates.checksAutomatically = true

        #expect(!updates.isAvailable)
        #expect(!updates.checksAutomatically)
        #expect(made == 0)
        #expect(updater.starts == 0 && updater.checks == 0)
    }

    @Test func aCompleteBuildReachesItsUpdater() {
        var made = 0
        let updates = updates { made += 1 }
        updates.start()
        updates.check()
        updates.checksAutomatically = true

        #expect(updates.isAvailable)
        #expect(made == 1)
        #expect(updater.starts == 1 && updater.checks == 1)
        #expect(updater.checksAutomatically && updates.checksAutomatically)
    }

    @Test func theSwitchFollowsTheUpdatersOwnQuestion() {
        let updates = updates()
        updater.checksAutomatically = true
        updates.refresh()

        #expect(updates.checksAutomatically)
    }
}

@MainActor struct UploadsTests {
    private struct Silent: Error {}

    private func item(_ kind: QueueItem.Kind, _ state: QueueItem.State = .inProgress) -> QueueItem {
        QueueItem(id: "id", name: "a", path: "a", state: state, kind: kind)
    }

    @Test func onlyARunningUploadCounts() async {
        let others = [item(.change), item(.upload, .waiting(since: .distantPast))]
        #expect(await Uploads.read([{ others }]) == .idle)
        #expect(await Uploads.read([{ others }, { [item(.upload)] }]) == .running)
        #expect(await Uploads.read([]) == .idle)
    }

    @Test func anEngineThatDoesNotAnswerIsNotIdle() async {
        #expect(await Uploads.read([{ throw Silent() }, { [] }]) == .unknown)
        #expect(await Uploads.read([{ throw Silent() }, { [item(.upload)] }]) == .running)
    }
}

/// What the gate is told, and what it did. Each pause is one step, after which the world can change.
@MainActor private final class Circumstances {
    var isAsking = false
    var uploads = Uploads.idle
    var installsNow = false
    private(set) var questions: [(uploads: Uploads, isQuitting: Bool)] = []
    private(set) var refusals = 0
    private(set) var pauses = 0
    private(set) var installs = 0
    var step: (Int) -> Void = { _ in }

    func gate() -> RelaunchGate {
        RelaunchGate(
            isAsking: { self.isAsking }, uploads: { self.uploads },
            installsNow: {
                self.questions.append(($0, $1))
                return self.installsNow
            },
            saysToAnswerFirst: { self.refusals += 1 },
            pause: {
                self.pauses += 1
                self.step(self.pauses)
                // So that a gate which never lets go fails instead of hanging.
                if self.pauses == 10 { (self.isAsking, self.uploads) = (false, .idle) }
                await Task.yield()
            }
        )
    }

    func release(_ gate: RelaunchGate) async {
        await withCheckedContinuation { done in
            gate.release {
                self.installs += 1
                done.resume()
            }
        }
    }
}

@MainActor struct RelaunchGateTests {
    private let world = Circumstances()

    private func staged() -> RelaunchGate {
        let gate = world.gate()
        gate.updateIsStaged()
        return gate
    }

    @Test func withNothingInTheWayItInstallsAtOnce() async {
        await world.release(world.gate())

        #expect(world.installs == 1)
        #expect(world.pauses == 0 && world.questions.isEmpty)
    }

    @Test func anOpenQuestionIsWaitedForAndNothingElseIsAsked() async {
        world.isAsking = true
        world.uploads = .running
        var askedDuringTheQuestion = 0
        world.step = { pause in
            askedDuringTheQuestion = self.world.questions.count
            if pause == 3 { (self.world.isAsking, self.world.uploads) = (false, .idle) }
        }
        let gate = world.gate()
        await world.release(gate)

        #expect(world.pauses == 3)
        #expect(askedDuringTheQuestion == 0 && world.questions.isEmpty)
        #expect(!gate.isHolding)
    }

    @Test(arguments: [Uploads.running, .unknown])
    func whatMayBeUploadingIsWaitedForAfterAskingOnce(uploads: Uploads) async {
        world.uploads = uploads
        world.step = { if $0 == 3 { self.world.uploads = .idle } }
        await world.release(world.gate())

        #expect(world.questions.map { $0.uploads } == [uploads])
        #expect(world.pauses == 3)
    }

    @Test func thePersonCanUpdateDuringUploads() async {
        world.uploads = .running
        world.installsNow = true
        await world.release(world.gate())

        #expect(world.questions.count == 1 && world.pauses == 0 && world.installs == 1)
    }

    @Test func withoutAStagedUpdateQuittingAsksNothing() async {
        world.isAsking = true
        world.uploads = .running
        let gate = world.gate()

        #expect(!gate.mustAskBeforeQuit)
        #expect(await gate.mayQuit())
        #expect(world.questions.isEmpty && world.refusals == 0)
    }

    @Test(arguments: [Uploads.running, .unknown], [false, true])
    func quittingAsksAboutUploads(uploads: Uploads, installsNow: Bool) async {
        world.uploads = uploads
        world.installsNow = installsNow

        #expect(await staged().mayQuit() == installsNow)
        #expect(world.questions.map { $0.isQuitting } == [true])
    }

    @Test func quittingDoesNotPassAnOpenQuestion() async {
        world.isAsking = true
        world.installsNow = true

        #expect(await staged().mayQuit() == false)
        #expect(world.refusals == 1 && world.questions.isEmpty)
    }

    @Test func theRestartThatInstallsIsNotAskedAgain() async {
        let gate = staged()
        await world.release(gate)
        world.uploads = .running

        #expect(!gate.mustAskBeforeQuit)
    }

    @Test func aRestartThatDidNotHappenGivesNoLeaveForTheNext() async {
        let gate = staged()
        await world.release(gate)
        world.uploads = .running
        world.step = { if $0 == 2 { self.world.uploads = .idle } }
        await world.release(gate)

        #expect(world.questions.count == 1)
        #expect(world.pauses == 2)
    }

    @Test func aSkippedUpdateAsksNothingAtQuit() {
        let gate = staged()
        gate.updateWasDropped()

        #expect(!gate.mustAskBeforeQuit)
    }

    @Test func onlyACheckThePersonAskedForShowsOverAQuestion() {
        let gate = world.gate()
        world.isAsking = true

        #expect(!gate.mayShowUpdate(isAskedFor: false))
        #expect(gate.mayShowUpdate(isAskedFor: true))
    }
}
