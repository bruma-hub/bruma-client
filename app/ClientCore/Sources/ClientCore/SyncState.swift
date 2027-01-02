// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What the engine of one folder last reported.
public enum EngineActivity: Sendable {
    case unknown, idle, syncing, failed

    public init?(report: String) {
        switch report {
            case "SYNC_STARTED": self = .syncing
            case "SYNC_FINISHED": self = .idle
            case "SYNC_FAILED": self = .failed
            default: return nil
        }
    }
}

/// What the engine of one folder says about the items the user keeps downloaded.
public enum KeptDownloads: Equatable, Sendable {
    /// A kept folder is not listed to the end, so no count is known.
    case checking
    /// With the number of files whose current contents are not on this Mac.
    case missing(Int)
    /// Some folder cannot be read, so the number of files is only what is known.
    case unreadable(Int)
    case complete
}

public struct AccountStatus: Equatable, Sendable {
    public var isFolderEnabled, needsSignIn: Bool
    public var serverError: ServerError?
    public var engine: EngineActivity
    public var problems: [SyncProblem]
    /// How many more there are.
    public var unlistedProblems: Int
    /// The number of items not synced is not known to be right.
    public var isTotalUnknown: Bool
    /// The identifiers of the items with a question that are no problem because of it.
    public var askedItems: Set<String>
    /// The identifiers of the items whose upload waits, which are not synced even without a problem.
    public var waitingUploads: Set<String>
    /// How many files the user keeps from being uploaded.
    public var onlyHere: Int
    /// Nothing is synced while there is one.
    public var databaseProblem: DatabaseProblem?
    /// macOS has not finished offering the items of the folder again, and changes can wait for that.
    public var isAwaitingImport: Bool
    /// False if Finder has no folder for the account at all.
    public var hasFolder: Bool
    /// Nil if nothing is kept, or the engine did not say.
    public var kept: KeptDownloads?
    /// Changes on the server can be waiting that this Mac has not read.
    public var hasUnreadChanges: Bool
    /// The engine holds every change back, as the user asked.
    public var isPaused: Bool
    /// What macOS lists as waiting; nil before it did.
    public var pendingItems: PendingItems?

    /// The items which the pause holds back and a cut list leaves out. ``unlistedProblems`` does not count them.
    public var heldBeyondList: Set<String>

    /// How many files wait while syncing is paused; nil if that is not known.
    public var filesWaiting: Int? {
        guard isPaused, let pendingItems, pendingItems.isComplete, unlistedProblems == 0 else { return nil }
        // macOS does not list new files and deletions, which the engine refused.
        let held = problems.filter(\.isHeldByPause).map(\.id)
        return pendingItems.waitingFiles.union(held).union(heldBeyondList).subtracting(pendingItems.folders).count
    }

    /// Whether the server does not answer as it should, which is why some items wait.
    public var isWaitingForServer: Bool {
        switch serverError {
            case .unreachable, .unavailable, .unexpectedResponse, .throttled, .insecureRedirect, .termsRequired, .unsupportedVersion: true
            case nil, .cancelled, .unauthorized: false
        }
    }

    /// That everything is here is only said while changes on the server are known.
    public var claimedKept: KeptDownloads? {
        guard kept == .complete, serverError != nil || hasUnreadChanges || isAwaitingImport || engine == .unknown else { return kept }
        return .checking
    }

