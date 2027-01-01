// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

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

        public init() {}

        public init(_ state: SyncState, accounts: [(status: AccountStatus, server: String, name: String)]) {
            databaseText = accounts.lazy.compactMap { $0.status.databaseProblem?.text(account: $0.name) }.first
            server = accounts.first { SyncState.of($0.status) == state }?.server
            itemsWaitingForSpace = accounts.map { $0.status.problems.count(where: \.isQuota) }.reduce(0, +)
            filesOnlyHere = accounts.map(\.status.onlyHere).reduce(0, +)
            isEverythingElseSynced = !accounts.isEmpty && accounts.allSatisfy { account in
                var rest = account.status
                rest.problems = []
                rest.unlistedProblems = 0
                rest.askedItems = []
                rest.waitingUploads = []
                return switch SyncState.of(rest) {
                    case .upToDate, .onlyOnThisMac: true
                    default: false
                }
            }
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
            case .storageFull:
                Look(title: "Server Storage Is Full", menuBarSymbol: "externaldrive.badge.exclamationmark", rowSymbol: warning, tint: .yellow)
            case let .notSynced(count):
                Look(
                    title: count.map { $0 == 1 ? "1 Item Not Synced" : "\($0) Items Not Synced" } ?? "Some Items Not Synced",
                    menuBarSymbol: "exclamationmark.triangle", rowSymbol: warning, tint: .yellow
                )
            case .offline:
                Look(title: "Offline", menuBarSymbol: "wifi.slash", rowSymbol: "wifi.slash", tint: .secondary)
            case .serverUnavailable:
                Look(title: "Offline", menuBarSymbol: "wifi.slash", rowSymbol: "wifi.slash", tint: .secondary)
            case .waitingForMacOS:
                Look(title: "Waiting for macOS", menuBarSymbol: arrows, rowSymbol: "hourglass", tint: .secondary)
            case .connecting:
                Look(title: "Connecting…", menuBarSymbol: arrows, rowSymbol: arrows, tint: .secondary)
            case .syncing:
                Look(title: "Syncing…", menuBarSymbol: arrows, rowSymbol: arrows, tint: .accent)
            case let .onlyOnThisMac(count):
                Look(
                    title: count == 1 ? "1 File Only on This Mac" : "\(count) Files Only on This Mac",
                    menuBarSymbol: "cloud", rowSymbol: "internaldrive", tint: .secondary
                )
            case .checkingDownloads:
                Look(title: "Checking Downloads…", menuBarSymbol: "cloud", rowSymbol: arrows, tint: .secondary)
            case let .downloadsLeft(count):
                Look(
                    title: count == 1 ? "1 File to Download" : "\(grouped(count)) Files to Download",
                    menuBarSymbol: "cloud", rowSymbol: "arrow.down.circle", tint: .secondary
                )
            case .upToDate:
                Look(title: "Up to Date", menuBarSymbol: "cloud", rowSymbol: "checkmark.circle.fill", tint: .green)
        }
    }

    public static func title(_ state: SyncState) -> String { look(state).title }

    /// The value of the account's "Kept Downloaded" row.
    public static func kept(_ kept: KeptDownloads) -> String {
        switch kept {
            case .checking: "Checking…"
            case let .missing(count): count == 1 ? "1 file still to download" : "\(grouped(count)) files still to download"
            case .unreadable(0): "Some folders could not be read"
            case let .unreadable(count): "\(Self.kept(.missing(count))); some folders could not be read"
            case .complete: "Everything you keep downloaded is on this Mac"
        }
    }

    private static func grouped(_ count: Int) -> String {
        count.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    /// The one in the menu bar.
    public static func symbol(_ state: SyncState) -> String { look(state).menuBarSymbol }

    public static func rowSymbol(_ state: SyncState) -> String { look(state).rowSymbol }

    public static func tint(_ state: SyncState) -> Tint { look(state).tint }

    public static func destination(_ state: SyncState) -> Destination { look(state).destination }

    public static func detail(_ state: SyncState, progress: TransferProgress?, context: Context = Context()) -> String? {
        switch state {
            case .syncing:
                return progress.map(left)
            case .signInRequired:
                return context.server
            // The launch adds a missing folder.
            case .folderMissing:
                return "Quit the app and open it again to add it."
            case .databaseProblem:
                return context.databaseText
            case .waitingForMacOS:
                return "macOS has not read the folder again. Changes on this Mac and on the server can wait for that."
            case .serverUnavailable:
                return context.server.map { "\($0) is not responding" }
            case .offline:
                return "Changes will sync when you reconnect"
            case .storageFull:
                let count = context.itemsWaitingForSpace
                return count == 0 ? nil : "\(count) \(count == 1 ? "file" : "files") waiting to upload"
            case .needsAttention:
                let count = context.filesOnlyHere
                return count == 0 ? nil : "\(count) \(count == 1 ? "file" : "files") only on this Mac"
            case .notSynced, .onlyOnThisMac:
                return context.isEverythingElseSynced ? "Other files are up to date" : nil
            default:
                return nil
        }
    }

    private static func left(_ progress: TransferProgress) -> String {
        let bytes = max(0, progress.totalBytes - progress.completedBytes)
            .formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US")))
        guard let count = progress.fileCount, count > 0 else { return "\(bytes) left" }
        return "\(count) \(count == 1 ? "file" : "files"), \(bytes) left"
    }
}
