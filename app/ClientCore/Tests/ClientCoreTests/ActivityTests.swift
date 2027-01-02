// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Testing

struct ActivityTests {
    private let date = Date(timeIntervalSinceReferenceDate: 0)

    private func question(_ situation: Question.Situation, id: String = "q") -> Question {
        Question(id: id, situation: situation, name: "Plan.pdf", path: "Docs/Plan.pdf", revision: 3, date: date)
    }

    private func rows(
        _ change: (inout AccountActivity) -> Void, preserved: [PreservedFiles] = []
    ) -> [ActivityRow] {
        var account = AccountActivity(id: UUID(), name: "Ana")
        change(&account)
        return ActivityRow.rows(of: [account], preserved: preserved)
    }

    @Test func whatTheCutListsLeaveOutIsSaid() {
        #expect(rows { $0.unlistedQuestions = 0; $0.unlistedWaiting = 0 }.isEmpty)
        let one = rows { $0.unlistedQuestions = 1; $0.unlistedWaiting = 1 }
        #expect(one.map(\.section) == [.needsAttention, .waiting])
        #expect(one.map(\.detail) == ["1 more question is not listed here.", "1 more item is waiting than this section lists."])
        #expect(one.map { $0.buttons.map(\.action) } == [[.showNextQuestions], []])
        #expect(rows { $0.unlistedProblems = 1500 }.map(\.detail) == ["1,500 more items that are not synced are not listed here."])
        let more = rows { $0.unlistedQuestions = 501; $0.unlistedWaiting = 2 }
        #expect(more.map(\.detail) == ["501 more questions are not listed here.", "2 more items are waiting than this section lists."])
    }

    @Test func aFolderMacOSHasNotReadAgainCanBeAskedFor() throws {
        let row = try #require(rows { $0.isAwaitingImport = true }.first)
        #expect(row.section == .waiting)
        #expect(row.name == "Ana")
        #expect(row.detail == "macOS has not read this folder again.")
        #expect(row.buttons.map(\.title) == ["Ask macOS Again"])
        #expect(row.buttons.map(\.action) == [.askMacOSAgain])
        #expect(rows { $0.isAwaitingImport = false }.isEmpty)
        #expect(row.note == nil)
        #expect(rows { $0.isAwaitingImport = true; $0.hasAskedMacOS = true }.first?.note == "macOS was asked.")
        let withoutDatabase = rows { $0.isAwaitingImport = true; $0.databaseProblem = DatabaseProblem(kind: .missing) }
        #expect(!withoutDatabase.contains { $0.buttons.map(\.action) == [.askMacOSAgain] })
    }

    @Test func aQuestionHasItsChoicesAsButtons() throws {
        let row = try #require(rows { $0.questions = [question(.fileDeletedThere)] }.first)
        #expect(row.section == .needsAttention)
        #expect(row.buttons.map(\.title) == ["Upload Again", "Discard", "Show in Finder"])
        #expect(row.buttons.map(\.action) == [.answer(.uploadAgain, revision: 3), .answer(.discard, revision: 3), .showInFinder])
    }

    @Test func everyRowHasAnIdentifierOfItsOwn() {
        let list = rows {
            // A refused deletion, and then a refused edit of the item that came back.
            $0.questions = [question(.deletedHereChangedThere), question(.notPermitted)]
            $0.problems = [
                SyncProblem(path: "a", name: "", failure: .temporary, isReading: true),
                SyncProblem(path: "b", name: "", failure: .temporary, isReading: true),
            ]
            $0.queue = [
                QueueItem(id: "1", name: "c", path: "c", state: .inProgress, kind: .upload),
                QueueItem(id: "1", name: "c", path: "c", state: .waiting(since: date), kind: .upload),
            ]
        }
        #expect(list.count == 5)
        #expect(Set(list.map(\.id)).count == 5)
        #expect(list.filter { $0.section == .inProgress }.count == 1)
    }

    @Test func savingAndShowingAreNotSentToTheEngine() throws {
        let refused = try #require(rows { $0.questions = [question(.notPermitted)] }.first)
        #expect(refused.buttons.map(\.action) == [.answer(.tryAgain, revision: 3), .saveACopy, .showInFinder])
        let other = try #require(rows { $0.questions = [question(.refused)] }.first)
        #expect(other.buttons.map(\.action) == [.answer(.tryAgain, revision: 3), .showInFinder])
    }