    public init(
        isFolderEnabled: Bool, needsSignIn: Bool = false, serverError: ServerError? = nil,
        engine: EngineActivity = .unknown, problems: [SyncProblem] = [], unlistedProblems: Int = 0, isTotalUnknown: Bool = false,
        askedItems: Set<String> = [], waitingUploads: Set<String> = [], onlyHere: Int = 0, databaseProblem: DatabaseProblem? = nil,
        isAwaitingImport: Bool = false, hasFolder: Bool = true, kept: KeptDownloads? = nil, hasUnreadChanges: Bool = false,
        isPaused: Bool = false, pendingItems: PendingItems? = nil, heldBeyondList: Set<String> = []
    ) {
        self.isPaused = isPaused
        self.pendingItems = pendingItems
        self.heldBeyondList = heldBeyondList
        self.kept = kept
        self.hasUnreadChanges = hasUnreadChanges
        self.hasFolder = hasFolder
        self.isFolderEnabled = isFolderEnabled
        self.needsSignIn = needsSignIn
        self.serverError = serverError
        self.engine = engine
        self.problems = problems
        self.unlistedProblems = unlistedProblems
        self.isTotalUnknown = isTotalUnknown
        self.askedItems = askedItems
        self.waitingUploads = waitingUploads
        self.onlyHere = onlyHere
        self.databaseProblem = databaseProblem
        self.isAwaitingImport = isAwaitingImport
    }
}

public enum SyncState: Equatable, Sendable {
    case noAccount, folderOff, signInRequired, storageFull
    /// Finder has no folder for the account, so there is nothing to turn on.
    case folderMissing
    /// The account is not synced until the user answers. `AccountStatus.databaseProblem` has the text and the choices.
    case databaseProblem
    /// With the number of items, if it is known. The ones with a question count too.
    case notSynced(Int?)
    /// The user paused syncing.
    case paused
    case offline, serverUnavailable
    /// The server limits attempts and is asked again later.
    case serverThrottling
    case termsRequired
    /// With the major version of the server.
    case serverUnsupported(Int)
    /// macOS has not finished offering the items again. Nothing tells when it will.
    case waitingForMacOS
    case connecting, syncing
    /// Everything else is synced, but what is kept downloaded is not all known yet.
    case checkingDownloads
    /// With the number of kept files that are not on this Mac.
    case downloadsLeft(Int)
    /// Everything else is synced. With the number of files whose upload the user canceled.
    case onlyOnThisMac(Int)
    /// Something waits for the user that no account's status says.
    case needsAttention
    case upToDate

    public static func of(_ status: AccountStatus) -> SyncState {
        if !status.hasFolder { return .folderMissing }
        if !status.isFolderEnabled { return .folderOff }
        if status.needsSignIn || status.serverError == .unauthorized { return .signInRequired }
        if status.serverError == .termsRequired { return .termsRequired }
        if case let .unsupportedVersion(version) = status.serverError { return .serverUnsupported(version) }
        if status.databaseProblem != nil { return .databaseProblem }
        if status.problems.contains(where: \.isQuota) { return .storageFull }
        // Held changes wait like those for a server that does not answer.
        let isWaiting = status.isPaused || status.isWaitingForServer
        let problems = status.problems.filter { !$0.isReading && !(isWaiting && $0.waitsForServer) }
        // A waiting upload can be among the failures a cut list leaves out.
        let waiting = status.unlistedProblems == 0 && !isWaiting ? status.waitingUploads : []
        let otherItems = status.askedItems.union(waiting).subtracting(problems.compactMap(\.itemIdentifier))
        let itemCount = problems.count + status.unlistedProblems + otherItems.count
        // Which of the failures a cut list leaves out only wait for the server is not known.
        if itemCount > 0 { return .notSynced(status.isTotalUnknown || isWaiting && status.unlistedProblems > 0 ? nil : itemCount) }
        if status.engine == .failed { return .notSynced(nil) }
        if status.isPaused { return .paused }
        switch status.serverError {
            case .unreachable: return .offline
            case .unavailable, .unexpectedResponse, .insecureRedirect: return .serverUnavailable
            case .throttled: return .serverThrottling
            case .termsRequired: return .termsRequired
            case let .unsupportedVersion(version): return .serverUnsupported(version)
            // A cancelled check says nothing about the server.
            case nil, .cancelled, .unauthorized: break
        }
        if !status.problems.isEmpty { return .notSynced(nil) }
        if status.isAwaitingImport { return status.onlyHere > 0 ? .onlyOnThisMac(status.onlyHere) : .waitingForMacOS }
        return switch status.engine {
            case .unknown, .failed: .connecting
            case .syncing: .syncing
            case .idle: status.onlyHere > 0 ? .onlyOnThisMac(status.onlyHere) : keptState(status.claimedKept)
        }
    }

