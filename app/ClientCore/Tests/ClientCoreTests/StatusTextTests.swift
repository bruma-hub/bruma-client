// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Testing

struct StatusTextTests {
    private static let table: [(SyncState, String, String)] = [
        (.noAccount, "No Account", "cloud"),
        (.folderOff, "Turned Off in System Settings", "exclamationmark.triangle"),
        (.signInRequired, "Sign-In Required", "person.crop.circle.badge.exclamationmark"),
        (.storageFull, "Server Storage Is Full", "externaldrive.badge.exclamationmark"),
        (.notSynced(1), "1 Item Not Synced", "exclamationmark.triangle"),
        (.notSynced(2), "2 Items Not Synced", "exclamationmark.triangle"),
        (.notSynced(nil), "Some Items Not Synced", "exclamationmark.triangle"),
        (.paused, "Syncing Paused", "pause.circle"),
        (.offline, "Offline", "wifi.slash"),
        (.serverUnavailable, "Offline", "wifi.slash"),
        (.serverThrottling, "Server Is Limiting Attempts", "hourglass"),
        (.connecting, "Connecting…", "arrow.triangle.2.circlepath"),
        (.syncing, "Syncing…", "arrow.triangle.2.circlepath"),
        (.onlyOnThisMac(1), "1 File Only on This Mac", "cloud"),
        (.onlyOnThisMac(2), "2 Files Only on This Mac", "cloud"),
        (.databaseProblem, "Account Not Syncing", "exclamationmark.triangle"),
        (.needsAttention, "Needs Attention", "exclamationmark.triangle"),
        (.upToDate, "Up to Date", "cloud"),
    ]

    @Test(arguments: table)
    func titleAndMenuBarSymbol(row: (SyncState, String, String)) {
        let (state, title, symbol) = row
        #expect(StatusText.title(state) == title)
        #expect(StatusText.symbol(state) == symbol)
    }

    private static func paused(_ waiting: Set<String>, _ change: (inout AccountStatus) -> Void = { _ in }) -> AccountStatus {
        var status = AccountStatus(
            isFolderEnabled: true, engine: .idle, isPaused: true,
            pendingItems: PendingItems(problems: [], isComplete: true, waitingFiles: waiting)
        )
        change(&status)
        return status
    }

    private static func detail(_ statuses: [AccountStatus], progress: TransferProgress? = nil) -> String? {
        let state = SyncState.overall(statuses)
        let context = StatusText.Context(state, accounts: statuses.map { ($0, "cloud.example.com", "Ana") })
        return StatusText.detail(state, progress: progress, context: context)
    }

    @Test func pausedSaysHowManyFilesWait() {
        #expect(Self.detail([Self.paused(["a"])]) == "1 file waiting")
        #expect(Self.detail([Self.paused(["a", "b"]), Self.paused(["a"])]) == "3 files waiting")
        #expect(Self.detail([Self.paused([])]) == nil)
        #expect(Self.detail([Self.paused(["a"]), Self.paused(["b"]) { $0.pendingItems = nil }]) == nil)
        #expect(!StatusText.showsTransfers(.paused))
    }

    @Test func nothingIsCalledUpToDateWhilePaused() {
        let problem = SyncProblem(path: "a", name: "a", reason: "")
        let progress = TransferProgress(completedBytes: 1, totalBytes: 5, fileCount: 1)
        let failed = Self.paused([]) { $0.problems = [problem] }
        #expect(Self.detail([failed]) == "Syncing is paused")
        #expect(Self.detail([failed], progress: progress) == "Syncing is paused")
        let unanswered = AccountStatus(isFolderEnabled: true, serverError: .unreachable, engine: .idle)
        #expect(Self.detail([failed, unanswered]) == "Syncing is paused")
    }

    @Test func detailWhileSyncing() {
        func progress(files: Int?) -> TransferProgress {
            TransferProgress(completedBytes: 39_000_000, totalBytes: 121_000_000, fileCount: files)
        }
        #expect(StatusText.detail(.syncing, progress: progress(files: 2)) == "2 files, 82 MB left")
        #expect(StatusText.detail(.syncing, progress: progress(files: 1)) == "1 file, 82 MB left")
        #expect(StatusText.detail(.syncing, progress: progress(files: nil)) == "82 MB left")
        #expect(StatusText.detail(.syncing, progress: progress(files: 0)) == "82 MB left")
        #expect(StatusText.detail(.syncing, progress: nil) == nil)
    }

    @Test func waitingForMacOSSaysThatChangesStayOnThisMac() {
        #expect(StatusText.title(.waitingForMacOS) == "Waiting for macOS")
        #expect(StatusText.detail(.waitingForMacOS, progress: nil) == "macOS has not read the folder again. Changes on this Mac and on the server can wait for that.")
    }

    @Test func nothingIsSaidThatIsNotKnown() {
        for state in [SyncState.upToDate, .signInRequired, .serverUnavailable, .storageFull, .notSynced(1), .noAccount] {
            #expect(StatusText.detail(state, progress: nil) == nil)
        }
    }

