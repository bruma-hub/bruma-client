// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public extension Int {
    /// With the thousands marked as in English, which the interface is in.
    var grouped: String { formatted(.number.locale(Locale(identifier: "en_US"))) }
}

/// How a state is shown.
public enum StatusText {
    public enum Tint: Sendable { case secondary, accent, green, yellow }

    /// What the status row opens.
    public enum Destination: Sendable { case activity, systemSettings, signIn, addAccount, nothing }

    /// What the detail line needs besides the state.
    public struct Context: Sendable {
        /// Of the account that is in the state.
        public var server: String?
        public var itemsWaitingForSpace = 0
        public var filesOnlyHere = 0
        public var isEverythingElseSynced = false
        /// What is wrong with the database of the first account that has a problem with it.
        public var databaseText: String?
        /// What the detail line of a more urgent state says about the server not answering.
        public var serverNote: String?
        /// How many kept files are still missing, and that this is being checked while there is no count.
        public var downloadsNote, checkingNote: String?
        /// While paused, how many files wait in all accounts; nil if that is not known.
        public var filesWaiting: Int?
        public var lastChange: Date?
        var isOneAccountOfSeveral = false

        public init() {}

        public init(_ state: SyncState, accounts: [(status: AccountStatus, server: String, name: String)]) {
            databaseText = accounts.lazy.compactMap { $0.status.databaseProblem?.text(account: $0.name) }.first
            server = accounts.first { SyncState.of($0.status) == state }?.server
            itemsWaitingForSpace = accounts.map { $0.status.problems.count(where: \.isQuota) }.reduce(0, +)
            filesOnlyHere = accounts.map(\.status.onlyHere).reduce(0, +)
            let rest = accounts.map { account in
                var status = account.status
                status.problems = []
                status.unlistedProblems = 0
                status.askedItems = []
                status.waitingUploads = []
                return (state: SyncState.of(status), server: account.server)
            }
            isEverythingElseSynced = !rest.isEmpty && rest.allSatisfy { account in
                switch account.state {
                    case .upToDate, .onlyOnThisMac: true
                    default: false
                }
            }
            if let silent = rest.first(where: { [.offline, .serverUnavailable, .serverThrottling].contains($0.state) }) {
                var about = Context()
                about.server = silent.server
                about.isOneAccountOfSeveral = accounts.count > 1
                serverNote = StatusText.detail(silent.state, progress: nil, context: about)
            }
            let paused = accounts.filter(\.status.isPaused)
            if !paused.isEmpty {
                isEverythingElseSynced = false
                serverNote = "Syncing is paused"
                let counts = paused.compactMap(\.status.filesWaiting)
                if counts.count == paused.count { filesWaiting = counts.reduce(0, +) }
            }
            let kept = accounts.compactMap(\.status.kept)
            downloadsNote = Self.note(kept)
            checkingNote = kept.contains(.checking) ? "Checking downloads…" : nil
        }

        private static func note(_ kept: [KeptDownloads]) -> String? {
            let files = kept.reduce(0) { sum, kept in
                switch kept {
                    case let .missing(count), let .unreadable(count): sum + count
                    case .checking, .complete: sum
                }
            }
            return files > 0 ? StatusText.kept(.missing(files)) : nil
        }
    }

    private struct Look {
        let title, menuBarSymbol, rowSymbol: String
        let tint: Tint
        var destination = Destination.activity
    }

