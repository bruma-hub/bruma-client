// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import OSLog

struct RemovedFolder: Equatable, Sendable {
    /// Of the removal. The same folder can be removed again after an interruption.
    let id: UUID
    let folderID: UUID
    /// As in Finder.
    let name: String
    /// Where the files are that were not uploaded; nil if there are none or nobody knows.
    var preserved: URL?
    /// Where the links and empty folders are that could not be put there.
    var separateItems: URL?
    /// Links and empty folders that existed only on this Mac and could not be kept.
    var lostItems: [String] = []
    var notes: Set<PreservedFiles.Note> = []
    /// The record could not be changed, so adding the folder again would make a later launch drop it.
    var mustStayRemoved = false
    /// What is at `preserved` are links and empty folders only.
    var holdsNoFiles = false

    var hasNothingToTell: Bool { preserved == nil && separateItems == nil && lostItems.isEmpty && notes.isEmpty }
}

/// The folder and its account stay.
enum FolderRemovalError: LocalizedError, Equatable {
    case unreadable(path: String)
    /// Not something in it, but the account's folder itself.
    case folderUnreadable(name: String)
    case notLocated
    case notSaved
    /// A file which exists only on this Mac could not be copied before the removal.
    case notCopied(path: String)
    /// Nothing tells what a folder that is turned off holds.
    case turnedOff

    var errorDescription: String? { message(outcome: "The account was not removed") }

    /// - Parameter outcome: What did not happen.
    func message(outcome: String) -> String {
        switch self {
            case let .unreadable(path):
                "\(outcome), because “\(path)” could not be read and can hold something that exists only on this Mac. Select it in Finder and choose File > Get Info to change its permissions, or move it out of the folder. Then try again."
            case let .folderUnreadable(name):
                "\(outcome), because its folder “\(name)” could not be read and can hold something that exists only on this Mac. Select it in Finder and choose File > Get Info to change its permissions. Then try again."
            case .notLocated:
                "\(outcome), because macOS did not say where its folder is. Try again later."
            case .notSaved:
                "\(outcome), because the app could not save what it has to put back afterwards. Make sure that this Mac has enough free space, and try again."
            case let .notCopied(path):
                "\(outcome), because “\(path)” exists only on this Mac and could not be copied first. Make sure that it can be read and that this Mac has enough free space, and try again."
            case .turnedOff:
                "\(outcome), because the folder is turned off, so that it cannot be checked. Turn it on in System Settings, and try again."
        }
    }
}

/// Removes folders so that nothing is lost that exists only on this Mac, also if the app ends in between.
struct FolderRemover: Sendable {
    /// Holds a record of every removal until the user can know its result.
    let directory: URL
    /// Nil if macOS does not have the folder.
    let find: @Sendable () async throws -> AccountFolder?
    let locate: @Sendable (AccountFolder) async throws -> URL
    /// Returns where macOS kept the files that were not uploaded.
    let remove: @Sendable (AccountFolder) async throws -> URL?
    var isUnsent: @Sendable (URL) throws -> Bool = { try UnpreservedItems.isUnsent($0) }

    /// - Parameter savingFiles: Copies the files which exist only on this Mac before the removal, and puts back what
    ///   macOS did not keep. The folder then has to be turned on.
    @concurrent func removeFolder(id: UUID, savingFiles: Bool = false) async throws -> RemovedFolder {
        let earlier = Removal.saved(in: directory).filter { $0.folderID == id }
        guard let folder = try await find() else {
            // An earlier try failed although the folder was gone.
            var unfinished = earlier.first { $0.step == .planned } ?? earlier.first
            return unfinished?.finish(in: directory) ?? RemovedFolder(id: UUID(), folderID: id, name: "")
        }
        if savingFiles, !folder.isEnabled { throw FolderRemovalError.turnedOff }
        let removalID = UUID()
        let copies = Removal.copies(of: removalID, in: directory)
        var isPlanned = false
        defer { if !isPlanned { try? FileManager.default.removeItem(at: copies) } }
        // macOS does not say where a folder is that is turned off.
        let items = folder.isEnabled ? try await readItems(of: folder, copyingTo: savingFiles ? copies : nil) : nil
        var removal = Removal(id: removalID, folderID: id, name: folder.domain.displayName, items: items)
        do {
            try removal.save(in: directory)
        } catch {
            throw FolderRemovalError.notSaved
        }
        isPlanned = true
        // If what the folder holds was read again, the earlier records of it have nothing this one lacks.
        if items != nil {
            for failed in earlier where failed.step == .planned { try? Self.forgetRemoval(failed.id, in: directory) }
        }
        // If this fails the record stays, because the folder can be gone all the same. The next try or launch knows.
        removal.location = try await remove(folder)
        removal.step = .removed
        // The folder is gone, so a failure can only cost what an interruption from here on loses.
        try? removal.save(in: directory)
        return removal.finish(in: directory) ?? RemovedFolder(id: removal.id, folderID: id, name: removal.name)
    }

