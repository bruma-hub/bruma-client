// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

private let ana = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
private let bob = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

private func account(
    _ id: UUID = ana, needsSignIn: Bool = false, problems: [SyncProblem] = [], questions: [Question] = [], isComplete: Bool = true
) -> AttentionAccount {
    AttentionAccount(
        id: id, name: "Ana Ruiz", server: id == ana ? "cloud.example.com" : "files.example.org",
        status: AccountStatus(isFolderEnabled: true, needsSignIn: needsSignIn, problems: problems), questions: questions,
        unlistedQuestions: 0, isComplete: isComplete
    )
}

private func state(_ accounts: AttentionAccount..., wipes: [UUID] = [], isLoaded: Bool = true) -> AttentionState {
    AttentionState(accounts: accounts, wipes: wipes, isLoaded: isLoaded)
}

private func refused(_ id: String) -> SyncProblem {
    SyncProblem(path: id, name: id, failure: .refused, itemIdentifier: id)
}

private let full = SyncProblem(path: "big", name: "big", failure: .storageFull, itemIdentifier: "big")

private func question(_ id: String) -> Question {
    Question(id: id, situation: .deletedHereChangedThere, name: "Plan.pdf", path: "Plan.pdf", revision: 1, date: Date(timeIntervalSinceReferenceDate: 0))
}

@MainActor @Suite("Notifications of what waits", .timeLimit(.minutes(1)))
struct AttentionTests {
    private final class Told {
        var keys: Set<String> = []
    }

    private let notifier = FakeNotifier()
    private let told = Told()

    /// A new one stands for the app after a restart.
    private var announcer: AttentionAnnouncer {
        AttentionAnnouncer(notifier: notifier, saved: { [told] in told.keys }, save: { [told] in told.keys = $0 })
    }

    private var titles: [String] { notifier.attention.map(\.title) }

    @Test func saysWhatTheDesignListsWithItsAction() async {
        await announcer.announce(state(account(needsSignIn: true)))
        await announcer.announce(state(account(problems: [full, refused("a"), refused("b")]), wipes: [bob]))

        #expect(titles == ["Sign in to cloud.example.com", "Server storage is full", "2 items couldn’t be synced", "Account removed by your server"])
        #expect(notifier.attention.map(\.action) == [.signIn, .show, .show, .none])
    }

    /// macOS cuts a long title off, and shows a body whole.
    @Test func aQuestionHasTheFilesNameAsTitleAndIsSaidInTheBody() async {
        await announcer.announce(state(account(questions: [question("1")])))

        #expect(titles == ["“Plan.pdf”"])
        #expect(notifier.attention.map(\.body) == ["“Plan.pdf” was not deleted, because it was changed on the server."])
    }

    @Test func aDatabaseProblemHasTheAccountsNameAsTitle() async {
        let problem = DatabaseProblem(kind: .newerVersion)
        let damaged = AttentionAccount(
            id: ana, name: "Ana Ruiz", server: "cloud.example.com", status: AccountStatus(isFolderEnabled: true, databaseProblem: problem),
            questions: [], unlistedQuestions: 0, isComplete: true
        )
        await announcer.announce(state(damaged))

        #expect(titles == ["Ana Ruiz"])
        #expect(notifier.attention.map(\.body) == [problem.text(account: "Ana Ruiz")])
    }

    @Test func aTemporaryFailureIsNotSaid() async {
        await announcer.announce(state(account(problems: [SyncProblem(path: "a", name: "a", failure: .temporary, itemIdentifier: "a")])))

        #expect(titles.isEmpty)
    }

    @Test func aLaterEventIsSaidWhileAnEarlierOnePersists() async {
        await announcer.announce(state(account(problems: [full]), account(bob)))
        await announcer.announce(state(account(problems: [full], questions: [question("1")]), account(bob)))
        await announcer.announce(state(account(problems: [full], questions: [question("1"), question("2")]), account(bob, needsSignIn: true)))

        #expect(titles == [
            "Server storage is full", "“Plan.pdf”", "“Plan.pdf”", "Sign in to files.example.org",
        ])
    }

    @Test func nothingIsRepeatedAlsoAfterARestartAndBeforeTheAccountIsRead() async {
        let waiting = state(account(problems: [full, refused("a")], questions: [question("1")]))
        await announcer.announce(waiting)
        #expect(titles.count == 3)

        await announcer.announce(AttentionState(accounts: [], wipes: [], isLoaded: false))
        await announcer.announce(state(account(isComplete: false)))
        await announcer.announce(waiting)

        #expect(titles.count == 3)
    }

    @Test func whatWasOverIsSaidAgain() async {
        await announcer.announce(state(account(needsSignIn: true)))
        await announcer.announce(state(account()))
        await announcer.announce(state(account(needsSignIn: true)))

        #expect(titles.count == 2)
    }

    @Test func onlyANewFailureIsSaidAgain() async {
        await announcer.announce(state(account(problems: [refused("a"), refused("b")])))
        await announcer.announce(state(account(problems: [refused("a")])))
        await announcer.announce(state(account(problems: [refused("a"), refused("c")])))

        #expect(titles == ["2 items couldn’t be synced", "2 items couldn’t be synced"])
    }

    @Test(arguments: [AnnounceResult.unanswered, .failed])
    func whatMacOSDidNotTakeIsTriedAgain(result: AnnounceResult) async {
        notifier.result = result
        await announcer.announce(state(account(needsSignIn: true)))
        notifier.result = .told
        await announcer.announce(state(account(needsSignIn: true)))

        #expect(titles.count == 1)
    }

    @Test(arguments: [NotificationPermission.notDetermined, .allowed, .refused])
    func aNotificationAboutWhatWaitsAsksNothing(permission: NotificationPermission) async {
        let system = FakeNotificationSystem()
        system.state = permission
        let sharing = SystemShareNotifier(system: system, hasAsked: { false }, saveHasAsked: { _ in })

        let result = await sharing.notify(Attention(identifier: "i", keys: ["k"], title: "t", action: .show, account: ana))

        #expect(system.requests == 0)
        #expect(system.delivered == (permission == .allowed ? ["i"] : []))
        #expect(result == (permission == .allowed ? .told : .unanswered))
    }
}
