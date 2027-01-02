// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import OSLog
import Synchronization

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

/// Wraps the request to macOS itself, so that only the wait for it is timed and not the work around it.
typealias MacOSRequest = @Sendable (_ request: @escaping @Sendable () async throws -> Void) async throws -> Void

/// The answer of a request made through a `MacOSRequest`.
func timed<Value: Sendable>(
    _ asking: MacOSRequest, _ request: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let answer = Answer<Value>()
    try await asking {
        let value = try await request()
        answer.value.withLock { $0 = value }
    }
    guard let value = answer.value.withLock({ $0 }) else { throw CancellationError() }
    return value
}

private final class Answer<Value: Sendable>: Sendable {
    let value = Mutex<Value?>(nil)
}

/// What the records of removals say of a folder.
struct FolderTraces: Equatable, Sendable {
    /// Where the folder has been.
    var places: [String] = []
    /// macOS was asked to remove it and did not answer.
    var isUnanswered = false
    /// That request keeps files, and the folder held some not uploaded, or could not be checked.
    var mayKeepFiles = false
    /// Everywhere removals have put something of the folder: what macOS preserved and Bruma's own copies.
    var setAside: [String] = []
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
    @concurrent func removeFolder(
        id: UUID, savingFiles: Bool = false, asking: MacOSRequest = { try await $0() }
    ) async throws -> RemovedFolder {
        let earlier = Removal.saved(in: directory).filter { $0.folderID == id }
        guard let folder = try await timed(asking, { [find] in try await find() }) else {
            // An earlier try failed although the folder was gone.
            var unfinished = earlier.first { $0.step == .planned } ?? earlier.first
            return unfinished?.finish(in: directory) ?? RemovedFolder(id: UUID(), folderID: id, name: "")
        }
        if savingFiles, !folder.isEnabled { throw FolderRemovalError.turnedOff }
        let removalID = UUID()
        let copies = Removal.copies(of: removalID, in: directory)
        var isPlanned = false
        defer { if !isPlanned { try? FileManager.default.removeItem(at: copies) } }
        // macOS may not say where a folder is that is turned off.
        var location: URL?
        var items: UnpreservedItems?
        if folder.isEnabled {
            (items, location) = try await readItems(of: folder, copyingTo: savingFiles ? copies : nil)
        } else {
            location = try? await locate(folder)
        }
        var removal = Removal(id: removalID, folderID: id, name: folder.domain.displayName, items: items)
        removal.folderPath = location?.path(percentEncoded: false)
        removal.isUnanswered = true
        do {
            try removal.save(in: directory)
        } catch {
            throw FolderRemovalError.notSaved
        }
        isPlanned = true
        // If what the folder holds was read again, the earlier records of it have nothing this one lacks.
        if items != nil {
            // Not of one macOS never answered: it may have moved files which this reading did not see.
            for failed in earlier where failed.step == .planned && failed.isUnanswered != true {
                try? Self.forgetRemoval(failed.id, in: directory)
            }
        }
        // If this fails the record stays, because the folder can be gone all the same. The next try or launch knows.
        do {
            removal.location = try await timed(asking) { [remove] in try await remove(folder) }
        } catch {
            KeptTraces.noteAnswer(to: removal.id, ofFolder: id, in: directory)
            removal.isUnanswered = nil
            try? removal.save(in: directory)
            throw error
        }
        // A wipe can have forgotten the record meanwhile, and noted that it was not answered.
        KeptTraces.noteAnswer(to: removal.id, ofFolder: id, in: directory)
        removal.isUnanswered = nil
        removal.step = .removed
        // The folder is gone, so a failure can only cost what an interruption from here on loses.
        try? removal.save(in: directory)
        return removal.finish(in: directory) ?? RemovedFolder(id: removal.id, folderID: id, name: removal.name)
    }