    private static func look(_ state: SyncState) -> Look {
        let warning = "exclamationmark.triangle.fill"
        let arrows = "arrow.triangle.2.circlepath"
        let signIn = "person.crop.circle.badge.exclamationmark"
        return switch state {
            case .noAccount:
                Look(title: "No Account", menuBarSymbol: "cloud", rowSymbol: "cloud", tint: .secondary, destination: .addAccount)
            case .folderMissing:
                // Nothing in Sync Activity is about it, and there is nothing to turn on.
                Look(title: "No Folder in Finder", menuBarSymbol: "exclamationmark.triangle", rowSymbol: warning, tint: .yellow, destination: .nothing)
            case .folderOff:
                Look(title: "Turned Off in System Settings", menuBarSymbol: "exclamationmark.triangle", rowSymbol: warning, tint: .yellow, destination: .systemSettings)
            case .signInRequired:
                Look(title: "Sign-In Required", menuBarSymbol: signIn, rowSymbol: signIn, tint: .yellow, destination: .signIn)
            case .databaseProblem:
                Look(title: "Account Not Syncing", menuBarSymbol: "exclamationmark.triangle", rowSymbol: warning, tint: .yellow)
            case .needsAttention:
                Look(title: "Needs Attention", menuBarSymbol: "exclamationmark.triangle", rowSymbol: warning, tint: .yellow)
            case .termsRequired:
                Look(title: "Terms of Service", menuBarSymbol: "exclamationmark.triangle", rowSymbol: warning, tint: .yellow)
            case .serverUnsupported:
                Look(title: "Server Not Supported", menuBarSymbol: "exclamationmark.triangle", rowSymbol: warning, tint: .yellow)
            case .storageFull:
                Look(title: "Server Storage Is Full", menuBarSymbol: "externaldrive.badge.exclamationmark", rowSymbol: warning, tint: .yellow)
            case let .notSynced(count):
                Look(
                    title: count.map { $0 == 1 ? "1 Item Not Synced" : "\($0.grouped) Items Not Synced" } ?? "Some Items Not Synced",
                    menuBarSymbol: "exclamationmark.triangle", rowSymbol: warning, tint: .yellow
                )
            case .paused:
                Look(title: "Syncing Paused", menuBarSymbol: "pause.circle", rowSymbol: "pause.circle.fill", tint: .secondary)
            case .offline:
                Look(title: "Offline", menuBarSymbol: "wifi.slash", rowSymbol: "wifi.slash", tint: .secondary)
            case .serverUnavailable:
                Look(title: "Offline", menuBarSymbol: "wifi.slash", rowSymbol: "wifi.slash", tint: .secondary)
            case .serverThrottling:
                Look(title: "Server Is Limiting Attempts", menuBarSymbol: "hourglass", rowSymbol: "hourglass", tint: .secondary)
            case .waitingForMacOS:
                Look(title: "Waiting for macOS", menuBarSymbol: arrows, rowSymbol: "hourglass", tint: .secondary)
            case .connecting:
                Look(title: "Connecting…", menuBarSymbol: arrows, rowSymbol: arrows, tint: .secondary)
            case .syncing:
                Look(title: "Syncing…", menuBarSymbol: arrows, rowSymbol: arrows, tint: .accent)
            case let .onlyOnThisMac(count):
                Look(
                    title: count == 1 ? "1 File Only on This Mac" : "\(count.grouped) Files Only on This Mac",
                    menuBarSymbol: "cloud", rowSymbol: "internaldrive", tint: .secondary
                )
            case .checkingDownloads:
                Look(title: "Checking Downloads…", menuBarSymbol: "cloud", rowSymbol: arrows, tint: .secondary)
            case let .downloadsLeft(count):
                Look(
                    title: count == 1 ? "1 File to Download" : "\(count.grouped) Files to Download",
                    menuBarSymbol: "cloud", rowSymbol: "arrow.down.circle", tint: .secondary
                )
            case .upToDate:
                Look(title: "Up to Date", menuBarSymbol: "cloud", rowSymbol: "checkmark.circle.fill", tint: .green)
        }
    }

    public static func title(_ state: SyncState) -> String { look(state).title }

    /// Of the window that adds an account and signs one in again.
    public static func addAccountTitle(isSigningIn: Bool) -> String { isSigningIn ? "Sign In Again" : "Add Account" }

    /// The value of the account's "Kept Downloaded" row.
    public static func kept(_ kept: KeptDownloads) -> String {
        switch kept {
            case .checking: "Checking…"
            case let .missing(count): count == 1 ? "1 file still to download" : "\(count.grouped) files still to download"
            case .unreadable(0): "Some folders could not be read"
            case let .unreadable(count): "\(Self.kept(.missing(count))); some folders could not be read"
            case .complete: "Everything you keep downloaded is on this Mac"
        }
    }