    private func readItems(of folder: AccountFolder, copyingTo copies: URL?) async throws -> UnpreservedItems {
        let location: URL
        do {
            location = try await locate(folder)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw FolderRemovalError.notLocated
        }
        return try location.whileAccessing {
            let items: UnpreservedItems
            do {
                // Swift 6.3 fails to compile this as a conditional expression in the argument.
                var unsent: ((URL) throws -> Bool)?
                if copies != nil { unsent = isUnsent }
                items = try UnpreservedItems(in: location, isUnsent: unsent)
            } catch let error as UnpreservedItems.Unreadable {
                throw error.path.isEmpty
                    ? FolderRemovalError.folderUnreadable(name: location.lastPathComponent) : .unreadable(path: error.path)
            }
            if let copies {
                do {
                    try items.copyFiles(from: location, to: copies)
                } catch let error as UnpreservedItems.Unreadable {
                    throw FolderRemovalError.notCopied(path: error.path)
                }
            }
            return items
        }
    }

    /// Finishes the removals that an earlier run of the app did not, and returns their results.
    @concurrent static func finishRemovals(in directory: URL, existing: Set<UUID>) async -> [RemovedFolder] {
        Removal.discardUnrecordedCopies(in: directory)
        return Removal.saved(in: directory).compactMap { saved in
            var removal = saved
            if removal.step == .planned, existing.contains(removal.folderID) {
                try? forgetRemoval(removal.id, in: directory)
                return nil
            }
            return removal.finish(in: directory)
        }
    }

    /// For a folder whose contents are erased: a removal left unfinished must not put anything of it back.
    static func forgetRemovals(ofFolder id: UUID, in directory: URL) throws {
        for removal in Removal.saved(in: directory) where removal.folderID == id { try forgetRemoval(removal.id, in: directory) }
    }

    static func forgetRemoval(_ id: UUID, in directory: URL) throws {
        for item in [Removal.copies(of: id, in: directory), Removal.file(of: id, in: directory)] {
            do {
                try FileManager.default.removeItem(at: item)
            } catch CocoaError.fileNoSuchFile {}
        }
    }
}

private struct Removal: Codable {
    enum Step: String, Codable {
        /// The folder can be there or not.
        case planned
        /// The folder is gone, and macOS did not say where it kept files.
        case gone
        case removed, finished
    }

    let id: UUID
    /// Nil in records of earlier builds, whose identifier is the folder's.
    private let folder: UUID?
    let name: String
    /// Nil if the folder could not be checked.
    let items: UnpreservedItems?
    /// Nil if macOS returned none, or is not known.
    var location: URL?
    var step = Step.planned
    // Known when finished.
    private var separateItems: URL?
    private var lostItems: [String] = []
    /// Kept from the first look, because a later launch may not be let into the folder.
    private var holdsNoFiles: Bool?

    var folderID: UUID { folder ?? id }

    init(id: UUID, folderID: UUID, name: String, items: UnpreservedItems?) {
        self.id = id
        folder = folderID
        self.name = name
        self.items = items
    }

    static func file(of id: UUID, in directory: URL) -> URL { directory.appending(path: "\(id.uuidString).json") }

    /// Where the files are copied before the removal.
    static func copies(of id: UUID, in directory: URL) -> URL { directory.appending(path: "\(id.uuidString).copies") }