    @Test func detailNamesTheServerThatIsMeant() {
        let fine = AccountStatus(isFolderEnabled: true, engine: .idle)
        let refused = AccountStatus(isFolderEnabled: true, needsSignIn: true)
        let context = StatusText.Context(.signInRequired, accounts: [(fine, "a.example.com", "Ana"), (refused, "b.example.com", "Team")])
        #expect(StatusText.detail(.signInRequired, progress: nil, context: context) == "b.example.com")

        let silent = AccountStatus(isFolderEnabled: true, serverError: .unavailable)
        let unavailable = StatusText.Context(.serverUnavailable, accounts: [(silent, "c.example.com", "Ana")])
        #expect(StatusText.detail(.serverUnavailable, progress: nil, context: unavailable) == "c.example.com is not responding")
        #expect(StatusText.detail(.offline, progress: nil) == "Changes will sync when you reconnect")
    }

    @Test func aThrottlingServerIsNamedAndAsksForNoSignIn() {
        let status = AccountStatus(isFolderEnabled: true, serverError: .throttled(retryAfter: nil), engine: .idle)
        let state = SyncState.of(status)
        #expect(state == .serverThrottling)
        let context = StatusText.Context(state, accounts: [(status, "c.example.com", "Ana")])
        #expect(StatusText.detail(state, progress: nil, context: context) == "c.example.com asks to wait. Bruma will try again.")
        #expect(StatusText.destination(state) == .activity)
    }

    @Test func otherFilesAreUpToDateOnlyIfTheyAre() {
        let problem = SyncProblem(path: "a", name: "a", reason: "", isQuota: true)
        let broken = AccountStatus(isFolderEnabled: true, engine: .idle, problems: [problem])
        let fine = AccountStatus(isFolderEnabled: true, engine: .idle)
        let busy = AccountStatus(isFolderEnabled: true, engine: .syncing)
        func detail(_ state: SyncState, _ accounts: [AccountStatus]) -> String? {
            StatusText.detail(state, progress: nil, context: .init(state, accounts: accounts.map { ($0, "", "Ana") }))
        }
        #expect(detail(.notSynced(1), [broken, fine]) == "Other files are up to date")
        #expect(detail(.notSynced(1), [broken, busy]) == nil)
        #expect(detail(.notSynced(nil), []) == nil)
        #expect(detail(.storageFull, [broken]) == "1 file waiting to upload")
    }

    @Test func anItemNotSyncedDoesNotHideWhatElseGoesOn() {
        let problem = SyncProblem(path: "a", name: "a", reason: "")
        func detail(_ status: AccountStatus, progress: TransferProgress? = nil) -> String? {
            let state = SyncState.of(status)
            #expect(state == .notSynced(1))
            return StatusText.detail(state, progress: progress, context: .init(state, accounts: [(status, "a.example.com", "Ana")]))
        }
        var status = AccountStatus(isFolderEnabled: true, engine: .idle, problems: [problem], kept: .missing(1240))
        #expect(detail(status) == "1,240 files still to download")
        let progress = TransferProgress(completedBytes: 39_000_000, totalBytes: 121_000_000, fileCount: 2)
        #expect(detail(status, progress: progress) == "1,240 files still to download")
        status.serverError = .unavailable
        #expect(detail(status, progress: progress) == "a.example.com is not responding\n1,240 files still to download")
        status.serverError = nil
        status.kept = .complete
        #expect(detail(status, progress: progress) == "Still syncing: 2 files, 82 MB left")
        status.kept = .checking
        #expect(detail(status) == "Checking downloads…")
        status.serverError = .unavailable
        #expect(detail(status, progress: progress) == "a.example.com is not responding")
        status.serverError = .unreachable
        #expect(detail(status) == "Changes will sync when you reconnect")
    }

    @Test func theCountOfKeptFilesStaysWhateverIsInFlight() {
        let progress = TransferProgress(completedBytes: 0, totalBytes: 300_000, fileCount: 3)
        var status = AccountStatus(isFolderEnabled: true, engine: .syncing, kept: .missing(2000))
        func detail(_ state: SyncState) -> String? {
            StatusText.detail(state, progress: progress, context: .init(state, accounts: [(status, "a.example.com", "Ana")]))
        }
        #expect(detail(.syncing) == "2,000 files still to download")
        // The title says it.
        #expect(detail(.downloadsLeft(2000)) == nil)
        status.problems = [SyncProblem(path: "a", name: "a", reason: "", isQuota: true)]
        #expect(detail(.storageFull) == "1 file waiting to upload\n2,000 files still to download")
        status.problems = []
        status.onlyHere = 1
        #expect(detail(.needsAttention) == "1 file only on this Mac\n2,000 files still to download")
        #expect(detail(.waitingForMacOS)?.hasSuffix("\n2,000 files still to download") == true)
    }