    /// The one in the menu bar.
    public static func symbol(_ state: SyncState) -> String { look(state).menuBarSymbol }

    public static func rowSymbol(_ state: SyncState) -> String { look(state).rowSymbol }

    public static func tint(_ state: SyncState) -> Tint { look(state).tint }

    public static func destination(_ state: SyncState) -> Destination { look(state).destination }

    /// Whether running transfers are shown below the row, also where a more urgent state hides that something syncs.
    public static func showsTransfers(_ state: SyncState) -> Bool {
        switch state {
            case .syncing, .notSynced, .storageFull, .onlyOnThisMac, .needsAttention, .checkingDownloads, .downloadsLeft: true
            default: false
        }
    }

    public static func detail(_ state: SyncState, progress: TransferProgress?, context: Context = Context(), now: Date = .now) -> String? {
        var kept: String? { context.downloadsNote ?? context.checkingNote }
        // The count of kept files comes before what macOS has in flight, which can be only a part of them.
        var hidden: String? {
            // Beside a server that does not answer, only the count says something.
            if let note = context.serverNote { return lines(note, context.downloadsNote) }
            return context.downloadsNote ?? progress.map { "Still syncing: \(left($0))" } ?? context.checkingNote
        }
        switch state {
            case .syncing, .checkingDownloads:
                return context.downloadsNote ?? progress.map(left)
            // The title has the count.
            case .downloadsLeft:
                return nil
            case .signInRequired:
                return context.server
            // The launch adds a missing folder.
            case .folderMissing:
                return "Quit the app and open it again to add it."
            case .databaseProblem:
                return context.databaseText
            case .waitingForMacOS:
                return lines("macOS has not read the folder again. Changes on this Mac and on the server can wait for that.", kept)
            case .paused:
                guard let count = context.filesWaiting, count > 0 else { return nil }
                return "\(count.grouped) \(count == 1 ? "file" : "files") waiting"
            case .serverUnavailable:
                return context.server.map { "\($0) is not responding" }
            case .termsRequired:
                return context.server.map { "Accept the new terms of \($0) to go on syncing." } ?? "Accept the new terms to go on syncing."
            case let .serverUnsupported(version):
                let needs = "Bruma needs Nextcloud \(ServerVersion.oldestSupported) or later."
                return context.server.map { "\($0) runs Nextcloud \(version). \(needs)" } ?? needs
            case .serverThrottling:
                return context.server.map { "\($0) asks to wait. Bruma will try again." } ?? "Bruma will try again."
            case .offline:
                guard context.isOneAccountOfSeveral, let server = context.server else { return "Changes will sync when you reconnect" }
                return "Changes for \(server) will sync when you reconnect"
            case .storageFull:
                let count = context.itemsWaitingForSpace
                return count == 0 ? hidden : lines("\(count.grouped) \(count == 1 ? "file" : "files") waiting to upload", kept)
            case .needsAttention:
                let count = context.filesOnlyHere
                return count == 0 ? hidden : lines("\(count.grouped) \(count == 1 ? "file" : "files") only on this Mac", kept)
            case .notSynced, .onlyOnThisMac:
                return hidden ?? (context.isEverythingElseSynced ? "Other files are up to date" : nil)
            case .upToDate:
                return context.lastChange.map { "Last change \(age(of: $0, now: now))" }
            default:
                return nil
        }
    }

    private static func lines(_ first: String?, _ second: String?) -> String? {
        let said = [first, second].compactMap(\.self)
        return said.isEmpty ? nil : said.joined(separator: "\n")
    }

    private static func left(_ progress: TransferProgress) -> String {
        let bytes = max(0, progress.totalBytes - progress.completedBytes)
            .formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US")))
        guard let count = progress.fileCount, count > 0 else { return "\(bytes) left" }
        return "\(count.grouped) \(count == 1 ? "file" : "files"), \(bytes) left"
    }
}
