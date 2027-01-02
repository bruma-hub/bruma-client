// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How far the transfer of a file is.
public struct TransferredBytes: Hashable, Sendable {
    public let completed, total: Int64

    public init(completed: Int64, total: Int64) {
        self.completed = completed
        self.total = total
    }

    /// The count within the size, which a transfer can pass.
    private var done: Int64 { min(max(completed, 0), total) }

    /// From 0 to 1; nil without a size.
    public var fraction: Double? { total > 0 ? Double(done) / Double(total) : nil }

    /// Such as “34 of 80 MB”.
    var text: String {
        let style = ByteCountFormatStyle(style: .file, spellsOutZero: false, locale: Locale(identifier: "en_US"))
        let (first, size) = (done.formatted(style), total.formatted(style))
        let parts = first.split(whereSeparator: \.isWhitespace)
        let hasSameUnit = parts.count == 2 && parts.last == size.split(whereSeparator: \.isWhitespace).last
        // Nothing has no unit worth reading.
        let count = done == 0 ? "0" : hasSameUnit ? String(parts[0]) : first
        return "\(count) of \(size)"
    }
}

/// Something this Mac finished, as listed under Recent.
public struct RecentTransfer: Hashable, Sendable {
    public enum Kind: Sendable {
        case uploaded, downloaded, deleted
        /// The sync information of the account was repaired without a loss.
        case databaseRepaired
    }

    /// The identifier macOS knows the item by; empty for a repair.
    public let id: String
    public let kind: Kind
    public let name: String
    /// Relative to the account's folder; nil if it is not known or the item was deleted.
    public let path: String?
    public let date: Date

    public init(id: String, kind: Kind, name: String, path: String?, date: Date) {
        self.id = id
        self.kind = kind
        self.name = name
        self.path = path
        self.date = date
    }
}

public extension Sequence<RecentTransfer> {
    /// When a file was last transferred or deleted; a repair changes none.
    var latestChange: Date? { filter { $0.kind != .databaseRepaired }.map(\.date).max() }
}

/// “just now”, or how long ago, in English.
func age(of date: Date, now: Date) -> String {
    // Also for a time ahead of the clock, as after it was set back.
    guard now.timeIntervalSince(date) >= 60 else { return "just now" }
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.unitsStyle = .full
    return formatter.localizedString(for: date, relativeTo: now)
}