    static func traces(ofFolder id: UUID, in directory: URL) -> FolderTraces {
        let removals = Removal.saved(in: directory).filter { $0.folderID == id }
        let kept = KeptTraces.saved(ofFolder: id, in: directory)
        let unanswered = removals.filter { $0.isUnanswered == true }
        return FolderTraces(
            places: removals.compactMap(\.folderPath) + kept.places,
            isUnanswered: !unanswered.isEmpty || !kept.unanswered.isEmpty,
            mayKeepFiles: unanswered.contains(where: \.mayHoldFiles) || kept.unanswered.values.contains(true),
            setAside: kept.setAside + removals.flatMap { $0.setAside(in: directory) }
        )
    }

    static func forgetTraces(ofFolder id: UUID, in directory: URL) throws {
        do {
            try FileManager.default.removeItem(at: KeptTraces.file(ofFolder: id, in: directory))
        } catch CocoaError.fileNoSuchFile {}
    }

    private func readItems(of folder: AccountFolder, copyingTo copies: URL?) async throws -> (UnpreservedItems, URL) {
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
            return (items, location)
        }
    }

    /// Finishes the removals that an earlier run of the app did not, and returns their results.
    @concurrent static func finishRemovals(in directory: URL, existing: Set<UUID>) async -> [RemovedFolder] {
        Removal.discardUnrecordedCopies(in: directory)
        return Removal.saved(in: directory).compactMap { saved in
            var removal = saved
            if removal.step == .planned, existing.contains(removal.folderID) {
                // macOS can still remove a folder it was asked to remove, so its copies stay until it is read again.
                if removal.isUnanswered != true { try? forgetRemoval(removal.id, in: directory) }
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
        // What a later wipe has to know stays; without it the record is not deleted.
        try Removal.saved(in: directory).first { $0.id == id }?.keepTraces(in: directory)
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
    /// macOS was asked to remove the folder and has not answered.
    var isUnanswered: Bool?
    /// Of the folder itself, to see on disk whether it is gone.
    var folderPath: String?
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

    var mayHoldFiles: Bool { items?.files?.isEmpty != true }

    /// Where something of the folder can be, besides the folder itself.
    func setAside(in directory: URL) -> [String] {
        let own = [
            Self.copies(of: id, in: directory), directory.appending(path: "\(id.uuidString).unplaced"),
            directory.appending(path: id.uuidString),
        ].filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        return (own + [location, separateItems].compactMap(\.self)).map { $0.path(percentEncoded: false) }
    }

    func keepTraces(in directory: URL) throws {
        var kept = KeptTraces.saved(ofFolder: folderID, in: directory)
        let before = kept
        kept.setAside += setAside(in: directory).filter { !kept.setAside.contains($0) }
        // Without an answer of macOS, the folder can still be where it was.
        if isUnanswered == true || step == .gone, let folderPath, !kept.places.contains(folderPath) {
            kept.places.append(folderPath)
        }
        if isUnanswered == true { kept.unanswered[id] = mayHoldFiles }
        if kept != before { try kept.save(ofFolder: folderID, in: directory) }
    }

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

/// What stays known of a folder's removals when their records are forgotten, for a wipe ordered later.
private struct KeptTraces: Codable, Equatable {
    var setAside: [String] = []
    /// Of the folder itself; checked, never erased.
    var places: [String] = []
    /// Removals which macOS did not answer, and whether they may have kept files.
    var unanswered: [UUID: Bool] = [:]

    static func file(ofFolder id: UUID, in directory: URL) -> URL { directory.appending(path: "\(id.uuidString).traces") }

    static func saved(ofFolder id: UUID, in directory: URL) -> KeptTraces {
        let data = try? Data(contentsOf: file(ofFolder: id, in: directory))
        return data.flatMap { try? JSONDecoder().decode(KeptTraces.self, from: $0) } ?? KeptTraces()
    }

    static func noteAnswer(to removal: UUID, ofFolder id: UUID, in directory: URL) {
        var kept = saved(ofFolder: id, in: directory)
        if kept.unanswered.removeValue(forKey: removal) != nil { try? kept.save(ofFolder: id, in: directory) }
    }

    func save(ofFolder id: UUID, in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(ofFolder: id, in: directory), options: .atomic)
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