    private static func keptState(_ kept: KeptDownloads?) -> SyncState {
        switch kept {
            case .checking: .checkingDownloads
            case let .missing(files): .downloadsLeft(files)
            // The folder is also listed as a problem, unless the list is cut.
            case let .unreadable(files): files > 0 ? .downloadsLeft(files) : .notSynced(nil)
            case .complete, nil: .upToDate
        }
    }

    /// The most urgent state. Items that are not synced, or only on this Mac, are counted across all accounts.
    ///
    /// - Parameter needsAttention: Then the answer is never that all is well, nor only that files are on this Mac.
    public static func overall(_ statuses: [AccountStatus], needsAttention: Bool = false) -> SyncState {
        let states = statuses.map(of) + (needsAttention ? [.needsAttention] : [])
        guard var first = states.min(by: { $0.priority < $1.priority }) else { return .noAccount }
        // Waiting outranks an account that syncs, but never what the user has to see.
        if first == .waitingForMacOS, let wanted = states.filter(\.wantsTheUser).min(by: { $0.priority < $1.priority }) { first = wanted }
        if case .onlyOnThisMac = first {
            return .onlyOnThisMac(statuses.map(\.onlyHere).reduce(0, +))
        }
        if case .downloadsLeft = first {
            var files = 0
            for case let .downloadsLeft(count) in states { files += count }
            return .downloadsLeft(files)
        }
        guard case .notSynced = first else { return first }
        var count = 0
        for case let .notSynced(items) in states {
            guard let items else { return .notSynced(nil) }
            count += items
        }
        return .notSynced(count)
    }

    private var wantsTheUser: Bool {
        if case .onlyOnThisMac = self { return true }
        return self == .needsAttention
    }

    private var priority: Int {
        switch self {
            case .folderOff: 0
            case .folderMissing: 1
            case .signInRequired: 2
            case .termsRequired: 3
            case .serverUnsupported: 4
            case .databaseProblem: 5
            case .storageFull: 6
            case .notSynced: 7
            case .paused: 8
            case .offline: 9
            case .serverUnavailable: 10
            case .serverThrottling: 11
            case .waitingForMacOS: 12
            case .connecting: 13
            case .syncing: 14
            case .needsAttention: 15
            case .onlyOnThisMac: 16
            case .checkingDownloads: 17
            case .downloadsLeft: 18
            case .upToDate: 19
            case .noAccount: 20
        }
    }
}

public struct TransferProgress: Equatable, Sendable {
    public var completedBytes, totalBytes: Int64
    /// The files that are left, if macOS counts them.
    public var fileCount: Int?

    public init(completedBytes: Int64, totalBytes: Int64, fileCount: Int?) {
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.fileCount = fileCount
    }

    /// Nil when nothing is being transferred.
    public init?(_ progress: Progress) {
        guard !progress.isFinished, !progress.isIndeterminate else { return nil }
        completedBytes = progress.completedUnitCount
        totalBytes = progress.totalUnitCount
        if let total = progress.fileTotalCount { fileCount = max(0, total - (progress.fileCompletedCount ?? 0)) }
    }

    /// Without a file count if one part lacks it.
    public static func total(_ parts: [TransferProgress]) -> TransferProgress? {
        guard var total = parts.first else { return nil }
        for part in parts.dropFirst() {
            total.completedBytes += part.completedBytes
            total.totalBytes += part.totalBytes
            total.fileCount = total.fileCount.flatMap { count in part.fileCount.map { count + $0 } }
        }
        return total
    }
}
