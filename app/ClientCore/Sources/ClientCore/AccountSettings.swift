// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What macOS has of an account's folder in Finder.
public enum FolderState: Sendable { case on, off, missing }

extension Account {
    /// The name, with what tells it apart from another account that would look the same in a list.
    public func listName(among accounts: [Account]) -> String {
        let others = accounts.filter { $0.id != id && $0.displayName == displayName }
        if others.isEmpty { return displayName }
        if !others.contains(where: { $0.userID == userID }) { return "\(displayName) (\(userID))" }
        if !others.contains(where: { $0.serverLabel == serverLabel }) { return "\(displayName) (\(serverLabel))" }
        return "\(displayName) (\(userID), \(serverLabel))"
    }

    /// The same where the server is shown beside it.
    public func dialogName(among accounts: [Account]) -> String {
        let isShared = accounts.contains { $0.id != id && $0.displayName == displayName && $0.serverLabel == serverLabel }
        return isShared ? "\(displayName) (\(userID))" : displayName
    }
}

/// What the status row of Settings offers when the account needs the user.
public enum AccountButton: Sendable {
    case signIn, openSystemSettings, openFinder, showQuestion

    public var title: String {
        switch self {
            case .signIn: "Sign In Again…"
            case .openSystemSettings: "Open System Settings…"
            case .openFinder: "Open Finder"
            case .showQuestion: "Show in Sync Activity"
        }
    }

    public static func offered(in state: SyncState) -> [AccountButton] {
        switch state {
            case .signInRequired: [.signIn]
            // A folder that was never turned on is turned on in Finder.
            case .folderOff: [.openSystemSettings, .openFinder]
            case .databaseProblem, .needsAttention: [.showQuestion]
            default: []
        }
    }
}

/// What is asked or said when an account is removed.
public struct RemovalPrompt: Equatable, Sendable {
    public enum Button: Sendable {
        case remove, cancel, openSystemSettings, openFinder, showInFinder, done, ok

        public var title: String {
            switch self {
                case .remove: "Remove Account"
                case .cancel: "Cancel"
                case .openSystemSettings: "Open System Settings…"
                case .openFinder: "Open Finder"
                case .showInFinder: "Show in Finder"
                case .done: "Done"
                case .ok: "OK"
            }
        }
    }

    public let title, message: String
    /// The first one is where the alert puts its main button.
    public let buttons: [Button]

    public static func confirmation(name: String, server: String, folder: FolderState) -> RemovalPrompt {
        let isFolderEnabled = folder == .on
        if folder == .missing {
            return RemovalPrompt(
                title: "Remove the account “\(name) — \(server)”?",
                message: "Your files stay on the server. This account has no folder in Finder.",
                buttons: [.remove, .cancel]
            )
        }
        var message = "Your files stay on the server. Files and edits that were not uploaded are saved to a folder on this Mac. Deletions, renames and moves that did not reach the server are not carried out there. Downloaded copies of other files are removed from this Mac."
        if !isFolderEnabled {
            message += "\n\nThe folder is turned off, so links and empty folders in it cannot be checked and can be lost. Turn it on first to keep them."
        }
        return RemovalPrompt(
            title: "Remove the account “\(name) — \(server)”?",
            message: message,
            buttons: isFolderEnabled ? [.remove, .cancel] : [.openSystemSettings, .openFinder, .remove, .cancel]
        )
    }

    public static func preserved(in location: URL, holdsNoFiles: Bool = false) -> RemovalPrompt {
        RemovalPrompt(
            title: "Some changes were not uploaded",
            message: "\(place(location, holdsNoFiles: holdsNoFiles)) \(PreservedFiles.hiddenFilesNote)",
            buttons: [.showInFinder, .done]
        )
    }

    /// - Parameters:
    ///   - isRemoved: Whether the account is gone although something failed.
    ///   - location: Where the removal kept files, if it got that far.
    public static func failed(
        _ error: String, isRemoved: Bool, preserved location: URL?, holdsNoFiles: Bool = false
    ) -> RemovalPrompt {
        var message = error
        if let location {
            if !error.contains(location.path(percentEncoded: false)) { message += " " + place(location, holdsNoFiles: holdsNoFiles) }
            message += " " + PreservedFiles.hiddenFilesNote
        }
        let outcome = isRemoved ? "The account was removed" : "The account was not removed"
        return RemovalPrompt(
            // Most errors begin with the outcome, which is then not said twice.
            title: error.hasPrefix(outcome) ? "Remove Account" : outcome,
            message: message,
            buttons: location == nil ? [.ok] : [.showInFinder, .done]
        )
    }

    private static func place(_ location: URL, holdsNoFiles: Bool) -> String {
        let what = holdsNoFiles ? "Links and empty folders" : "Files and edits"
        return "\(what) that were not uploaded are in “\(location.path(percentEncoded: false))”."
    }
}
