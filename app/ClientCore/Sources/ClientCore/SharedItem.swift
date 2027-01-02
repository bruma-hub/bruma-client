// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Something another user shared with this one.
public struct SharedItem: Equatable, Sendable {
    public let id, ownerID, ownerName, path, fileID: String

    public var name: String { String(path.split(separator: "/").last ?? "") }

    public init(id: String, ownerID: String, ownerName: String, path: String, fileID: String) {
        self.id = id
        self.ownerID = ownerID
        self.ownerName = ownerName
        self.path = path
        self.fileID = fileID
    }
}

/// Where "Show" of a notification about shares leads.
public struct ShareTarget: Equatable, Sendable {
    public let account: UUID
    /// Nil for the account's folder as a whole.
    public let path: String?
    public let fileID: String

    public init(account: UUID, path: String?, fileID: String) {
        self.account = account
        self.path = path
        self.fileID = fileID
    }
}

/// One notification about new shares.
public struct ShareNotice: Equatable, Sendable {
    public let identifier, title: String
    /// What is too long for a title, which macOS cuts off.
    public var body: String?
    public let shareIDs: [String]
    public let target: ShareTarget
    /// What a click opens instead of showing the target.
    public let browser: URL?

    public static func identifierPrefix(of account: UUID) -> String { "share.\(account.uuidString)." }

    public init(_ item: SharedItem, account: UUID) {
        identifier = Self.identifierPrefix(of: account) + item.id
        title = "\(item.ownerName) shared “\(item.name)”"
        shareIDs = [item.id]
        target = ShareTarget(account: account, path: item.path, fileID: item.fileID)
        browser = nil
    }

    /// One for many shares that came at once.
    public init(summarizing items: [SharedItem], account: UUID) {
        identifier = Self.identifierPrefix(of: account) + "summary." + (items.first?.id ?? "")
        title = "\(items.count.grouped) items were shared with you"
        shareIDs = items.map(\.id)
        target = ShareTarget(account: account, path: nil, fileID: "")
        browser = nil
    }

    /// The answer to "Show" for an item that is not there.
    public init(notInFinder name: String, account: UUID, browser: URL?) {
        identifier = Self.identifierPrefix(of: account) + "missing"
        title = "“\(name)”"
        body = "This item is not in Finder yet."
        shareIDs = []
        target = ShareTarget(account: account, path: nil, fileID: "")
        self.browser = browser
    }
}
