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
        (.offline, "Offline", "wifi.slash"),
        (.serverUnavailable, "Offline", "wifi.slash"),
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
}
