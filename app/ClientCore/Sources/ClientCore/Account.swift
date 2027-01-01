// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct Account: Codable, Identifiable, Hashable, Sendable {
    // Also the File Provider domain identifier.
    public let id: UUID
    public let server: URL
    public let loginName, userID: String
    public var displayName: String

    public init(id: UUID = UUID(), server: URL, loginName: String, userID: String, displayName: String) {
        self.id = id
        self.server = server
        self.loginName = loginName
        self.userID = userID
        self.displayName = displayName
    }

    public var serverLabel: String {
        let host = server.host(percentEncoded: false) ?? ""
        return server.port.map { "\(host):\($0)" } ?? host
    }

    // Ends in ")": macOS treats a folder ending in ".app", as a server name or user ID can, as an application.
    public var folderName: String {
        "\(serverLabel) (\(userID))".replacing("/", with: "-").replacing(":", with: "-")
    }

    public func isSameUser(as other: Account) -> Bool {
        server == other.server && userID == other.userID
    }
}
