// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

/// When Finder asks before a deletion: the stops of the slider, by the number of files above which it asks.
public enum DeletionWarning: Int, CaseIterable, Sendable {
    case always = 0
    case above10 = 10
    case above50 = 50
    case above100 = 100
    case above500 = 500
    case above1000 = 1000
    /// More than anything can count.
    case never = 1_000_000_000

    public static let standard = Self.above100

    public var title: String {
        switch self {
            case .always: "Always"
            case .above10: "10 files"
            case .above50: "50 files"
            case .above100: "100 files"
            case .above500: "500 files"
            case .above1000: "1,000 files"
            case .never: "Never"
        }
    }

    public var explanation: String {
        switch self {
            case .always: "Finder asks before every deletion."
            case .never: "Finder does not warn about large deletions."
            default: "Finder asks before deleting more than \(title)."
        }
    }
}

/// A slider's value while it is dragged, so that only the value where the drag ends is applied.
public struct SliderDrag<Value> {
    public private(set) var value: Value?
    private var isDragging = false

    public init() {}

    /// Returns the value to apply now.
    public mutating func move(to newValue: Value) -> Value? {
        guard isDragging else { return newValue }
        value = newValue
        return nil
    }

    /// Returns the value to apply now.
    public mutating func setDragging(_ dragging: Bool) -> Value? {
        isDragging = dragging
        guard !dragging else { return nil }
        defer { value = nil }
        return value
    }
}
