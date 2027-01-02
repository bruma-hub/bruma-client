// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What is known about the files of a removed folder that were not uploaded yet.
public struct PreservedFiles: Codable, Identifiable, Hashable, Sendable {
    public enum Note: String, Codable, Sendable {
        /// The folder was turned off, so links and empty folders in it can be lost.
        case notChecked
        /// The app ended during the removal, or macOS returned an error although the folder was gone.
        case locationUnknown = "interrupted"
    }

    public static let hiddenFilesNote =
        "Some can be in a hidden .Trash folder inside it. Press Shift-Command-Period in Finder to see it."

    public let id: UUID
    /// What there is to say about a removal that no kept file says.
    public let message: String?
    /// The folder at `location` holds links and empty folders only.
    public let holdsNoFiles: Bool
    /// The message says that the server ordered an account wiped; it is also shown by itself.
    public let isWipeOrder: Bool
    public let accountName: String
    /// Unknown for a folder that had no account.
    public let server: String?
    /// Nil if it is not known.
    public let location: URL?
    /// Where the links and empty folders are that could not be put there.
    public let separateItems: URL?
    /// Links and empty folders that existed only on this Mac and could not be kept.
    public let lostItems: [String]
    public let notes: Set<Note>
    public let date: Date
    /// The removal it is the result of.
    public let removalID: UUID?

    private enum CodingKeys: String, CodingKey {
        case id, message, holdsNoFiles, isWipeOrder, accountName, server, location, separateItems, lostItems, notes, date
        case removalID = "folderID"
    }

    private enum EarlierCodingKeys: String, CodingKey { case note }

    public init(
        id: UUID = UUID(), accountName: String, server: String?, location: URL?, separateItems: URL? = nil,
        lostItems: [String] = [], notes: Set<Note> = [], date: Date = .now, removalID: UUID? = nil,
        message: String? = nil, holdsNoFiles: Bool = false, isWipeOrder: Bool = false
    ) {
        self.id = id
        self.message = message
        self.holdsNoFiles = holdsNoFiles
        self.isWipeOrder = isWipeOrder
        self.accountName = accountName
        self.server = server
        self.location = location
        self.separateItems = separateItems
        self.lostItems = lostItems
        self.notes = notes
        self.date = date
        self.removalID = removalID
    }

    /// False also if that cannot be found out, as without the right to look.
    public static func isMissing(_ folder: URL) -> Bool {
        var status = stat()
        return lstat(folder.path(percentEncoded: false), &status) != 0 && errno == ENOENT
    }

    /// What can be missing, in words for the user.
    public var problem: String? {
        var problems: [String] = []
        if let separateItems {
            problems.append(
                "Some files, links or empty folders could not be put back into their places. They are in “\(separateItems.path(percentEncoded: false))”."
            )
        }
        if !lostItems.isEmpty {
            let others = lostItems.count - 3
            problems.append(
                "Some files, links or empty folders could not be kept: \(lostItems.prefix(3).joined(separator: ", "))"
                    + (others > 0 ? " and \(others) more." : ".")
            )
        }
        if notes.contains(.notChecked) {
            problems.append("The folder was turned off, so the app could not check it. Links and empty folders in it can be missing.")
        }
        if notes.contains(.locationUnknown) {
            problems.append("macOS did not say where it kept files that were not uploaded. They can be in a folder of this account in ~/Library/CloudStorage.")
        }
        return problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    /// Records of earlier builds have only a location, or a single note.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        message = try values.decodeIfPresent(String.self, forKey: .message)
        holdsNoFiles = try values.decodeIfPresent(Bool.self, forKey: .holdsNoFiles) ?? false
        isWipeOrder = try values.decodeIfPresent(Bool.self, forKey: .isWipeOrder) ?? false
        accountName = try values.decode(String.self, forKey: .accountName)
        server = try values.decodeIfPresent(String.self, forKey: .server)
        location = try values.decodeIfPresent(URL.self, forKey: .location)
        separateItems = try values.decodeIfPresent(URL.self, forKey: .separateItems)
        lostItems = try values.decodeIfPresent([String].self, forKey: .lostItems) ?? []
        let earlierNote = try decoder.container(keyedBy: EarlierCodingKeys.self).decodeIfPresent(Note.self, forKey: .note)
        notes = try values.decodeIfPresent(Set<Note>.self, forKey: .notes) ?? Set([earlierNote].compactMap(\.self))
        date = try values.decode(Date.self, forKey: .date)
        removalID = try values.decodeIfPresent(UUID.self, forKey: .removalID)
    }
}

public struct PreservedFilesStore: Sendable {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() throws -> [PreservedFiles] {
        do {
            return try JSONDecoder().decode([PreservedFiles].self, from: Data(contentsOf: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    /// Replaces an earlier record with the same identifier.
    public func add(_ files: PreservedFiles) throws {
        let recorded: [PreservedFiles]
        do {
            recorded = try load()
        } catch is DecodingError {
            // A damaged record can still name the user's files, so it is kept beside the new one.
            let name = "\(UUID().uuidString)-\(fileURL.lastPathComponent)"
            try FileManager.default.moveItem(at: fileURL, to: fileURL.deletingLastPathComponent().appending(path: name))
            recorded = []
        }
        try save(recorded.filter { $0.id != files.id } + [files])
    }

    public func remove(_ id: PreservedFiles.ID) throws {
        try save(load().filter { $0.id != id })
    }

    private func save(_ recorded: [PreservedFiles]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(recorded).write(to: fileURL, options: .atomic)
    }
}