    static func saved(in directory: URL) -> [Removal] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            do {
                return try JSONDecoder().decode(Removal.self, from: Data(contentsOf: file))
            } catch {
                Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "FolderRemoval")
                    .error("Could not read a removal: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
                return nil
            }
        }
    }

    /// A record is saved before its folder is removed, so the files of copies without one are still in the folder.
    static func discardUnrecordedCopies(in directory: URL) {
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for copies in items where copies.pathExtension == "copies" {
            let record = copies.deletingPathExtension().appendingPathExtension("json")
            if !FileManager.default.fileExists(atPath: record.path) { try? FileManager.default.removeItem(at: copies) }
        }
    }

    func save(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file(of: id, in: directory), options: .atomic)
    }

    /// Puts the items back, once the folder is gone. Returns nil if the user deleted what macOS kept.
    mutating func finish(in directory: URL) -> RemovedFolder? {
        var mustStayRemoved = false
        if step == .planned {
            step = .gone
            // Before anything else: a launch can add the account's folder again, and then it looks as if nothing was removed.
            do { try save(in: directory) } catch { mustStayRemoved = true }
        }
        if step == .finished, let location, !location.exists {
            try? FolderRemover.forgetRemoval(id, in: directory)
            return nil
        }
        let ownFolder = directory.appending(path: id.uuidString)
        let target = location ?? ownFolder
        let copies = Self.copies(of: id, in: directory)
        if step != .finished || !lostItems.isEmpty {
            lostItems = target.whileAccessing { items?.restore(in: target, copies: copies) ?? [] }
            // After a restart the sandbox keeps the app out of the folder macOS made.
            if !lostItems.isEmpty, location != nil, let items {
                let missing = Set(items.restore(in: ownFolder, copies: copies)).intersection(lostItems)
                if missing.count < lostItems.count { separateItems = ownFolder }
                lostItems = missing.sorted()
            }
            // A copy which could not be placed anywhere stays, under a name nothing deletes.
            let unplaced = Set(lostItems).intersection(items?.files ?? [])
            let leftovers = directory.appending(path: "\(id.uuidString).unplaced")
            if !unplaced.isEmpty, (try? FileManager.default.moveItem(at: copies, to: leftovers)) != nil {
                separateItems = leftovers
                lostItems.removeAll { unplaced.contains($0) }
            } else if unplaced.isEmpty {
                try? FileManager.default.removeItem(at: copies)
            }
        }

        // Without a location of macOS the folder is the app's own, which only gets links and empty folders.
        let holdsNoFiles = holdsNoFiles ?? (target.exists ? target.whileAccessing { !target.mayHoldFiles } : location == nil)
        self.holdsNoFiles = holdsNoFiles

        var notes: Set<PreservedFiles.Note> = []
        if step == .gone { notes.insert(.locationUnknown) }
        if items == nil { notes.insert(.notChecked) }
        // macOS returns a location even when it kept nothing there.
        let removed = RemovedFolder(
            id: id, folderID: folderID, name: name, preserved: target.exists ? target : nil, separateItems: separateItems,
            lostItems: lostItems, notes: notes, mustStayRemoved: mustStayRemoved,
            holdsNoFiles: target.exists && holdsNoFiles
        )
        if removed.hasNothingToTell {
            try? FolderRemover.forgetRemoval(id, in: directory)
        } else if step != .gone {
            step = .finished
            try? save(in: directory)
        }
        return removed
    }
}

private extension URL {
    /// Whether there is a file below; also true if that cannot be found out.
    var mayHoldFiles: Bool {
        var isUnread = false
        let items = FileManager.default.enumerator(at: self, includingPropertiesForKeys: [.isRegularFileKey]) { _, _ in
            isUnread = true
            return true
        }
        guard let items else { return true }
        while let item = items.nextObject() as? URL {
            if (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile != false { return true }
        }
        return isUnread
    }

    /// Also true if that cannot be found out.
    var exists: Bool {
        do {
            return try whileAccessing { try checkResourceIsReachable() }
        } catch {
            return (error as? CocoaError)?.code != .fileReadNoSuchFile
        }
    }

    func whileAccessing<Value>(_ work: () throws -> Value) rethrows -> Value {
        let isAccessing = startAccessingSecurityScopedResource()
        defer { if isAccessing { stopAccessingSecurityScopedResource() } }
        return try work()
    }
}
