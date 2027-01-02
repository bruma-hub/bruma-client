// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

/// What the engine of one folder says failed and did not succeed since, also before it was started.
public struct EngineReport: Equatable, Sendable {
    public let problems: [SyncProblem]
    /// Failed downloads that can still succeed. They are problems too.
    public let waitingDownloads: [QueueItem]
    /// The uploads that do not run and are not done, with or without a problem.
    public let waitingUploads: Set<String>
    /// The ones about held items are problems too.
    public let questions: [Question]
    /// The uploads the user canceled. They are no problems.
    public let onlyHere: [OnlyHere]
    /// Higher than the number of problems if the engine cut the list.
    public let total: Int
    /// False while changes on the server can be waiting that this Mac has not read.
    public let hasReadRemoteChanges: Bool
    /// True while macOS has not finished offering the items of the folder again.
    public let isAwaitingImport: Bool
    /// Nil if the user keeps nothing downloaded.
    public let kept: KeptDownloads?

    /// The items which are not synced or have a question about their versions, each once, also beyond the cut lists.
    public let itemCount: Int
    /// The questions the cut list leaves out.
    public let unlistedQuestions: Int
    /// The waiting items the cut lists leave out.
    public let unlistedWaiting: Int
    /// The items beyond the cut list whose changes all wait for the server.
    public let unlistedWaitingForServer: Set<String>

    /// True if the engine did not say how many items there are, as one of an earlier build.
    public let isTotalUnknown: Bool

    public var isComplete: Bool { problems.count == total }

    /// Whether the engine has items it did not send.
    public var isCut: Bool { !isComplete || unlistedQuestions > 0 }

    /// The items of these problems which were not sent, so that only the engine knows whether ``itemCount`` has them.
    public func unsentItems(of listed: [SyncProblem]) -> [String] {
        let sent = sentItems
        return listed.filter { !$0.isReading }.compactMap(\.itemIdentifier).filter { !sent.contains($0) }
    }

    private var sentItems: Set<String> {
        Set(problems.filter { !$0.isReading }.compactMap(\.itemIdentifier) + questions.map(\.id))
    }

    /// How many items the cut lists leave out and `listed` does not show either.
    ///
    /// - Parameters:
    ///   - listed: These problems merged with the ones macOS lists, which can be among those left out.
    ///   - uncounted: Items which the engine said ``itemCount`` does not have. Any other is taken to be among those.
    public func unlistedProblems(beyond listed: [SyncProblem], uncounted: Set<String> = []) -> Int {
        guard isCut else { return 0 }
        let shown = Set(listed.filter { !$0.isReading }.map(\.id) + questions.filter { !$0.isHeld }.map(\.id))
        let onlyMacOS = uncounted.intersection(shown).subtracting(sentItems).count
        return max(0, itemCount + onlyMacOS - shown.count)
    }

    public init(
        problems: [SyncProblem], waitingDownloads: [QueueItem] = [], waitingUploads: Set<String> = [], questions: [Question] = [], onlyHere: [OnlyHere] = [],
        total: Int, hasReadRemoteChanges: Bool, isAwaitingImport: Bool = false,
        kept: KeptDownloads? = nil, itemCount: Int? = nil, unlistedQuestions: Int = 0, unlistedWaiting: Int = 0,
        unlistedWaitingForServer: Set<String> = []
    ) {
        isTotalUnknown = itemCount.map { $0 < 0 } ?? false
        self.itemCount = itemCount.flatMap { $0 < 0 ? nil : $0 } ?? total
        self.unlistedQuestions = unlistedQuestions
        self.unlistedWaiting = unlistedWaiting
        self.unlistedWaitingForServer = unlistedWaitingForServer
        self.kept = kept
        self.problems = problems
        self.waitingDownloads = waitingDownloads
        self.waitingUploads = waitingUploads
        self.questions = questions
        self.onlyHere = onlyHere
        self.total = total
        self.hasReadRemoteChanges = hasReadRemoteChanges
        self.isAwaitingImport = isAwaitingImport
    }
}

/// What is known from the engine since the app connected to it.
public struct EngineStatus: Equatable, Sendable {
    /// Nil until the engine answered in this connection, and when it could not tell the last time.
    public private(set) var report: EngineReport?

    private var lastActivity = EngineActivity.unknown
    private var lastRead = 0
    /// The read that was the last one when the engine reported a failure. Only a later list contains it.
    private var readBeforeFailure: Int?

    public init() {}

    public mutating func reported(_ activity: EngineActivity) {
        if activity == .failed { readBeforeFailure = lastRead }
        lastActivity = activity == .failed ? .idle : activity
    }

    public mutating func connectionLost() {
        let lastRead = lastRead
        self = EngineStatus()
        // Recognizes an answer of the lost connection.
        self.lastRead = lastRead + 1
    }

    public mutating func startReading() -> Int {
        lastRead += 1
        return lastRead
    }

    /// - Parameter report: Nil if the engine could not tell.
    public mutating func finishReading(_ read: Int, _ report: EngineReport?) {
        guard read == lastRead else { return }
        self.report = report
        if report != nil, let before = readBeforeFailure, read > before { readBeforeFailure = nil }
    }

    /// - Parameter isPendingListComplete: Whether macOS listed all items that wait, nil if it listed none yet.
    public func activity(isPendingListComplete: Bool?) -> EngineActivity {
        if readBeforeFailure != nil { return .failed }
        guard let report, let isPendingListComplete else { return .unknown }
        if lastActivity == .idle, !report.hasReadRemoteChanges || !isPendingListComplete { return .syncing }
        return lastActivity
    }
}
