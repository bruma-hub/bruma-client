// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The shares each account has been told about. Only their identifiers are saved. An identifier is kept also after its
/// share is gone, so that one which comes back is not news. Call it from one place at a time.
public struct SeenShares: Sendable {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The listed shares that are not recorded. The first list of an account is recorded instead, and none of it is news.
    public func news(of listed: [SharedItem], for account: UUID) throws -> [SharedItem] {
        guard let seen = try read()[account.uuidString] else {
            try record(listed.map(\.id), for: account)
            return []
        }
        let known = Set(seen)
        return listed.filter { !known.contains($0.id) }
    }

    public func record(_ ids: [String], for account: UUID) throws {
        var saved = try read()
        var seen = saved[account.uuidString] ?? []
        var known = Set(seen)
        seen += ids.filter { known.insert($0).inserted }
        saved[account.uuidString] = seen
        try write(saved)
    }

    public func forget(_ account: UUID) throws {
        var saved = try read()
        guard saved.removeValue(forKey: account.uuidString) != nil else { return }
        try write(saved)
    }

    // A damaged file reads as empty: every account starts over without announcing anything.
    private func read() throws -> [String: [String]] {
        do {
            return try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        } catch is DecodingError {
            return [:]
        }
    }

    private func write(_ saved: [String: [String]]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: fileURL, options: .atomic)
    }
}
