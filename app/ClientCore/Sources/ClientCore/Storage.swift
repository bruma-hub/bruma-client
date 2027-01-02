// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How much of the account's storage on the server is taken.
public struct Storage: Equatable, Sendable {
    public let used: Int64
    /// Nil without a limit, and while the server does not know what is left.
    public let total: Int64?

    public init(used: Int64, total: Int64?) {
        self.used = used
        self.total = total
    }

    /// From the quota properties of the top-level folder. The server sends a negative number for "not known" and "no limit",
    /// and zero for a full account and for one over its limit, so that the total is not in these two numbers then.
    public init?(used: String?, available: String?) {
        guard let used = used.flatMap({ Int64($0) }), used >= 0 else { return nil }
        var total: Int64?
        if let available = available.flatMap({ Int64($0) }), available > 0 {
            let (sum, isTooLarge) = used.addingReportingOverflow(available)
            if !isTooLarge { total = sum }
        }
        self.init(used: used, total: total)
    }

    /// Whether only the account's quota can tell the total. "-1" to "-3" mean not known or no limit.
    static func needsQuota(available: String?) -> Bool {
        guard let available = available.flatMap({ Int64($0) }) else { return false }
        return available == 0 || available < -3
    }

    /// For the gauge; nil when there is nothing to fill.
    public var fraction: Double? { total.map { Double(used) / Double($0) } }

    public var text: String {
        let style = ByteCountFormatStyle(style: .file, locale: Locale(identifier: "en_US"))
        let used = used.formatted(style)
        guard let total else { return "\(used) used" }
        return "\(used) of \(total.formatted(style))"
    }
}
