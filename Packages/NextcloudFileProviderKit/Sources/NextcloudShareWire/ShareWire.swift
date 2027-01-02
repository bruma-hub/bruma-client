//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

//
// What the Share sheet and the engine send each other, as JSON in `Data` over XPC. Names, links and passwords of shares must not be logged.
//

public enum ShareKind: Int, Codable, Sendable {
    case user = 0
    case group = 1
    case link = 3
}

public struct ShareSheetInfo: Codable, Equatable, Sendable {
    public var name: String
    public var isFolder: Bool
    public var canShare: Bool
    public var linkAllowed: Bool
    public var editingAllowed: Bool
    /// Whether "Allow editing" is offered for a public link.
    public var linkEditingAllowed: Bool
    public var passwordEnforced: Bool
    public var expiryEnforced: Bool
    /// How many days from today a public link may last, `nil` without a limit.
    public var expiryDays: Int?
    public var minimumSearchLength: Int
    /// How many shares of the item are of kinds the sheet does not manage. It must not look unshared when this is not 0.
    public var otherShares: Int
    /// What "Allow editing" starts as for a new person or group.
    public var newShareAllowsEditing: Bool
    /// The item's page on the server.
    public var browserLink: String?

    public init(
        name: String, isFolder: Bool, canShare: Bool, linkAllowed: Bool, editingAllowed: Bool,
        passwordEnforced: Bool, expiryEnforced: Bool, expiryDays: Int?, minimumSearchLength: Int, linkEditingAllowed: Bool? = nil, otherShares: Int = 0,
        newShareAllowsEditing: Bool? = nil, browserLink: String? = nil
    ) {
        self.name = name
        self.isFolder = isFolder
        self.canShare = canShare
        self.linkAllowed = linkAllowed
        self.editingAllowed = editingAllowed
        self.linkEditingAllowed = linkEditingAllowed ?? editingAllowed
        self.passwordEnforced = passwordEnforced
        self.expiryEnforced = expiryEnforced
        self.expiryDays = expiryDays
        self.minimumSearchLength = minimumSearchLength
        self.otherShares = otherShares
        self.newShareAllowsEditing = newShareAllowsEditing ?? editingAllowed
        self.browserLink = browserLink
    }
}

public struct ShareSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var kind: ShareKind
    public var recipientName: String
    public var canEdit: Bool
    /// Without it "Allow editing" is not offered, and the rights stay as they are.
    public var canChangeEditing: Bool
    public var hasPassword: Bool
    /// As `yyyy-MM-dd`.
    public var expiry: String?
    public var link: String?
    public var isMine: Bool

    public init(id: String, kind: ShareKind, recipientName: String, canEdit: Bool, hasPassword: Bool, expiry: String?, link: String?, isMine: Bool, canChangeEditing: Bool = true) {
        self.id = id
        self.kind = kind
        self.recipientName = recipientName
        self.canEdit = canEdit
        self.canChangeEditing = canChangeEditing
        self.hasPassword = hasPassword
        self.expiry = expiry
        self.link = link
        self.isMine = isMine
    }
}

public struct Sharee: Codable, Equatable, Sendable, Identifiable {
    public var kind: ShareKind
    public var id: String
    public var name: String

    public init(kind: ShareKind, id: String, name: String) {
        self.kind = kind
        self.id = id
        self.name = name
    }
}

public struct ShareDraft: Codable, Equatable, Sendable {
    public var kind: ShareKind
    /// The identifier of the person or group, `nil` for a public link.
    public var recipient: String?
    public var allowsEditing: Bool
    public var password: Secret?
    public var expiry: String?

    public init(kind: ShareKind, recipient: String? = nil, allowsEditing: Bool, password: Secret? = nil, expiry: String? = nil) {
        self.kind = kind
        self.recipient = recipient
        self.allowsEditing = allowsEditing
        self.password = password
        self.expiry = expiry
    }
}

/// Only what the person changed, so that an update leaves everything else on the server as it is.
public struct ShareChange: Codable, Equatable, Sendable {
    public var id: String
    public var allowsEditing: Bool?
    public var password: Change<Secret>
    public var expiry: Change<String>

    public init(id: String, allowsEditing: Bool? = nil, password: Change<Secret> = .keep, expiry: Change<String> = .keep) {
        self.id = id
        self.allowsEditing = allowsEditing
        self.password = password
        self.expiry = expiry
    }
}

public enum Change<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case keep
    case set(Value)
    case remove
}

/// A password which shows itself in no description, interpolation or dump.
public struct Secret: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Only for the request to the server.
    public let revealed: String

    public init(_ value: String) {
        revealed = value
    }

    public init(from decoder: any Decoder) throws {
        revealed = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(revealed)
    }

    public var description: String { "<secret>" }
    public var debugDescription: String { "<secret>" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
