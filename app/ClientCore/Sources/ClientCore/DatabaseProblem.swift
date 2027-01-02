// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Why the engine cannot use what it knows about the files of one account, and what the user can do. Syncing of the account
/// stops until then.
public struct DatabaseProblem: Equatable, Sendable {
    /// What a repair cannot read; nil where it cannot be counted.
    public struct Losses: Equatable, Sendable {
        public let items, exclusions, uploads, failures: Int?

        public init(items: Int? = 0, exclusions: Int? = 0, uploads: Int? = 0, failures: Int? = 0) {
            self.items = items
            self.exclusions = exclusions
            self.uploads = uploads
            self.failures = failures
        }

        public var isEmpty: Bool { self == Losses() }

        /// One phrase for every kind of thing that is lost.
        public var phrases: [String] {
            [
                Self.phrase(items, "file record with its “Always Keep Downloaded” mark",
                            "file records with their “Always Keep Downloaded” marks"),
                Self.phrase(exclusions, "mark of an item that is not synced", "marks of items that are not synced"),
                Self.phrase(uploads, "record of an unfinished upload or edit", "records of unfinished uploads and edits"),
                Self.phrase(failures, "problem, question or canceled upload or deletion",
                            "problems, questions and canceled uploads or deletions")
            ].compactMap { $0 }
        }

        private static func phrase(_ count: Int?, _ one: String, _ many: String) -> String? {
            guard let count else { return "\(many) (number unknown)" }
            return count == 0 ? nil : "\(count.grouped) \(count == 1 ? one : many)"
        }

        /// What can happen to files because of what is lost.
        fileprivate var effects: [String] {
            [
                exclusions == 0 ? [] : ["Items that were not synced may be uploaded."],
                uploads == 0 ? [] : ["Unfinished uploads and edits may be uploaded again."],
                failures == 0 ? [] : ["Canceled uploads may be uploaded.", "Files you delete before macOS reads the folder again come back once."]
            ].flatMap { $0 }
        }

        /// The kinds of things that are lost, in a few words.
        fileprivate var kinds: [String] {
            [
                items == 0 ? nil : "“Always Keep Downloaded” marks",
                exclusions == 0 ? nil : "sync exclusions",
                uploads == 0 ? nil : "upload records",
                failures == 0 ? nil : "open questions"
            ].compactMap { $0 }
        }
    }

    public enum Kind: Equatable, Sendable {
        case damaged(Losses)
        case newerVersion
        case missing
        case cannotOpen(reason: String)
    }

    public enum Choice: String, Codable, Sendable {
        case repair, rebuild, tryAgain
        /// Changes nothing, so the question stays.
        case notNow
    }

    public let kind: Kind

    public init(kind: Kind) { self.kind = kind }

    public var choices: [Choice] {
        switch kind {
            case .damaged: [.repair, .notNow]
            case .newerVersion, .missing: [.rebuild, .notNow]
            case .cannotOpen: [.tryAgain]
        }
    }

    public func text(account: String) -> String {
        switch kind {
            case .damaged: "The sync information for “\(account)” is damaged."
            case .newerVersion:
                "A newer version of Bruma made the sync information for “\(account)”. Installing that version again solves it."
            case .missing: "The sync information for “\(account)” is missing."
            case let .cannotOpen(reason): "The sync information for “\(account)” cannot be opened: \(reason)"
        }
    }

    /// What the answer costs, short enough for a list.
    public var summary: String {
        let kept = "No file on this Mac is deleted."
        let unknown = Losses(items: nil, exclusions: nil, uploads: nil, failures: nil)
        let (verb, losses) = switch kind {
            case let .damaged(losses): ("Repairing it", losses)
            case .newerVersion, .missing: ("Rebuilding", unknown)
            case .cannotOpen: ("", Losses())
        }
        if case .cannotOpen = kind { return consequence }
        if losses.isEmpty { return kept }
        let lost = losses.kinds.formatted(.list(type: .and).locale(.init(identifier: "en_US")))
        return "\(verb) loses \(lost). \(kept)"
    }

    /// Everything the answer does, to be said before it is given.
    public var consequence: String {
        let comparison = """
            Every file here is compared with the server.
            The comparison deletes and overwrites no file.
            Where both sides differ, the app asks about the file.
            """
        switch kind {
            case let .damaged(losses):
                return Self.paragraphs("Repairing it loses:", losses.phrases, losses.effects, comparison)
            case .newerVersion, .missing:
                let forgotten = [
                    "“Always Keep Downloaded” marks", "which items are not synced", "unfinished uploads and edits",
                    "open problems and questions", "canceled uploads and deletions"
                ]
                let effects = Losses(items: nil, exclusions: nil, uploads: nil, failures: nil).effects
                return Self.paragraphs("Rebuilding forgets:", forgotten, effects, comparison)
            case .cannotOpen: return "Files on this Mac can still be opened, and edits wait on this Mac."
        }
    }

    private static func paragraphs(_ heading: String, _ lost: [String], _ effects: [String], _ end: String) -> String {
        let list = lost.isEmpty ? [] : [([heading] + lost.map { "• \($0)" }).joined(separator: "\n")]
        return (list + [effects.joined(separator: "\n"), end]).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}
