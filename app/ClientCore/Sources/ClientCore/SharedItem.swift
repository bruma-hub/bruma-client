// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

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