    @Test func anOfflineAccountAmongSeveralIsNamed() {
        let problem = AccountStatus(isFolderEnabled: true, engine: .idle, problems: [SyncProblem(path: "a", name: "a", reason: "")])
        let offline = AccountStatus(isFolderEnabled: true, serverError: .unreachable, engine: .idle)
        let context = StatusText.Context(.notSynced(1), accounts: [(problem, "a.example.com", "Ana"), (offline, "b.example.com", "Team")])
        #expect(StatusText.detail(.notSynced(1), progress: nil, context: context) == "Changes for b.example.com will sync when you reconnect")
    }

    @Test func transfersShowAlsoBesideWhatIsMoreUrgent() {
        for state in [SyncState.syncing, .notSynced(1), .storageFull, .onlyOnThisMac(1), .needsAttention, .downloadsLeft(3), .checkingDownloads] {
            #expect(StatusText.showsTransfers(state))
        }
        for state in [SyncState.signInRequired, .folderOff, .offline, .upToDate] {
            #expect(!StatusText.showsTransfers(state))
        }
    }

    @Test func theDatabaseProblemSaysWhichAccountItStops() {
        let fine = AccountStatus(isFolderEnabled: true, engine: .idle)
        let stopped = AccountStatus(isFolderEnabled: true, databaseProblem: DatabaseProblem(kind: .missing))
        let context = StatusText.Context(.databaseProblem, accounts: [(fine, "a", "Ana"), (stopped, "b", "Team")])
        #expect(StatusText.detail(.databaseProblem, progress: nil, context: context) == "The sync information for “Team” is missing.")
        #expect(StatusText.destination(.databaseProblem) == .activity)
        #expect(StatusText.tint(.databaseProblem) == .yellow)
        #expect(StatusText.destination(.needsAttention) == .activity)
        #expect(StatusText.tint(.needsAttention) == .yellow)
    }

    @Test func whatNeedsAttentionStillNamesTheFilesOnlyOnThisMac() {
        let onlyHere = AccountStatus(isFolderEnabled: true, engine: .idle, onlyHere: 1)
        let one = StatusText.Context(.needsAttention, accounts: [(onlyHere, "a", "Ana")])
        #expect(StatusText.detail(.needsAttention, progress: nil, context: one) == "1 file only on this Mac")
        let two = StatusText.Context(.needsAttention, accounts: [(onlyHere, "a", "Ana"), (onlyHere, "b", "Team")])
        #expect(StatusText.detail(.needsAttention, progress: nil, context: two) == "2 files only on this Mac")
        #expect(StatusText.detail(.needsAttention, progress: nil) == nil)
    }

    static let counted: [(Int, String, String, String?, String?)] = [
        (0, "0 Items Not Synced", "0 Files Only on This Mac", nil, nil),
        (1, "1 Item Not Synced", "1 File Only on This Mac", "1 file waiting to upload", "1 file only on this Mac"),
        (2, "2 Items Not Synced", "2 Files Only on This Mac", "2 files waiting to upload", "2 files only on this Mac"),
    ]

    @Test(arguments: counted)
    func everyCountIsInTheRightNumber(row: (Int, String, String, String?, String?)) {
        let (count, items, files, waiting, onlyHere) = row
        #expect(StatusText.title(.notSynced(count)) == items)
        #expect(StatusText.title(.onlyOnThisMac(count)) == files)
        var context = StatusText.Context()
        context.itemsWaitingForSpace = count
        context.filesOnlyHere = count
        #expect(StatusText.detail(.storageFull, progress: nil, context: context) == waiting)
        #expect(StatusText.detail(.needsAttention, progress: nil, context: context) == onlyHere)
        let left = StatusText.detail(.syncing, progress: TransferProgress(completedBytes: 0, totalBytes: 5, fileCount: count))
        #expect(left == ["5 bytes left", "1 file, 5 bytes left", "2 files, 5 bytes left"][count])
    }

    @Test func theRowOpensWhatHelps() {
        #expect(StatusText.destination(.folderOff) == .systemSettings)
        #expect(StatusText.title(.folderMissing) == "No Folder in Finder")
        #expect(StatusText.destination(.folderMissing) == .nothing)
        #expect(StatusText.detail(.folderMissing, progress: nil) == "Quit the app and open it again to add it.")
        #expect(StatusText.destination(.signInRequired) == .signIn)
        #expect(StatusText.destination(.noAccount) == .addAccount)
        #expect(StatusText.destination(.notSynced(1)) == .activity)
        #expect(StatusText.tint(.upToDate) == .green)
        #expect(StatusText.rowSymbol(.upToDate) == "checkmark.circle.fill")
    }

    @Test func upToDateSaysWhenTheLastChangeWas() {
        let now = Date(timeIntervalSinceReferenceDate: 0)
        var context = StatusText.Context()
        #expect(StatusText.detail(.upToDate, progress: nil, context: context, now: now) == nil)
        context.lastChange = now.addingTimeInterval(-120)
        #expect(StatusText.detail(.upToDate, progress: nil, context: context, now: now) == "Last change 2 minutes ago")
    }

    @Test func theSignInWindowIsTitledAfterWhatItDoes() {
        #expect(StatusText.addAccountTitle(isSigningIn: false) == "Add Account")
        #expect(StatusText.addAccountTitle(isSigningIn: true) == "Sign In Again")
    }
}
