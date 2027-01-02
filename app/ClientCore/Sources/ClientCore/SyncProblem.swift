// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import FileProvider
import Foundation

/// An item that is not synced, and why, in words for the user.
public struct SyncProblem: Identifiable, Hashable, Sendable {
    /// Relative to the account's folder.
    public let path: String
    public let name, reason: String
    /// The server has no room for the item.
    public let isQuota: Bool
    /// macOS tries the item again only once it is told that the server answers.
    public let waitsForServer: Bool
    /// The server refused the password for it. macOS tries it again only once it is told that the sign-in works.
    public let isRefusedLogin: Bool
    /// The server could not be read. Nothing on this Mac waits to be synced.
    public let isReading: Bool
    /// Trying again does not help before somebody changes something.
    public let waitsForUser: Bool
    /// Nil if it is not known, or no single item is meant.
    public let itemIdentifier: String?
    public var id: String { itemIdentifier ?? path }
    /// While syncing is paused, such a problem is a change that is held back, not an error.
    public var isHeldByPause: Bool { waitsForServer && !isReading }

    public init(
        path: String, name: String, reason: String, isQuota: Bool = false, waitsForServer: Bool = false,
        isReading: Bool = false, itemIdentifier: String? = nil, isRefusedLogin: Bool = false,
        waitsForUser: Bool = false
    ) {
        self.waitsForUser = waitsForUser
        self.isRefusedLogin = isRefusedLogin
        self.path = String(path.trimmingPrefix("/"))
        self.name = name
        self.reason = reason
        self.isQuota = isQuota
        self.waitsForServer = waitsForServer
        self.isReading = isReading
        self.itemIdentifier = itemIdentifier
    }

    /// - Parameter name: Empty if no single item is meant.
    public init(path: String, name: String, failure: SyncFailure, isReading: Bool = false, itemIdentifier: String? = nil) {
        self.init(
            path: path, name: name.isEmpty ? (isReading ? "Changes on the server" : "An item") : name,
            reason: isReading ? failure.reasonForReading : failure.reason(for: name),
            isQuota: failure == .storageFull, waitsForServer: failure == .serverUnreachable, isReading: isReading,
            itemIdentifier: itemIdentifier, isRefusedLogin: failure == .signInRequired, waitsForUser: !failure.canEndByWaiting
        )
    }

    /// Nil if the item stays on this Mac on purpose.
    public init?(path: String, name: String, error: any Error, itemIdentifier: String? = nil) {
        guard let failure = SyncFailure(error) else { return nil }
        self.init(path: path, name: name, failure: failure, itemIdentifier: itemIdentifier)
    }
}

/// Why something is not synced.
public enum SyncFailure: Sendable, CaseIterable {
    case storageFull, serverUnreachable, signInRequired, notPermitted, inTrash, neverUploaded, neverDownloaded, refused, unconfirmedUpload, deletedOnServer, folderKeptBack, nameTaken, missing, diskFull, temporary, lockedByOthers, lockedByApp, locked

    fileprivate init?(_ error: any Error) {
        let errors = Array(sequence(first: error as NSError) { $0.userInfo[NSUnderlyingErrorKey] as? NSError })
        let codes = errors.compactMap { ($0 as? NSFileProviderError)?.code }
        let cocoaCodes = errors.compactMap { ($0 as? CocoaError)?.code }

        if codes.contains(.excludedFromSync) { return nil }
        // The user canceled the upload.
        if codes.contains(.cannotSynchronize), cocoaCodes.contains(.userCancelled) { return nil }
        self = if codes.contains(.insufficientQuota) {
            .storageFull
        } else if codes.contains(.notAuthenticated) {
            .signInRequired
        } else if codes.contains(.serverUnreachable) {
            .serverUnreachable
        } else if codes.contains(.filenameCollision) {
            .nameTaken
        } else if codes.contains(.noSuchItem) {
            .missing
        } else if codes.contains(.cannotSynchronize) {
            // The engine marks its own reasons this way.
            if cocoaCodes.contains(.fileWriteNoPermission) {
                .notPermitted
            } else if cocoaCodes.contains(.fileWriteVolumeReadOnly) {
                .inTrash
            } else if cocoaCodes.contains(.fileReadNoSuchFile) {
                .neverDownloaded
            } else if cocoaCodes.contains(.fileWriteFileExists) {
                .unconfirmedUpload
            } else if cocoaCodes.contains(.fileNoSuchFile) {
                .deletedOnServer
            } else if cocoaCodes.contains(.fileWriteInvalidFileName) {
                .folderKeptBack
            } else {
                .refused
            }
        } else if cocoaCodes.contains(.fileWriteOutOfSpace) {
            .diskFull
        } else {
            .temporary
        }
    }

