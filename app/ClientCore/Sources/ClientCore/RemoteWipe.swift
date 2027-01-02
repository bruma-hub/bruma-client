// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A wipe the server ordered, from the moment the order is confirmed until the server knows that it is done.
public struct PendingWipe: Codable, Equatable, Sendable {
    /// The setting of the app: whether changes that were not uploaded stay on this Mac.
    public static let keepsChangesKey = "keepsChangesOnRemoteWipe"

    /// What is known of the files that were not uploaded, once the folder is gone.
    public struct Outcome: Codable, Equatable, Sendable {
        public let preserved: URL?
        public let holdsNoFiles: Bool
        /// What can be missing, in words for the user.
        public let problem: String?
        public let isLocationUnknown: Bool

        public init(preserved: URL?, holdsNoFiles: Bool = false, problem: String? = nil, isLocationUnknown: Bool = false) {
            self.preserved = preserved
            self.holdsNoFiles = holdsNoFiles
            self.problem = problem
            self.isLocationUnknown = isLocationUnknown
        }
    }

    public let account: Account
    /// As the setting was when the order came, or true if the user was told that changes are kept or a list was damaged.
    public let keepsChanges: Bool
    /// A damaged list can have held a promise to keep them, so they are kept and the user is told why.
    public let followsDamagedList: Bool
    /// Of the listed message about the wipe, so that saying it again replaces it.
    public let noticeID: UUID
    /// Nil if the removal of the folder gave no result that was seen.
    public var outcome: Outcome?
    /// The extension could be asked and did not delete its copy of the password, so the wipe is not complete.
    public var mayKeepExtensionPassword = false
    /// The app deleted its password while macOS held up the folder, so the server cannot be told.
    public var isPasswordDeleted: Bool?
    /// Where the folder, or what has to be erased with it, has been. The wipe is done only once nothing is there.
    public var places: [String]?
    /// macOS was asked to remove the folder and has not answered, so a list without it proves nothing.
    public var isRemovalUnanswered: Bool?
    /// A removal that keeps files was not answered, so macOS can have put them where nobody looks.
    public var mayHaveKeptFiles: Bool?
    /// Nothing of the account is left to remove; only the server may still have to hear it.
    public var isWiped = false

    public mutating func addPlace(_ path: String) {
        if places?.contains(path) != true { places = (places ?? []) + [path] }
    }

    public init(account: Account, keepsChanges: Bool, followsDamagedList: Bool = false) {
        self.account = account
        self.keepsChanges = keepsChanges || followsDamagedList
        self.followsDamagedList = followsDamagedList
        noticeID = UUID()
    }
}

public struct WipeStore: Sendable {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// A damaged list is put aside and reads as empty, so that it does not keep a later order from being saved.
    public func load() throws -> [PendingWipe] {
        do {
            return try JSONDecoder().decode([PendingWipe].self, from: Data(contentsOf: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch is DecodingError {
            let name = "\(UUID().uuidString)-\(fileURL.lastPathComponent)"
            try FileManager.default.moveItem(at: fileURL, to: fileURL.deletingLastPathComponent().appending(path: name))
            return []
        }
    }

    /// Whether a list was found damaged, for as long as a copy put aside is there.
    public var hasBeenDamaged: Bool {
        // Puts a damaged list aside first.
        _ = try? load()
        return !damagedCopies.isEmpty
    }

    public func deleteDamagedCopies() throws {
        _ = try load()
        for copy in damagedCopies { try FileManager.default.removeItem(at: copy) }
    }

    private var damagedCopies: [URL] {
        let directory = fileURL.deletingLastPathComponent()
        let suffix = "-\(fileURL.lastPathComponent)"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(suffix) && UUID(uuidString: String($0.dropLast(suffix.count))) != nil }
            .map { directory.appending(path: $0) }
    }

    public func save(_ wipes: [PendingWipe]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(wipes).write(to: fileURL, options: .atomic)
    }
}
