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
        case remove, rebuild, cancel, openSystemSettings, openFinder, showInFinder, done, ok

        public var title: String {
            switch self {
                case .remove: "Remove Account"
                case .rebuild: "Rebuild"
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

    /// - Parameter isServerSilent: The server did not say whether it ordered a wipe.
    public static func confirmation(
        name: String, server: String, folder: FolderState, isServerSilent: Bool = false
    ) -> RemovalPrompt {
        let silence = isServerSilent
            ? "\n\nYour server did not answer. If it ordered this account wiped, it is not told, and changes that were not uploaded are kept."
            : ""
        let isFolderEnabled = folder == .on
        if folder == .missing {
            return RemovalPrompt(
                title: "Remove the account “\(name) — \(server)”?",
                message: "Your files stay on the server. This account has no folder in Finder." + silence,
                buttons: [.remove, .cancel]
            )
        }
        var message = "Your files stay on the server. Files and edits that were not uploaded are saved to a folder on this Mac. Deletions, renames and moves that did not reach the server are not carried out there. Downloaded copies of other files are removed from this Mac."
        if !isFolderEnabled {
            message += "\n\nThe folder is turned off, so links and empty folders in it cannot be checked and can be lost. Turn it on first to keep them."
        }
        return RemovalPrompt(
            title: "Remove the account “\(name) — \(server)”?",
            message: message + silence,
            buttons: isFolderEnabled ? [.remove, .cancel] : [.openSystemSettings, .openFinder, .remove, .cancel]
        )
    }

    /// Before the account's folder in Finder is replaced by a new one.
    public static func rebuild(name: String, server: String) -> RemovalPrompt {
        RemovalPrompt(
            title: "Rebuild the Finder folder of “\(name) — \(server)”?",
            message: "Your files stay on the server. Files and edits that were not uploaded are saved to a folder on this Mac. Deletions, renames and moves that did not reach the server are not carried out there. Downloaded copies of other files are removed from this Mac. What you keep downloaded has to be chosen again.",
            buttons: [.rebuild, .cancel]
        )
    }

    /// - Parameters:
    ///   - location: Where what could be put in its place is, if anything.
    ///   - separateItems: Where the rest is that could be kept, which `problem` names.
    public static func rebuiltIncompletely(_ problem: String, preserved location: URL?, separateItems: URL?) -> RemovalPrompt {
        var message = "The Finder folder was rebuilt, but not everything could be kept in its place. \(problem)"
        if let location {
            message += " What could be is in “\(location.path(percentEncoded: false))”. \(PreservedFiles.hiddenFilesNote)"
        }
        let buttons: [Button] = (location ?? separateItems) == nil ? [.ok] : [.showInFinder, .done]
        return RemovalPrompt(title: "Rebuild Finder Folder", message: message, buttons: buttons)
    }

    /// - Parameter location: Where files were kept, if the rebuild got that far.
    public static func rebuildFailed(_ error: String, preserved location: URL?) -> RemovalPrompt {
        var message = error
        if let location {
            if !error.contains(location.path(percentEncoded: false)) { message += " " + place(location, holdsNoFiles: false) }
            message += " " + PreservedFiles.hiddenFilesNote
        }
        return RemovalPrompt(title: "Rebuild Finder Folder", message: message, buttons: location == nil ? [.ok] : [.showInFinder, .done])
    }

    /// Before an account is removed whose wipe the server has already ordered.
    public static func wipeAhead(name: String, server: String, keepsChanges: Bool) -> RemovalPrompt {
        let changes = keepsChanges
            ? "Files and edits that were not uploaded are saved to a folder on this Mac. Deletions, renames and moves that did not reach the server are not carried out there."
            : "Files and edits that were not uploaded are erased and cannot be recovered."
        return RemovalPrompt(
            title: "Your server ordered “\(name) — \(server)” to be wiped",
            message: "Bruma removes this account from this Mac now. \(changes)",
            buttons: [.ok]
        )
    }

    /// What there is to say once a wipe removed the account from this Mac.
    public static func wiped(
        name: String, server: String, keptChanges: Bool, outcome: PendingWipe.Outcome?, isReported: Bool = true,
        followsDamagedList: Bool = false
    ) -> String {
        var sentences = ["Your server ordered the account “\(name) — \(server)” to be wiped from this Mac. Its folder in Finder was removed."]
        if followsDamagedList {
            sentences.append("Bruma’s list of wipes was damaged, so it did not erase files that were not uploaded, whatever the setting says.")
        }
        if !keptChanges {
            sentences.append("Files and edits that were not yet uploaded were erased with it.")
        } else if let outcome {
            if let preserved = outcome.preserved {
                sentences.append("\(place(preserved, holdsNoFiles: outcome.holdsNoFiles)) \(PreservedFiles.hiddenFilesNote)")
            } else if !outcome.isLocationUnknown {
                sentences.append("macOS returned no folder of files that were not uploaded.")
            }
            if let problem = outcome.problem { sentences.append(problem) }
            sentences.append("Deletions, renames and moves that did not reach the server were not carried out there.")
        } else {
            sentences.append("Bruma does not know whether files that were not uploaded were kept. Look for a folder of this account in ~/Library/CloudStorage.")
        }
        if !isReported {
            sentences.append("The server was not told that the wipe is done, because a copy of the app password may be left on this Mac.")
        }
        return sentences.joined(separator: " ")
    }

    public static func wipeNotice(_ message: String, location: URL?) -> RemovalPrompt {
        RemovalPrompt(
            title: "Account removed by your server", message: message,
            buttons: location == nil ? [.ok] : [.showInFinder, .done]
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