    /// As a problem report names it.
    var plainName: String {
        switch self {
            case .storageFull: "server storage full"
            case .serverUnreachable: "server unreachable"
            case .signInRequired: "sign-in required"
            case .notPermitted: "not permitted"
            case .inTrash: "in the Trash"
            case .neverUploaded: "never uploaded"
            case .neverDownloaded: "never downloaded"
            case .refused: "refused by the server"
            case .unconfirmedUpload: "upload not confirmed"
            case .deletedOnServer: "deleted on the server"
            case .folderKeptBack: "folder not uploaded"
            case .nameTaken: "name already taken"
            case .missing: "missing"
            case .diskFull: "disk full"
            case .temporary: "temporary"
            case .lockedByOthers: "locked by someone else"
            case .lockedByApp: "open in an app"
            case .locked: "locked"
        }
    }

    /// Whether the same request can succeed later although nobody changed the item or a permission.
    public var canEndByWaiting: Bool {
        switch self {
            case .serverUnreachable, .signInRequired, .diskFull, .temporary, .lockedByOthers, .lockedByApp, .locked: true
            case .storageFull, .notPermitted, .inTrash, .neverUploaded, .neverDownloaded, .refused, .unconfirmedUpload, .deletedOnServer, .folderKeptBack, .nameTaken, .missing: false
        }
    }

    /// - Parameter name: Empty if it is not known.
    func reason(for name: String) -> String {
        switch self {
            case .storageFull: "There is not enough storage on the server."
            case .serverUnreachable: "The server could not be reached or did not answer correctly. Bruma will try again."
            case .signInRequired: "Sign in again to sync this item."
            case .notPermitted: "You don’t have permission to change this item on the server."
            case .inTrash: "This item is in the Trash. Restore it to sync your changes."
            case .neverUploaded: "This file was never uploaded. Restore its folder to upload it."
            case .neverDownloaded: "This item cannot be restored. The server no longer has it, and its contents are not on this Mac."
            case .refused: "This item could not be synced. Change it or try again."
            case .unconfirmedUpload: "The upload of \(name.isEmpty ? "this item" : "“\(name)”") couldn’t be confirmed. The server may or may not have it."
            case .deletedOnServer: "This item was deleted on the server. Your changes are only on this Mac."
            case .folderKeptBack: "Its folder stays only on this Mac because of an ignored pattern, so the server still has this item where it was. Move it out of that folder."
            case .nameTaken: "Another item on the server has the same name."
            case .missing: "This item or its folder is no longer on the server."
            case .diskFull: "There is not enough free space on this Mac. Uploading a large file needs 500 MB free, and its size more if it is on another disk."
            case .temporary: "This item could not be synced yet. macOS will try again."
            case .lockedByOthers: "Someone else has locked this file on the server."
            case .lockedByApp: "This file is open in an app. Bruma will try again once it is closed."
            case .locked: "This file is locked on the server. Bruma will try again."
        }
    }

