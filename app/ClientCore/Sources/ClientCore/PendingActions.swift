// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// An operation in the queue.
public struct QueueItem: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable {
        /// It failed then, and macOS does not repeat it.
        case waiting(since: Date)
        case inProgress
    }

    public enum Kind: Hashable, Sendable {
        case download, upload
        /// By itself, or as a move to the Trash.
        case deletion(toTrash: Bool)
        /// A new folder, or another name or folder.
        case change
    }

    /// The identifier macOS knows the item by.
    public let id: String
    public let name: String
    /// Relative to the account's folder when it was asked for; the item can have been moved since.
    public let path: String
    public let state: State
    public let kind: Kind
    public let canCancel: Bool
    /// Nil if the bytes of the running transfer are not known.
    public var transferred: TransferredBytes?
    /// A `change` which creates a folder.
    public var isNewFolder = false

    public init(id: String, name: String, path: String, state: State, kind: Kind = .download, canCancel: Bool = true, transferred: TransferredBytes? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.state = state
        self.kind = kind
        self.canCancel = canCancel
        self.transferred = transferred
    }
}

/// A new file or an edit whose upload the user canceled. It stays only on this Mac until the user wants it uploaded.
public struct OnlyHere: Identifiable, Hashable, Sendable {
    /// The identifier macOS knows the item by.
    public let id: String
    public let name: String
    /// Relative to the account's folder; the folder can have been moved since.
    public let path: String
    public let revision: Int
    /// When it was canceled.
    public let date: Date

    public init(id: String, name: String, path: String, revision: Int, date: Date) {
        self.id = id
        self.name = name
        self.path = path
        self.revision = revision
        self.date = date
    }
}

public enum CancelResult: String, Sendable {
    case cancelled, alreadyFinished
    /// Nothing more is sent. An upload: nothing tells yet whether the server has it. A deletion: the server can still carry it out.
    case unconfirmed
    /// It left the queue, but macOS was asked for it and has not begun. If it begins, it is cancelled then.
    case cancelledWhenItBegins
}

/// Something about an item that the user decides. An item can have several; the revision tells them apart.
public struct Question: Hashable, Sendable {
    public enum Situation: Hashable, Sendable {
        /// The user lacks the right, or the server refuses the item.
        case notPermitted
        /// Nothing tells whether the server has the item already.
        case unconfirmedUpload
        /// It fails for good, for another reason.
        case refused
        /// The item has the server's version, and the user's is a copy next to it.
        case changedOnBothSides(Copy)
        /// The item is back in the server's version.
        case deletedHereChangedThere
        /// The item is still on the server, because an ignored pattern kept a file of its name back just before.
        case deletedHereKeptBack
        /// The same for a folder, and something in it was not uploaded.
        case folderHoldsUnsentChanges
        /// The change is only on this Mac, because somebody deleted the file on the server.
        case fileDeletedThere
        /// The same for the folder the item is in.
        case folderDeletedThere
    }

    /// The user's version of an item.
    public struct Copy: Hashable, Sendable {
        /// How far the user's version got into the item.
        public enum Progress: String, Hashable, Sendable {
            case asked, replacing, replaced
            /// The server refuses the user's version in the item for good.
            case refused
        }

        /// The identifier macOS knows the copy by.
        public let id: String
        public let name: String
        /// Relative to the account's folder.
        public let path: String
        /// SHA-256 of the contents, in Base64.
        public let digest: String
        /// The same for the server's version in the item, while it is being replaced.
        public let replacedDigest: String?
        public let progress: Progress
        /// Nothing tells whether this Mac or the server changed the file.
        public let isFoundDifferent: Bool

        public init(id: String, name: String, path: String, digest: String, replacedDigest: String? = nil, progress: Progress = .asked, isFoundDifferent: Bool = false) {
            self.id = id
            self.name = name
            self.path = path
            self.digest = digest
            self.replacedDigest = replacedDigest
            self.progress = progress
            self.isFoundDifferent = isFoundDifferent
        }
    }

    public enum Choice: String, Codable, Sendable {
        case tryAgain, saveACopy, showInFinder
        /// The question goes away, and the item stays only on this Mac.
        case cancel
        case keepBoth, keepMine, keepServers
        case keep, deleteAnyway
        /// Creates the item on the server, with the folders that are missing.
        case uploadAgain
        /// The item goes to the Trash.
        case discard
    }

    /// The identifier macOS knows the item by.
    public let id: String
    public let situation: Situation
    public let name: String
    /// Relative to the account's folder when it was asked; the folder can have been moved since.
    public let path: String
    /// An answer to an earlier revision does nothing.
    public let revision: Int
    /// When it was asked the last time.
    public let date: Date
    /// SHA-256 of the contents that are held, in Base64. Nil if nothing is held, or for a folder.
    public let heldDigest: String?

