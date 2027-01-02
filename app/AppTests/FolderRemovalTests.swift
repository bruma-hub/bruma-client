// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
@preconcurrency import FileProvider
import Foundation
import Synchronization
import Testing

/// A folder on disk in place of macOS, which moves it away except for links and empty folders.
@Suite("Removing folders") struct FolderRemovalTests {
    private struct Refused: Error {}

    private final class Steps: Sendable {
        let removals = Mutex(0)
        let whileRemoving = Mutex<(@Sendable () throws -> Void)?>(nil)
    }

    private let base = FileManager.default.temporaryDirectory.appending(path: "Removal-\(UUID().uuidString)")
    private let id = UUID()
    private let steps = Steps()
    private var records: URL { base.appending(path: "records") }
    private var folder: URL { base.appending(path: "folder") }
    private var kept: URL { base.appending(path: "folder (kept)") }
    private var recordCount: Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: records.path)) ?? []).count { $0.hasSuffix(".json") }
    }
    private var removals: Int { steps.removals.withLock { $0 } }

    init() throws {
        try FileManager.default.createDirectory(at: folder.appending(path: "Sub"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/Sub/link", withDestinationPath: "target")
    }

    private func finish() { try? FileManager.default.removeItem(at: base) }

    /// - Parameter preserves: Whether macOS returns a location, and whether it keeps something there.
    private func remover(returning location: URL?, keepsFiles: Bool = true, isEnabled: Bool = true) -> FolderRemover {
        FolderRemover(directory: records, find: { [id, folder, isEnabled] in
            guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
            return AccountFolder(domain: NSFileProviderDomain(identifier: .init(id.uuidString), displayName: "Folder"), isEnabled: isEnabled)
        }, locate: { [folder] _ in folder }, remove: { [folder, steps] _ in
            steps.removals.withLock { $0 += 1 }
            try FileManager.default.removeItem(at: folder)
            if let location, keepsFiles {
                try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
                try Data("edit".utf8).write(to: location.appending(path: "file"))
            }
            try steps.whileRemoving.withLock { $0 }?()
            return location
        })
    }

    private func remove(_ remover: FolderRemover) async throws -> RemovedFolder { try await remover.removeFolder(id: id) }

    private func finishRemovals(existing: Set<UUID> = []) async -> [RemovedFolder] {
        await FolderRemover.finishRemovals(in: records, existing: existing)
    }

    private func result(
        _ removed: RemovedFolder, preserved: URL?, lostItems: [String] = [], notes: Set<PreservedFiles.Note> = [],
        holdsNoFiles: Bool = false
    ) -> RemovedFolder {
        RemovedFolder(
            id: removed.id, folderID: id, name: "Folder", preserved: preserved, lostItems: lostItems, notes: notes,
            holdsNoFiles: holdsNoFiles
        )
    }

    /// macOS removes the folder and answers with an error, which looks the same as if the app ended there.
    private func interruptRemoval(isEnabled: Bool = true) async throws {
        steps.whileRemoving.withLock { $0 = { throw Refused() } }
        await #expect(throws: Refused.self) { try await remove(remover(returning: kept, isEnabled: isEnabled)) }
        steps.whileRemoving.withLock { $0 = nil }
    }

    /// Where the items of the only removal go that cannot be put back.
    private func ownFolder() throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
        return try #require(files.first { $0.pathExtension == "json" }).deletingPathExtension()
    }

    private func makeFolder(link: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/" + link, withDestinationPath: "target")
    }

    private func destination(in location: URL?) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: #require(location).path + "/Sub/link")
    }

    @Test(arguments: [true, false])
    func putsBackWhatMacOSDidNotKeep(keepsFiles: Bool) async throws {
        defer { finish() }
        let recordsDuringRemoval = Mutex(0)
        steps.whileRemoving.withLock { $0 = { [self] in recordsDuringRemoval.withLock { $0 = recordCount } } }

        let removed = try await remove(remover(returning: kept, keepsFiles: keepsFiles))

        #expect(recordsDuringRemoval.withLock { $0 } == 1, "Saved before the folder is gone.")
        #expect(removed == result(removed, preserved: kept, holdsNoFiles: !keepsFiles))
        #expect(try destination(in: kept) == "target")
        #expect(recordCount == 1, "Until the user can know the location.")
        try FolderRemover.forgetRemoval(removed.id, in: records)
        #expect(recordCount == 0)
    }

    @Test func keepsTheItemsItselfWhenMacOSReturnsNoLocation() async throws {
        defer { finish() }
        let removed = try await remove(remover(returning: nil))
        #expect(removed.lostItems.isEmpty)
        #expect(removed.holdsNoFiles)
        #expect(try destination(in: removed.preserved) == "target")
    }

    @Test func aFolderWithNothingToKeepLeavesNoRecord() async throws {
        defer { finish() }
        try FileManager.default.removeItem(at: folder.appending(path: "Sub/link"))
        let removed = try await remove(remover(returning: kept, keepsFiles: false))
        #expect(removed.hasNothingToTell)
        #expect(recordCount == 0)
    }

    @Test func nothingIsRemovedIfTheItemsCannotBeSaved() async throws {
        defer { finish() }
        try Data().write(to: records)
        await #expect(throws: FolderRemovalError.notSaved) { try await remove(remover(returning: kept)) }
        #expect(removals == 0)
        #expect(try destination(in: folder) == "target")
    }

    @Test func nothingIsRemovedIfTheFolderCannotBeRead() async throws {
        defer { finish() }
        let sub = folder.path + "/Sub"
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sub)
        await #expect(throws: FolderRemovalError.unreadable(path: "Sub")) { try await remove(remover(returning: kept)) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sub)
        #expect(FolderRemovalError.unreadable(path: "Sub").errorDescription?.contains("“Sub”") == true)

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        let error = FolderRemovalError.folderUnreadable(name: "folder")
        await #expect(throws: error) { try await remove(remover(returning: kept)) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(error.errorDescription?.contains("“folder”") == true)
        #expect(error.errorDescription?.contains("move it out") == false)

        let located = remover(returning: kept)
        let unlocated = FolderRemover(directory: records, find: located.find, locate: { _ in throw Refused() }, remove: located.remove)
        await #expect(throws: FolderRemovalError.notLocated) { try await remove(unlocated) }
        #expect(removals == 0)
    }

    @Test func aFolderThatIsTurnedOffIsRemovedAndSaidToBeUnchecked() async throws {
        defer { finish() }
        let removed = try await remove(remover(returning: kept, isEnabled: false))
        #expect(removed == result(removed, preserved: kept, notes: [.notChecked]))
    }

    // MARK: - Copies for a rebuild

    private func rebuilding(returning location: URL?, keepsFiles: Bool = true, isEnabled: Bool = true) async throws -> RemovedFolder {
        var remover = remover(returning: location, keepsFiles: keepsFiles, isEnabled: isEnabled)
        remover.isUnsent = { $0.lastPathComponent == "unsent" }
        return try await remover.removeFolder(id: id, savingFiles: true)
    }

    private func copies() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: records.path).filter { $0.hasSuffix(".copies") }
    }

    @Test(arguments: [true, false])
    func aFileMacOSDidNotKeepIsPutBack(returnsALocation: Bool) async throws {
        defer { finish() }
        try Data("only here".utf8).write(to: folder.appending(path: "Sub/unsent"))

        let removed = try await rebuilding(returning: returnsALocation ? kept : nil, keepsFiles: false)

        let location = try #require(removed.preserved)
        #expect(try Data(contentsOf: location.appending(path: "Sub/unsent")) == Data("only here".utf8))
        #expect(!removed.holdsNoFiles && removed.lostItems.isEmpty)
        #expect(try copies().isEmpty)
    }

    @Test func theCopiesLastUntilAnInterruptedRemovalIsFinished() async throws {
        defer { finish() }
        try Data("only here".utf8).write(to: folder.appending(path: "Sub/unsent"))
        steps.whileRemoving.withLock { $0 = { throw Refused() } }
        await #expect(throws: Refused.self) { try await rebuilding(returning: kept, keepsFiles: false) }
        #expect(try copies().count == 1)

        let removed = try #require(await finishRemovals().first)

        let location = try #require(removed.preserved)
        #expect(try Data(contentsOf: location.appending(path: "Sub/unsent")) == Data("only here".utf8))
        #expect(try copies().isEmpty)
    }

    @Test func nothingIsRemovedIfAFileCannotBeCopied() async throws {
        defer { finish() }
        try Data("only here".utf8).write(to: folder.appending(path: "Sub/unsent"))
        // A file in the place of the directory of the copies.
        try Data().write(to: records)

        await #expect(throws: FolderRemovalError.notCopied(path: "Sub/unsent")) { try await rebuilding(returning: kept) }

        #expect(removals == 0)
    }

    @Test func aFolderThatIsTurnedOffIsNotRemovedForARebuild() async throws {
        defer { finish() }
        await #expect(throws: FolderRemovalError.turnedOff) { try await rebuilding(returning: kept, isEnabled: false) }
        #expect(removals == 0)
    }

    /// The app ended while the files were copied.
    @Test func copiesWithoutARecordAreDiscardedAtTheNextLaunch() async throws {
        defer { finish() }
        let orphan = records.appending(path: "\(UUID().uuidString).copies")
        let unplaced = records.appending(path: "\(UUID().uuidString).unplaced")
        for directory in [orphan, unplaced] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }

        _ = await finishRemovals()

        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(FileManager.default.fileExists(atPath: unplaced.path))
    }

    // MARK: - Interruptions

    /// The app can be quit while macOS holds up the removal, which can still happen afterwards.
    @MainActor @Test func aRemovalMacOSHasNotAnsweredKeepsItsRecordAndCopies() async throws {
        defer { finish() }
        try Data("only here".utf8).write(to: folder.appending(path: "Sub/unsent"))
        let hung = StepGate()
        let answering = remover(returning: kept)
        var unanswered = FolderRemover(directory: records, find: answering.find, locate: answering.locate, remove: { [hung] _ in
            await hung.wait()
            throw Refused()
        })
        unanswered.isUnsent = { $0.lastPathComponent == "unsent" }
        let removing = Task { [unanswered, id] in try await unanswered.removeFolder(id: id, savingFiles: true) }
        #expect(await eventually { hung.isReached })

        #expect(await finishRemovals(existing: [id]).isEmpty)

        #expect(recordCount == 1)
        #expect(try copies().count == 1)
        let traces = FolderRemover.traces(ofFolder: id, in: records)
        #expect(traces.places == [folder.path(percentEncoded: false)] && traces.isUnanswered && traces.mayKeepFiles)
        // The copies are set aside from the moment they are made.
        #expect(traces.setAside.count == 1 && traces.setAside.first?.contains(".copies") == true)
        // A record that is forgotten leaves what a wipe has to know.
        let forgetting = base.appending(path: "forgetting")
        try FileManager.default.copyItem(at: records, to: forgetting)
        try FolderRemover.forgetRemovals(ofFolder: id, in: forgetting)
        let left = FolderRemover.traces(ofFolder: id, in: forgetting)
        #expect(left.places == traces.places && left.isUnanswered && left.mayKeepFiles)
        // Another try reads the folder, and may not see what macOS has moved since.
        _ = try await remove(remover(returning: kept))
        #expect(try copies().count == 1)
        hung.open()
        _ = await removing.result
    }

    @Test func anInterruptedRemovalIsFinishedAtTheNextLaunch() async throws {
        defer { finish() }
        try await interruptRemoval()

        var removed: RemovedFolder?
        // The launch adds the folder again, so the next one finds it. The result could not be saved for the user.
        for existing in [[], [id]] as [Set<UUID>] {
            let finished = await finishRemovals(existing: existing)
            removed = finished.first
            #expect(finished.map(\.folderID) == [id])
            #expect(removed?.notes == [.locationUnknown])
            #expect(removed?.lostItems == [])
            #expect(try destination(in: removed?.preserved) == "target")
        }
        try FolderRemover.forgetRemoval(#require(removed).id, in: records)
        #expect(await finishRemovals().isEmpty)
    }

    @Test func aFolderStaysRemovedWhileItsRemovalCannotBeSaved() async throws {
        defer { finish() }
        try await interruptRemoval()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: records.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: records.path) }
        #expect(await finishRemovals().map(\.mustStayRemoved) == [true])

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: records.path)
        #expect(await finishRemovals().map(\.mustStayRemoved) == [false])
        #expect(await finishRemovals(existing: [id]).count == 1)
    }

    @Test func aRemovalThatCouldNotReadTheFolderKeepsTheEarlierRecord() async throws {
        defer { finish() }
        try await interruptRemoval()
        try makeFolder(link: "later")

        _ = try await remove(remover(returning: kept, isEnabled: false))

        let finished = await finishRemovals()
        #expect(finished.count == 2)
        #expect(finished.contains { (try? destination(in: $0.preserved)) == "target" })
    }

    @Test func aRemovalThatFailedIsFinishedWhenItIsRepeated() async throws {
        defer { finish() }
        try await interruptRemoval()

        let removed = try await remove(remover(returning: kept))

        #expect(removals == 1)
        #expect(removed.notes == [.locationUnknown])
        #expect(try destination(in: removed.preserved) == "target")
        #expect(recordCount == 1, "Until the user can know the location.")
    }

    @Test func whatWasNotPlacedAfterAnInterruptionIsTriedAtEveryLaunch() async throws {
        defer { finish() }
        try await interruptRemoval()
        let ownFolder = try ownFolder()
        try Data().write(to: ownFolder)
        #expect(await finishRemovals().first?.lostItems == ["Sub/link"])

        #expect(await finishRemovals(existing: [id]).first?.lostItems == ["Sub/link"])
        try FileManager.default.removeItem(at: ownFolder)
        #expect(try await destination(in: finishRemovals(existing: [id]).first?.preserved) == "target")
    }

    /// The launch after the interruption adds the account's folder again.
    @Test func removingTheFolderAgainKeepsWhatIsUnfinished() async throws {
        defer { finish() }
        try await interruptRemoval()
        _ = await finishRemovals()
        try makeFolder(link: "later")

        let removed = try await remove(remover(returning: kept))

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: kept.path + "/later") == "target")
        #expect(removed.notes == [])
        let earlier = await finishRemovals().filter { $0.id != removed.id }
        #expect(try destination(in: earlier.first?.preserved) == "target")
    }

    @Test func anInterruptionDoesNotHideThatTheFolderWasNotChecked() async throws {
        defer { finish() }
        try await interruptRemoval(isEnabled: false)
        #expect(await finishRemovals().map(\.notes) == [[.locationUnknown, .notChecked]])
    }

    @Test func aRemovalThatNeverHappenedIsForgotten() async throws {
        defer { finish() }
        try await interruptRemoval()
        #expect(await finishRemovals(existing: [id]).isEmpty)
        #expect(recordCount == 0)
    }

    /// A failed removal that left the folder makes no difference to the next.
    @Test func aFailureThatLeftTheFolderIsNotFinishedLater() async throws {
        defer { finish() }
        try await interruptRemoval()
        try makeFolder(link: "link")
        _ = try await remove(remover(returning: kept))
        #expect(await finishRemovals().count == 1)
    }

    @Test func recordsOfTheEarlierBuildAreFinished() async throws {
        defer { finish() }
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let record = #"{"id":"\#(id)","name":"Folder","items":{"links":{"Sub/link":"target"},"emptyFolders":[]},"step":"planned","lostItems":[]}"#
        try Data(record.utf8).write(to: records.appending(path: "\(id.uuidString).json"))
        let removed = try #require(await finishRemovals().first)
        #expect(removed.folderID == id)
        #expect(try destination(in: removed.preserved) == "target")
        try FolderRemover.forgetRemoval(removed.id, in: records)
        #expect(recordCount == 0)
    }

    @Test func erasingAFolderDropsWhatAnUnfinishedRemovalWouldPutBack() async throws {
        defer { finish() }
        try makeFolder(link: "target")
        try await interruptRemoval()

        try FolderRemover.forgetRemovals(ofFolder: id, in: records)

        #expect(await finishRemovals().isEmpty)
    }

    /// After a restart the sandbox keeps the app out of the folder, and a file can be in the way at any time.
    @Test(arguments: [false, true])
    func whatCannotBePutBackGetsAFolderOfItsOwn(isRestarted: Bool) async throws {
        defer { finish() }
        steps.whileRemoving.withLock { $0 = { [kept] in
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: kept.path)
        } }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: kept.path) }
        var removed = try await remove(remover(returning: kept))
        if isRestarted { removed = try #require(await finishRemovals().first) }

        #expect(removed.preserved == kept)
        #expect(removed.lostItems.isEmpty)
        #expect(try destination(in: removed.separateItems) == "target")
    }

    @Test func whatCouldNotBeKeptAnywhereIsTriedAgain() async throws {
        defer { finish() }
        steps.whileRemoving.withLock { $0 = { [self] in
            for location in try [kept.appending(path: "Sub"), ownFolder()] { try Data("file".utf8).write(to: location) }
        } }
        let removed = try await remove(remover(returning: kept))
        #expect(removed.lostItems == ["Sub/link"])
        #expect(removed.separateItems == nil)

        for location in try [kept.appending(path: "Sub"), ownFolder()] { try FileManager.default.removeItem(at: location) }
        let finished = await finishRemovals()
        #expect(finished == [result(removed, preserved: kept)])
        #expect(try destination(in: kept) == "target")
    }

    /// The record stays while its result cannot be saved for the user.
    @Test func aFinishedRemovalIsOnlyReportedAgain() async throws {
        defer { finish() }
        let removed = try await remove(remover(returning: kept))
        try FileManager.default.removeItem(at: kept.appending(path: "Sub"))
        #expect(await finishRemovals() == [removed])
        #expect(!FileManager.default.fileExists(atPath: kept.path + "/Sub"))
    }

    @Test func aPreservedFolderTheUserDeletedIsNotMadeAgain() async throws {
        defer { finish() }
        _ = try await remove(remover(returning: kept))
        try FileManager.default.removeItem(at: kept)
        #expect(await finishRemovals().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: kept.path))
        #expect(recordCount == 0)
    }
}
