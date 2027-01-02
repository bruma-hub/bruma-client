//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The rules of the server for shares, as far as the sheet and the engine have to know them.
public enum ShareRules {
    public static let read = 1
    public static let update = 2
    public static let create = 4
    public static let delete = 8
    public static let reshare = 16

    private static let editing = update | create | delete

    /// What the letters the server lists for an item amount to.
    public static func itemPermissions(_ letters: String) -> Int {
        let bits: [(String, Int)] = [("G", read), ("R", reshare), ("WNV", update), ("CK", create), ("D", delete)]
        return bits.reduce(0) { result, bit in
            letters.contains { bit.0.contains($0) } ? result | bit.1 : result
        }
    }

    public static func canEdit(_ permissions: Int) -> Bool { permissions & editing != 0 }

    /// A share which cannot be read, such as a link for uploads only, must not become readable by switching "Allow editing".
    public static func canChangeEditing(_ permissions: Int) -> Bool { permissions & read != 0 }

    public static func newSharesAllowEditing(defaults: Int) -> Bool { defaults == 0 || canEdit(defaults) }

    public static func linkPermissions(allowsEditing: Bool, item: Int, isFolder: Bool) -> Int {
        guard allowsEditing else { return read }

        // Only a folder takes new and deleted files.
        return (isFolder ? read | editing : read | update) & item | read
    }

    public static func newRecipientPermissions(defaults: Int, allowsEditing: Bool, item: Int, isFolder: Bool) -> Int {
        // Without a default the server gives everything.
        switched(defaults == 0 ? read | editing | reshare : defaults, allowsEditing: allowsEditing, item: item, isFolder: isFolder)
    }

    /// The rights of a share after "Allow editing" was switched. The right to share on stays as it is.
    public static func changedPermissions(_ current: Int, allowsEditing: Bool, item: Int, isFolder: Bool) -> Int {
        guard canChangeEditing(current) else { return current }

        return switched(current, allowsEditing: allowsEditing, item: item, isFolder: isFolder)
    }

    private static func switched(_ current: Int, allowsEditing: Bool, item: Int, isFolder: Bool) -> Int {
        let allowed = isFolder ? item : item & ~(create | delete)
        return (allowsEditing ? current | editing : current & ~editing) & allowed | read
    }

    public static func requiresPassword(_ kind: ShareKind, _ info: ShareSheetInfo) -> Bool {
        kind == .link && info.passwordEnforced
    }

    public static func requiresExpiry(_ kind: ShareKind, _ info: ShareSheetInfo) -> Bool {
        kind == .link && info.expiryEnforced
    }

    /// The days a public link can be set to end on.
    public static func expiryRange(today: Date, _ info: ShareSheetInfo, calendar: Calendar) -> ClosedRange<Date> {
        let start = calendar.startOfDay(for: today)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: start) ?? start

        guard info.expiryEnforced, let days = info.expiryDays, let last = calendar.date(byAdding: .day, value: days, to: start) else {
            return tomorrow ... .distantFuture
        }

        return tomorrow ... max(tomorrow, last)
    }

    /// As the server reads a date, `yyyy-MM-dd`.
    public static func day(_ date: Date, calendar: Calendar) -> String {
        // The person's calendar can count other years.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