    public init(id: String, situation: Situation, name: String, path: String, revision: Int, date: Date, heldDigest: String? = nil) {
        self.id = id
        self.situation = situation
        self.name = name
        self.path = path
        self.revision = revision
        self.date = date
        self.heldDigest = heldDigest
    }

    public var choices: [Choice] {
        switch situation {
            case .notPermitted: [.tryAgain, .saveACopy]
            case .unconfirmedUpload: [.tryAgain, .cancel]
            case .refused: [.tryAgain, .showInFinder]
            case let .changedOnBothSides(copy):
                switch copy.progress {
                    case .asked: [.keepBoth, .keepMine, .keepServers]
                    case .replacing: []
                    // If the copy cannot be put in the Trash, or the item not be uploaded.
                    case .replaced, .refused: [.keepBoth]
                }
            case .deletedHereChangedThere, .deletedHereKeptBack, .folderHoldsUnsentChanges: [.keep, .deleteAnyway]
            case .fileDeletedThere, .folderDeletedThere: [.uploadAgain, .discard]
        }
    }

    /// Whether the item is not on the server as it is on this Mac. Then it is a problem too.
    public var isHeld: Bool {
        switch situation {
            case .notPermitted, .unconfirmedUpload, .refused, .fileDeletedThere, .folderDeletedThere: true
            case .changedOnBothSides, .deletedHereChangedThere, .deletedHereKeptBack, .folderHoldsUnsentChanges: false
        }
    }

    public var copy: Copy? {
        if case let .changedOnBothSides(copy) = situation { copy } else { nil }
    }

    public var text: String {
        switch situation {
            case .notPermitted: SyncFailure.notPermitted.reason(for: name)
            case .unconfirmedUpload: SyncFailure.unconfirmedUpload.reason(for: name)
            case .refused: SyncFailure.refused.reason(for: name)
            case let .changedOnBothSides(copy):
                switch copy.progress {
                    case .asked where copy.isFoundDifferent: "“\(name)” on this Mac differed from the server's version. What this Mac had was kept as “\(copy.name)”."
                    case .replacing where copy.isFoundDifferent: "“\(name)” is being replaced with “\(copy.name)”."
                    case .replaced where copy.isFoundDifferent: "“\(name)” now has the contents of “\(copy.name)”, which is not in the Trash yet."
                    case .refused where copy.isFoundDifferent: "The server does not take the contents of “\(copy.name)” for “\(name)”. Both are kept."
                    case .asked: "“\(name)” was changed on this Mac and on the server. Your version is kept as “\(copy.name)”."
                    case .replacing: "“\(name)” is being replaced with your version."
                    case .replaced: "“\(name)” is your version now. “\(copy.name)” is not in the Trash yet."
                    case .refused: "The server does not take your version of “\(name)”. It is kept as “\(copy.name)”."
                }
            case .deletedHereChangedThere: "“\(name)” was not deleted, because it was changed on the server."
            case .deletedHereKeptBack: "“\(name)” was not deleted from the server. A file with an ignored name had just been kept only on this Mac, and may be meant to replace it."
            case .folderHoldsUnsentChanges:
                "Something in “\(name)” was not uploaded. If you delete the folder anyway, that is only in the Trash of this Mac."
            case .fileDeletedThere: "“\(name)” was changed on this Mac and deleted on the server."
            case .folderDeletedThere:
                "The folder of “\(name)” was deleted on the server, and your version is only on this Mac. Upload Again creates the folder again for everyone who shares it."
        }
    }
}

public extension Question.Copy {
    enum Step: Sendable {
        case waitForUpload, askAgain, moveCopyToTrash, keepBoth
    }

    /// How to go on after an interruption. The server's version is in the Trash of this Mac before the item is written.
    /// - Parameter hasMine: Whether the user's version is in the item while that is being replaced, and in the copy after.
    func nextStep(hasMine: Bool) -> Step? {
        switch progress {
            case .asked: nil
            case .replacing, .refused: hasMine ? .waitForUpload : .askAgain
            // Somebody edited the copy since, so it is a file of its own.
            case .replaced: hasMine ? .moveCopyToTrash : .keepBoth
        }
    }
}

public enum AnswerResult: String, Sendable {
    case accepted
    /// The question is another one now, or gone. Nothing happened.
    case changed
    /// It counts, but it is not carried out yet: macOS has to offer or delete the item first. The question is still listed.
    case waiting
}

public extension [SyncProblem] {
    /// The user sees a held item once, as the question.
    func without(_ questions: [Question]) -> [SyncProblem] {
        let asked = Set(questions.filter(\.isHeld).map(\.id))
        return filter { $0.itemIdentifier.map(asked.contains) != true }
    }
}

/// Decides which failed downloads start again: each failure once, and an item that fails again only after the next
/// outage of the server. A download that never began is tried once more after each outage.
public struct DownloadRetries: Sendable {
    /// How many run at once. A call without data ends after 60 seconds, so none holds its place for ever.
    static let limit = 4
    /// How many macOS can hold without beginning them. It may still begin each one.
    static let unbegunLimit = 8
    /// How long macOS can need to reach the engine.
    private static let timeToBegin: TimeInterval = 5