    @Test func keepMineNeedsTheServer() throws {
        let copy = Question.Copy(id: "c", name: "Plan (conflicted copy).pdf", path: "p", digest: "d")
        let row = try #require(rows {
            $0.questions = [question(.changedOnBothSides(copy))]
            $0.isServerAvailable = false
        }.first)
        let keepMine = try #require(row.buttons.first { $0.title == "Keep Mine" })
        #expect(!keepMine.isEnabled)
        #expect(row.note == "Keep Mine needs the server. Keep the Server’s moves your version to the Trash.")
        #expect(row.buttons.filter(\.isEnabled).map(\.title) == ["Keep Both", "Keep the Server’s", "Show in Finder"])
    }

    @Test func aHeldItemIsListedOnce() {
        let problem = SyncProblem(path: "Docs/Plan.pdf", name: "Plan.pdf", reason: "refused", itemIdentifier: "q")
        let list = rows {
            $0.questions = [question(.notPermitted)]
            $0.problems = [problem]
            $0.queue = [QueueItem(id: "q", name: "Plan.pdf", path: "Docs/Plan.pdf", state: .waiting(since: date), kind: .upload)]
        }
        #expect(list.map(\.section) == [.needsAttention])
        #expect(list.first?.cancel == nil)
    }

    @Test func theQueueSaysWhatWaitsAndWhatRuns() {
        let list = rows {
            $0.queue = [
                QueueItem(id: "1", name: "a", path: "a", state: .inProgress, kind: .upload),
                QueueItem(id: "2", name: "b", path: "b", state: .waiting(since: date)),
                QueueItem(id: "3", name: "c", path: "c", state: .waiting(since: date), kind: .deletion(toTrash: true), canCancel: false),
            ]
            $0.problems = [SyncProblem(path: "b", name: "b", reason: "no space on this Mac", itemIdentifier: "2")]
        }
        #expect(list.map(\.section) == [.inProgress, .waiting, .waiting])
        #expect(list.map(\.detail) == ["Uploading", "no space on this Mac", "Will be deleted when the server is available."])
        #expect(list.map { $0.cancel != nil } == [true, true, false])
        // A deleted item is not there to be shown.
        #expect(list[2].buttons.isEmpty)
    }

    @Test func whileSyncingIsPausedTheQueueSaysSoAndWhatWillHappen() {
        var folder = QueueItem(id: "3", name: "c", path: "c", state: .waiting(since: date), kind: .change)
        folder.isNewFolder = true
        let list = rows {
            $0.isPaused = true
            $0.queue = [
                QueueItem(id: "1", name: "a", path: "a", state: .waiting(since: date), kind: .upload),
                QueueItem(id: "2", name: "b", path: "b", state: .waiting(since: date), kind: .change),
                folder,
            ]
        }
        #expect(list.map(\.detail) == [
            "Syncing is paused. Will upload when it resumes.", "Syncing is paused. Will be renamed or moved when it resumes.",
            "Syncing is paused. Will be created when it resumes.",
        ])
    }

    @Test func aRefusedSignInNeedsAttentionAndOffersIt() throws {
        let list = rows {
            $0.queue = [QueueItem(id: "1", name: "a", path: "a", state: .waiting(since: date), kind: .upload)]
            $0.problems = [SyncProblem(path: "a", name: "a", failure: .signInRequired, itemIdentifier: "1")]
        }
        #expect(list.map(\.section) == [.needsAttention])
        #expect(try #require(list.first).buttons.map(\.action) == [.signIn, .showInFinder])
    }

    @Test(arguments: [SyncFailure.inTrash, .nameTaken, .refused, .missing])
    func whatOnlyTheUserCanEndDoesNotWait(failure: SyncFailure) throws {
        let list = rows {
            $0.queue = [QueueItem(id: "1", name: "a", path: "a", state: .waiting(since: date), kind: .upload)]
            $0.problems = [SyncProblem(path: "a", name: "a", failure: failure, itemIdentifier: "1")]
        }
        #expect(list.map(\.section) == [.needsAttention])
        #expect(try #require(list.first).cancel == .cancel)
    }

    @Test func whatWaitsForAServerWhichDoesNotAnswerAsksForNothing() {
        let problem = SyncProblem(path: "a", name: "a", reason: "unreachable", waitsForServer: true, itemIdentifier: "1")
        #expect(rows { $0.problems = [problem] }.map(\.section) == [.needsAttention])
        #expect(rows { $0.problems = [problem]; $0.isWaitingForServer = true }.map(\.section) == [.waiting])
    }

    @Test func aChangeHeldByAPauseWaitsAndIsNoError() {
        let problem = SyncProblem(path: "a", name: "a", reason: "unreachable", waitsForServer: true, itemIdentifier: "1")
        let list = rows { $0.problems = [problem]; $0.isPaused = true }
        #expect(list.map(\.section) == [.waiting])
        #expect(list.map(\.detail) == ["Syncing is paused"])
    }

    @Test func aDownloadThatWaitsForTheServerSaysSo() {
        let list = rows {
            $0.queue = [QueueItem(id: "1", name: "a", path: "a", state: .waiting(since: date))]
            $0.problems = [SyncProblem(path: "a", name: "a", reason: "unreachable", waitsForServer: true, itemIdentifier: "1")]
        }
        #expect(list.map(\.detail) == ["Will download when the server is available."])
    }

    @Test func aFullServerNeedsAttentionAndCanStillBeCanceled() throws {
        let list = rows {
            $0.queue = [QueueItem(id: "1", name: "a", path: "a", state: .waiting(since: date), kind: .upload)]
            $0.problems = [SyncProblem(path: "a", name: "a", reason: "full", isQuota: true, itemIdentifier: "1")]
        }
        let row = try #require(list.first)
        #expect(list.count == 1)
        #expect(row.section == .needsAttention)
        #expect(row.cancel == .cancel)
    }

    @Test func whatIsOnlyHereCanBeUploaded() throws {
        let row = try #require(rows { $0.onlyHere = [OnlyHere(id: "1", name: "a", path: "a", revision: 1, date: date)] }.first)
        #expect(row.section == .onlyOnThisMac)
        #expect(row.buttons.map(\.action) == [.upload, .showInFinder])
    }

    @Test func preservedFilesMentionTheHiddenTrash() throws {
        let files = PreservedFiles(accountName: "Ana", server: "cloud.example.com", location: URL(filePath: "/kept"))
        let row = try #require(rows({ _ in }, preserved: [files]).first)
        #expect(row.detail.contains("/kept"))
        #expect(row.note?.contains(".Trash") == true)
        #expect(row.buttons.map(\.action) == [.showFolder(URL(filePath: "/kept")), .dismissPreserved(files.id)])
    }

    @Test func aKeptFolderThatIsNotAtItsPlaceIsSaidSoAndCanBeDismissed() {
        let location = URL(filePath: "/kept")
        let files = [
            PreservedFiles(accountName: "Ana", server: "cloud.example.com", location: location),
            PreservedFiles(
                accountName: "Bea", server: "cloud.example.com", location: location, message: "Removed.", isWipeOrder: true
            ),
        ]

        let list = ActivityRow.rows(of: [], preserved: files) { $0 == location }

        #expect(list.map(\.detail) == ["Not found at “/kept”.", "Removed."])
        #expect(list.map(\.note) == [nil, "Not found at “/kept”."])
        #expect(list.map { $0.buttons.map(\.action) } == files.map { [.dismissPreserved($0.id)] })
    }

    @Test func aFolderWithoutFilesIsNotSaidToHoldThem() throws {
        let files = PreservedFiles(
            accountName: "Ana", server: "cloud.example.com", location: URL(filePath: "/kept"), holdsNoFiles: true
        )
        let row = try #require(rows({ _ in }, preserved: [files]).first)
        #expect(row.name == "Links and folders kept from “Ana”")
        #expect(row.detail == "Links and empty folders are in “/kept”.")
    }

    @Test func aMessageAboutARemovalIsListedUntilDismissed() throws {
        let files = PreservedFiles(
            accountName: "Ana", server: "cloud.example.com", location: nil, message: "Its app password still works."
        )
        let row = try #require(rows({ _ in }, preserved: [files]).first)
        #expect(row.name == "Removing “Ana”")
        #expect(row.detail == "Its app password still works.")
        #expect(row.buttons.map(\.action) == [.dismissPreserved(files.id)])
    }

    @Test func keptFilesOfEqualNamesShowTheirServer() {
        let kept = ["a.example", "b.example"].map { (server: String) in
            PreservedFiles(accountName: "Ana", server: server, location: URL(filePath: "/\(server)"))
        }
        #expect(rows({ _ in }, preserved: kept).map(\.name) == ["Files kept from “Ana” — a.example", "Files kept from “Ana” — b.example"])
    }

    @Test func theDatabaseQuestionComesBeforeTheKeptFiles() {
        let files = PreservedFiles(accountName: "Old", server: "cloud.example.com", location: URL(filePath: "/kept"))
        let list = rows({ $0.databaseProblem = DatabaseProblem(kind: .missing) }, preserved: [files, files])
        #expect(list.map(\.name) == ["Ana", "Files kept from “Old”", "Files kept from “Old”"])
    }

    /// The engine never tries such a folder again.
    @Test func aFolderTheServerNoLongerHasIsNotSaidToBeTriedAgain() {
        let problem = SyncProblem(path: "Gone", name: "Gone", failure: .neverDownloaded, isReading: true)
        #expect(problem.reason == "This cannot be opened. The server no longer has it, and it is not on this Mac.")
    }

    @Test func needsAttentionListsQuestionsThenProblemsThenNotices() {
        let kept = PreservedFiles(accountName: "Old", server: "cloud.example.com", location: URL(filePath: "/kept"))
        let failed = PreservedFiles(
            accountName: "Bea", server: "cloud.example.com", location: nil, message: "Its app password still works."
        )
        var first = AccountActivity(id: UUID(), name: "Ana")
        first.databaseLosses = .init(items: 1)
        first.problems = [SyncProblem(path: "b", name: "b", reason: "refused", itemIdentifier: "2")]
        var second = AccountActivity(id: UUID(), name: "Team")
        second.questions = [question(.notPermitted)]
        second.unlistedQuestions = 1

        let list = ActivityRow.rows(of: [first, second], preserved: [kept, failed])

        #expect(list.map(\.name) == ["Plan.pdf", "Team", "b", "Removing “Bea”", "Ana", "Files kept from “Old”"])
        #expect(list.map(\.urgency) == [.question, .question, .problem, .problem, .notice, .notice])
    }

    @Test func aLongNeedsAttentionShowsThreeRowsAndSaysHowManyThereAre() {
        let kept = (0 ..< 14).map { index in
            PreservedFiles(accountName: "Old \(index)", server: "cloud.example.com", location: URL(filePath: "/\(index)"))
        }
        let list = rows({ _ in }, preserved: kept)

        let short = ShortList(list, showsAll: false)
        #expect(short.rows == Array(list.prefix(3)))
        #expect(short.toggle?.title == "Show All (14)")
        #expect(short.toggle?.accessibilityLabel == "Show All (14), 11 hidden in Needs Attention")

        let all = ShortList(list, showsAll: true)
        #expect(all.rows == list)
        #expect(all.toggle?.title == "Show Less")
        #expect(all.toggle?.accessibilityLabel == "Show Less of Needs Attention")
    }

    @Test(arguments: [0, 3, 4])
    func onlyMoreThanThreeRowsAreCut(count: Int) {
        let kept = (0 ..< count).map { index in
            PreservedFiles(accountName: "Old \(index)", server: nil, location: URL(filePath: "/\(index)"))
        }
        let short = ShortList(rows({ _ in }, preserved: kept), showsAll: false)
        #expect(short.rows.count == min(count, 3))
        #expect((short.toggle != nil) == (count > 3))
    }

    @Test func problemsOfTheAppComeFirst() {
        let rows = ActivityRow.rows(of: [], appProblems: ["The list of accounts could not be read."])
        #expect(rows.map(\.section) == [.needsAttention])
        #expect(rows.first?.buttons.isEmpty == true)
    }

    @Test func withSeveralAccountsARowNamesItsAccount() {
        var first = AccountActivity(id: UUID(), name: "Ana")
        first.excluded = [SyncProblem(path: "x", name: "x", reason: "Ignored.")]
        let second = AccountActivity(id: UUID(), name: "Team")
        #expect(ActivityRow.rows(of: [first, second]).map(\.detail) == ["Ignored. — Ana"])
        #expect(ActivityRow.rows(of: [first]).map(\.detail) == ["Ignored."])
    }

    @Test func theDatabaseQuestionSaysWhatIsLostBeforeItIsAnswered() throws {
        let problem = DatabaseProblem(kind: .damaged(.init(items: 2)))
        let row = try #require(rows { $0.databaseProblem = problem }.first)
        #expect(row.section == .needsAttention)
        #expect(row.detail == "The sync information for “Ana” is damaged.")
        #expect(row.note == problem.summary)
        #expect(row.buttons.map(\.title) == ["Repair", "Not Now"])
        #expect(row.buttons.map(\.action) == [.answerDatabase(.repair), .answerDatabase(.notNow)])
        #expect(row.buttons.first?.confirmation?.message == problem.consequence)
        #expect(row.buttons.last?.confirmation == nil)
    }

    static let confirmations: [(DatabaseProblem.Kind, [String], Int)] = [
        (.missing, ["Rebuild", "Not Now"], 1),
        (.newerVersion, ["Rebuild", "Not Now"], 1),
        (.cannotOpen(reason: "full"), ["Try Again"], 0),
        (.damaged(.init()), ["Repair", "Not Now"], 0),
    ]

    @Test(arguments: confirmations)
    func onlyWhatLosesSomethingIsConfirmed(row: (DatabaseProblem.Kind, [String], Int)) {
        let (kind, titles, confirmed) = row
        let buttons = rows { $0.databaseProblem = DatabaseProblem(kind: kind) }.first?.buttons ?? []
        #expect(buttons.map(\.title) == titles)
        #expect(buttons.filter { $0.confirmation != nil }.count == confirmed)
    }

    @Test(arguments: [false, true])
    func aNewerDatabaseOffersTheUpdateOnlyWhereThereIsOne(canCheck: Bool) throws {
        let row = try #require(rows {
            $0.databaseProblem = DatabaseProblem(kind: .newerVersion)
            $0.canCheckForUpdates = canCheck
        }.first)
        #expect(row.buttons.map(\.title) == (canCheck ? ["Check for Updates…"] : []) + ["Rebuild", "Not Now"])
        let missing = try #require(rows {
            $0.databaseProblem = DatabaseProblem(kind: .missing)
            $0.canCheckForUpdates = canCheck
        }.first)
        #expect(missing.buttons.map(\.title) == ["Rebuild", "Not Now"])
    }

    @Test func lossesStayUntilDismissed() throws {
        let row = try #require(rows { $0.databaseLosses = .init(items: 2, failures: 1) }.first)
        #expect(row.section == .needsAttention)
        #expect(row.detail.hasPrefix("The repair lost 2 file records"))
        #expect(row.detail.hasSuffix("1 problem, question or canceled upload or deletion. No file on this Mac was deleted."))
        #expect(row.buttons.map(\.action) == [.dismissLosses])
    }

    @Test func withoutItsDatabaseAnAccountDoesNotBlameTheServer() {
        let list = rows {
            $0.databaseProblem = DatabaseProblem(kind: .missing)
            $0.problems = [SyncProblem(path: "a", name: "a", reason: "unreachable", waitsForServer: true, itemIdentifier: "1")]
        }
        #expect(list.count == 1)
    }

    @Test func aDatabaseAnswerIsSaidInPlainWords() {
        #expect(ActionMessage.text(for: nil, choice: .repair) == ActionMessage.text(for: AnswerResult.changed))
        #expect(ActionMessage.text(for: .init(), choice: .rebuild) == nil)
        #expect(ActionMessage.text(for: .init(), choice: .notNow) != nil)
        #expect(ActionMessage.progress(for: .repair) == "Repairing…")
        #expect(ActionMessage.progress(for: .notNow) == nil)
    }

    @Test func answersAndErrorsAreSaidInPlainWords() {
        #expect(ActionMessage.text(for: AnswerResult.accepted) == nil)
        #expect(ActionMessage.text(for: AnswerResult.waiting)?.hasPrefix("macOS has not taken this up yet.") == true)
        #expect(ActionMessage.text(for: AnswerResult.changed) != nil)
        #expect(ActionMessage.text(for: CancelResult.cancelled, deletion: false) == nil)
        #expect(ActionMessage.text(for: CancelResult.unconfirmed, deletion: true) != ActionMessage.text(for: .unconfirmed, deletion: false))
        #expect(ActionMessage.text(for: CocoaError(.fileWriteUnknown)).contains("Try again in a moment."))
        struct Unexplained: Error {}
        #expect(ActionMessage.text(for: Unexplained()) == "This did not work. Try again in a moment.")
    }

    private func transfer(_ id: String, _ kind: RecentTransfer.Kind = .uploaded, minutesAgo: Double = 2, name: String = "Plan.pdf") -> RecentTransfer {
        let path = kind == .deleted || kind == .databaseRepaired ? nil : "Docs/\(name)"
        return RecentTransfer(id: id, kind: kind, name: name, path: path, date: date.addingTimeInterval(-60 * minutesAgo))
    }

    private func running(_ completed: Int64, of total: Int64, kind: QueueItem.Kind = .upload) -> ActivityRow? {
        rows {
            var item = QueueItem(id: "1", name: "c", path: "c", state: .inProgress, kind: kind)
            item.transferred = TransferredBytes(completed: completed, total: total)
            $0.queue = [item]
        }.first
    }

    @Test func aRunningRowSaysHowFarItIs() {
        #expect(running(34_000_000, of: 80_000_000)?.detail == "Uploading — 34 of 80 MB")
        #expect(running(34_000_000, of: 80_000_000)?.fraction == 0.425)
        #expect(running(34_000_000, of: 80_000_000, kind: .download)?.detail == "Downloading — 34 of 80 MB")
        #expect(running(90_000_000, of: 80_000_000)?.detail == "Uploading — 80 of 80 MB")
        let unknown = rows { $0.queue = [QueueItem(id: "1", name: "c", path: "c", state: .inProgress, kind: .upload)] }.first
        #expect(unknown?.detail == "Uploading")
        #expect(unknown?.fraction == nil)
    }

    @Test func bytesInDifferentUnitsKeepBoth() {
        #expect(running(900_000, of: 1_200_000)?.detail == "Uploading — 900 kB of 1.2 MB")
    }

    @Test func nothingTransferredYetIsAPlainZero() {
        #expect(running(0, of: 80_000_000)?.detail == "Uploading — 0 of 80 MB")
    }

    @Test func aRepairIsNoChangeOfAFile() {
        let transfers = [transfer("a", minutesAgo: 5), transfer("", .databaseRepaired, minutesAgo: 1), transfer("b", .deleted, minutesAgo: 3)]

        #expect(transfers.latestChange == date.addingTimeInterval(-180))
        #expect([transfer("", .databaseRepaired)].latestChange == nil)
    }

    @Test func recentIsTheLatestFirstAcrossAccounts() {
        var ana = AccountActivity(id: UUID(), name: "Ana")
        var ben = AccountActivity(id: UUID(), name: "Ben")
        ana.recent = (0 ..< 30).map { transfer("a\($0)", minutesAgo: Double(2 * $0 + 2)) }
        ben.recent = (0 ..< 30).map { transfer("b\($0)", .downloaded, minutesAgo: Double(2 * $0 + 3)) }

        let rows = ActivityRow.rows(of: [ana, ben], now: date)

        #expect(rows.count == 50)
        #expect(rows.allSatisfy { $0.section == .recent })
        #expect(rows.prefix(3).map(\.itemIdentifier) == ["a0", "b0", "a1"])
        #expect(rows.prefix(2).map(\.detail) == ["Uploaded 2 minutes ago — Ana", "Downloaded 3 minutes ago — Ben"])
    }

    @Test func aRepairIsListedUnderTheNameOfItsAccount() {
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.recent = [transfer("", .databaseRepaired, minutesAgo: 24 * 60, name: "")]

        let row = ActivityRow.rows(of: [account], now: date).first

        #expect(row?.name == "Ana")
        #expect(row?.detail == "Sync information repaired 1 day ago")
        #expect(row?.itemIdentifier == nil)
        #expect(row?.buttons.isEmpty == true)
    }

    @Test func aDeletedFileOffersNeitherFinderNorBrowser() {
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.recent = [transfer("00000042ocabc", .deleted)]

        let row = ActivityRow.rows(of: [account], now: date).first

        #expect(row?.detail == "Deleted 2 minutes ago")
        #expect(row?.buttons.isEmpty == true)
        #expect(row?.browserFileID == nil)
    }

    @Test func theBrowserLinkComesFromAServerIdentifier() {
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.recent = [transfer("00000042ocabc"), transfer("7F3A9C1E-0000-4000-8000-000000000000", minutesAgo: 3)]

        let rows = ActivityRow.rows(of: [account], now: date)

        #expect(rows.map(\.browserFileID) == ["42", nil])
        #expect(rows.map { $0.buttons.map(\.action) } == [[.showInFinder], [.showInFinder]])
    }

    @Test func aTimeAheadOfTheClockReadsJustNow() {
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.recent = [transfer("a", minutesAgo: -5), transfer("b", minutesAgo: 0.5)]

        #expect(ActivityRow.rows(of: [account], now: date).map(\.detail) == ["Uploaded just now", "Uploaded just now"])
    }
}