    var reasonForReading: String {
        switch self {
            case .notPermitted: "You don’t have permission to open this on the server."
            // The one kind of reading which is not tried again.
            case .neverDownloaded: "This cannot be opened. The server no longer has it, and it is not on this Mac."
            case .inTrash, .neverUploaded, .refused, .unconfirmedUpload, .deletedOnServer, .folderKeptBack, .nameTaken, .diskFull, .temporary, .lockedByOthers, .lockedByApp, .locked: "This could not be read yet. Bruma will try again."
            case .storageFull, .serverUnreachable, .signInRequired, .missing: reason(for: "")
        }
    }
}

/// What macOS says about the items of one folder that still wait to be synced.
public struct PendingItems: Equatable, Sendable {
    /// Those that wait because of an error.
    public let problems: [SyncProblem]
    /// False if more items wait than macOS lists.
    public let isComplete: Bool
    /// The identifiers of all that waits, with or without an error.
    public var waitingFiles: Set<String>
    /// The identifiers among them that are folders.
    public let folders: Set<String>

    public init(problems: [SyncProblem], isComplete: Bool, waitingFiles: Set<String> = [], folders: Set<String> = []) {
        self.problems = problems
        self.isComplete = isComplete
        self.waitingFiles = waitingFiles
        self.folders = folders
    }
}

/// The items that macOS lists with an error, each once.
public struct ProblemList: Equatable, Sendable {
    private var listed: [SyncProblem] = []

    public init() {}

    /// Together with the ones the engine knows. macOS lists only items the engine already has, so new files are missing
    /// from its list.
    ///
    /// - Parameter canceled: The items whose upload the user canceled. macOS lists their last error until it offers them
    ///   again. What the engine reports about them is another failure.
    public func items(and reported: [SyncProblem], canceled: Set<String> = []) -> [SyncProblem] {
        Self.merging(listed.filter { $0.itemIdentifier.map(canceled.contains) != true }, reported)
    }

    /// Only a complete list proves that a problem is gone.
    public mutating func update(with pending: PendingItems) {
        listed = Self.merging(pending.isComplete ? [] : listed, pending.problems)
    }

    private static func merging(_ earlier: [SyncProblem], _ later: [SyncProblem]) -> [SyncProblem] {
        var merged = earlier
        var index = ProblemIndex()
        for (position, problem) in earlier.enumerated() { index.add(problem, at: position) }
        for problem in later {
            if let position = index.candidates(for: problem).compactMap({ $0.min() }).min() {
                // That a folder cannot be read must not hide that it was not uploaded.
                if merged[position].isReading || !problem.isReading {
                    index.remove(merged[position], at: position)
                    index.add(problem, at: position)
                    merged[position] = problem
                }
            } else {
                index.add(problem, at: merged.count)
                merged.append(problem)
            }
        }
        return merged
    }
}

/// Finds the problems of one item without comparing all of them. Two identifiers decide, else the paths, because an item can
/// have another path for macOS than for the engine, as in the Trash.
struct ProblemIndex {
    private var identified: [String: Set<Int>] = [:]
    private var unidentified: [String: Set<Int>] = [:]
    private var paths: [String: Set<Int>] = [:]

    mutating func add(_ problem: SyncProblem, at position: Int) {
        if let identifier = problem.itemIdentifier {
            identified[identifier, default: []].insert(position)
        } else {
            unidentified[problem.path, default: []].insert(position)
        }
        paths[problem.path, default: []].insert(position)
    }

    mutating func remove(_ problem: SyncProblem, at position: Int) {
        if let identifier = problem.itemIdentifier {
            identified[identifier]?.remove(position)
        } else {
            unidentified[problem.path]?.remove(position)
        }
        paths[problem.path]?.remove(position)
    }

    /// The positions of all problems of the same item.
    func candidates(for problem: SyncProblem) -> [Set<Int>] {
        guard let identifier = problem.itemIdentifier else { return [paths[problem.path] ?? []] }
        return [identified[identifier] ?? [], unidentified[problem.path] ?? []]
    }
}