    private struct Attempt {
        enum State {
            /// macOS has not accepted it yet.
            case starting
            case handedOver
            /// The engine was asked, and macOS had not begun it.
            case notBegun
            case running
            case ended
            case refused
        }

        let failure: Date
        var state = State.starting
        var handedOver: Date?
        var hadOutage = false

        var holdsPlace: Bool { [.starting, .handedOver, .running].contains(state) }
        var isUnbegun: Bool { [.starting, .handedOver, .notBegun].contains(state) }
    }

    /// Nil while the server does not answer.
    private var lastAnswer: Date?
    /// The last one of each item.
    private var attempts: [String: Attempt] = [:]
    /// Left until the next answer, so that they do not keep the others waiting.
    private var postponed: Set<String> = []

    public init() {}

    public mutating func serverAnswered(at date: Date) {
        lastAnswer = date
        postponed = []
    }

    /// The downloads that run can go on: a check can fail because they fill the connection.
    public mutating func serverFailed() {
        lastAnswer = nil
        for id in attempts.keys { attempts[id]?.hadOutage = true }
    }

    /// Starts that macOS has not accepted yet are given up.
    public mutating func stop() {
        lastAnswer = nil
        attempts = attempts.filter { $0.value.state != .starting }
    }

    /// The ones to start now.
    /// - Parameters:
    ///   - isComplete: False if more is listed than was passed.
    ///   - cancelling: Not due, although they are still listed.
    public mutating func next(
        of listed: [QueueItem], isComplete: Bool, except cancelling: Set<String> = []
    ) -> [QueueItem] {
        let failures = Dictionary(listed.compactMap { item in
            if case let .waiting(date) = item.state { (item.id, date) } else { nil }
        }) { max($0, $1) }
        if isComplete { attempts = attempts.filter { failures[$0.key] != nil } }
        for (id, attempt) in attempts where failures[id] != attempt.failure { attempts[id]?.state = .ended }

        guard let lastAnswer else { return [] }
        let possible = listed.filter { item in
            guard let failure = failures[item.id], failure < lastAnswer else { return false }
            return !cancelling.contains(item.id) && !postponed.contains(item.id)
        }
        let new = possible.filter { item in
            guard let attempt = attempts[item.id] else { return true }
            return attempt.failure != failures[item.id] && attempt.hadOutage
        }
        let unbegun = possible.filter { item in
            guard let attempt = attempts[item.id], attempt.failure == failures[item.id] else { return false }
            return attempt.hadOutage && [.notBegun, .refused].contains(attempt.state)
        }

        var due: [QueueItem] = []
        for item in new + unbegun {
            guard attempts.values.count(where: \.holdsPlace) < Self.limit else { break }
            let isCounted = attempts[item.id]?.isUnbegun == true
            guard isCounted || attempts.values.count(where: \.isUnbegun) < Self.unbegunLimit else { continue }
            attempts[item.id] = failures[item.id].map { Attempt(failure: $0) }
            due.append(item)
        }
        return due
    }

    public mutating func handedOver(_ item: QueueItem, at date: Date) {
        guard isLastAttempt(item) else { return }
        attempts[item.id]?.state = .handedOver
        attempts[item.id]?.handedOver = date
    }

    public mutating func refused(_ item: QueueItem) {
        if isLastAttempt(item) { attempts[item.id]?.state = .refused }
    }

    /// It was not started after all, and is due again at the next answer.
    public mutating func postpone(_ item: QueueItem) {
        guard isLastAttempt(item) else { return }
        attempts[item.id] = nil
        postponed.insert(item.id)
    }

    /// An earlier start can end after the item failed again and was started for that.
    private func isLastAttempt(_ item: QueueItem) -> Bool {
        attempts[item.id].map { item.state == .waiting(since: $0.failure) } ?? false
    }

    /// Whether to ask the engine what runs.
    public var hasHandedOver: Bool { attempts.values.contains { $0.handedOver != nil } }

    /// - Parameter asked: When the engine was asked. It says nothing about what was handed to macOS since, or just before.
    public mutating func engineRuns(_ running: Set<String>, asked: Date) {
        for (id, attempt) in attempts {
            guard let handedOver = attempt.handedOver, attempt.state != .refused else { continue }
            if running.contains(id) {
                attempts[id]?.state = .running
            } else if attempt.state == .handedOver, asked.timeIntervalSince(handedOver) >= Self.timeToBegin {
                attempts[id]?.state = .notBegun
            } else if attempt.state == .running {
                attempts[id]?.state = .ended
            }
        }
    }

    /// Whether macOS was asked for it, and nobody saw it begin.
    public func canBeginLater(_ id: String) -> Bool {
        guard let state = attempts[id]?.state else { return false }
        return [.handedOver, .notBegun].contains(state)
    }
}
