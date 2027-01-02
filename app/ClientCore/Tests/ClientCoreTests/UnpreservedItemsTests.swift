// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

struct UnpreservedItemsTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var folder: URL { directory.appending(path: "folder") }
    private var kept: URL { directory.appending(path: "kept") }
    private let framework = "Sub/Prueba ñ.app/Contents/Frameworks/F.framework"

    private func path(_ item: String, in folder: URL) -> String { folder.appending(path: item).path(percentEncoded: false) }
    private func destination(_ item: String, in folder: URL) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: path(item, in: folder))
    }

    private func makeFolder() throws {
        let files = FileManager.default
        for name in ["\(framework)/Versions/A", "Sub/Prueba ñ.app/Contents/Empty", "Empty", ".Trash"] {
            try files.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true)
        }
        try Data("lib".utf8).write(to: folder.appending(path: "\(framework)/Versions/A/F"))
        try files.createSymbolicLink(atPath: path("\(framework)/Versions/Current", in: folder), withDestinationPath: "A")
        try files.createSymbolicLink(atPath: path("\(framework)/F", in: folder), withDestinationPath: "Versions/Current/F")
        try files.createSymbolicLink(atPath: path(".Trash/loose", in: folder), withDestinationPath: "/nowhere")
    }

    @Test func findsLinksAndTheEmptyFoldersOfPackages() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeFolder()
        let items = try UnpreservedItems(in: folder)
        #expect(items.links == [
            "\(framework)/Versions/Current": "A", "\(framework)/F": "Versions/Current/F", ".Trash/loose": "/nowhere",
        ])
        #expect(items.emptyFolders == ["Sub/Prueba ñ.app/Contents/Empty"])
    }

    /// The server has the others.
    @Test func findsEmptyFoldersThatWereNeverUploaded() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeFolder()
        let items = try UnpreservedItems(in: folder) { ["Empty", "Versions"].contains($0.lastPathComponent) && !$0.path.contains(".app/") }
        #expect(items.emptyFolders == ["Sub/Prueba ñ.app/Contents/Empty", "Empty"])
    }

    @Test func canBeSaved() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeFolder()
        let items = try UnpreservedItems(in: folder)
        #expect(try JSONDecoder().decode(UnpreservedItems.self, from: JSONEncoder().encode(items)) == items)
    }

    /// macOS kept the files of the package.
    @Test func putsThemBackBesideTheKeptFiles() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeFolder()
        try FileManager.default.createDirectory(at: kept.appending(path: "\(framework)/Versions/A"), withIntermediateDirectories: true)
        try Data("lib".utf8).write(to: kept.appending(path: "\(framework)/Versions/A/F"))

        #expect(try UnpreservedItems(in: folder).restore(in: kept) == [])

        #expect(try Data(contentsOf: kept.appending(path: "\(framework)/F")) == Data("lib".utf8))
        #expect(try UnpreservedItems(in: kept) == UnpreservedItems(in: folder))
        #expect(try UnpreservedItems(in: folder).restore(in: kept) == [], "What macOS kept after all is no failure.")
    }

    @Test func replacesNothingAndNamesWhatIsMissing() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeFolder()
        try FileManager.default.createDirectory(at: kept.appending(path: ".Trash"), withIntermediateDirectories: true)
        try Data("file".utf8).write(to: kept.appending(path: ".Trash/loose"))

        #expect(try UnpreservedItems(in: folder).restore(in: kept) == [".Trash/loose"])
        #expect(try Data(contentsOf: kept.appending(path: ".Trash/loose")) == Data("file".utf8))
    }

    private func write(_ text: String, to item: String, in folder: URL) throws {
        let url = folder.appending(path: item)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func text(_ item: String, in folder: URL) -> String? {
        (try? Data(contentsOf: folder.appending(path: item))).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func copiesTheFilesTheServerLacksAndPutsBackThoseNotKept() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        for item in ["Sub/new.txt", "Sub/synced.txt", "Draft.app/Contents/a", "Sub/.DS_Store", ".Trash/old.txt"] {
            try write(item, to: item, in: folder)
        }
        let copies = directory.appending(path: "copies")
        let items = try UnpreservedItems(in: folder, isUnsent: { $0.lastPathComponent != "synced.txt" && $0.lastPathComponent != "a" })
        // A package counts as a whole.
        #expect(items.files == ["Sub/new.txt", "Draft.app/Contents/a", ".Trash/old.txt"])
        #expect(try UnpreservedItems(in: folder).files == nil)

        try items.copyFiles(from: folder, to: copies)
        try FileManager.default.removeItem(at: folder)

        #expect(items.restore(in: kept, copies: copies) == [])
        #expect(text("Sub/new.txt", in: kept) == "Sub/new.txt")
        #expect(text("Draft.app/Contents/a", in: kept) == "Draft.app/Contents/a")
        #expect(text(".Trash/old.txt", in: kept) == ".Trash/old.txt")
        #expect(text("Sub/synced.txt", in: kept) == nil)
    }

    @Test func aCopyIsPutBesideAnotherFileOfItsName() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("mine", to: "Plan.txt", in: folder)
        let copies = directory.appending(path: "copies")
        let items = try UnpreservedItems(in: folder, isUnsent: { _ in true })
        try items.copyFiles(from: folder, to: copies)
        try write("other", to: "Plan.txt", in: kept)

        #expect(items.restore(in: kept, copies: copies) == [])
        #expect(items.restore(in: kept, copies: copies) == [], "A second run adds nothing.")

        #expect(text("Plan.txt", in: kept) == "other")
        #expect(text("Plan 2.txt", in: kept) == "mine")
        #expect(try FileManager.default.contentsOfDirectory(atPath: kept.path(percentEncoded: false)).count == 2)
    }

    @Test func aFileThatCannotBeCopiedIsNamed() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("mine", to: "Plan.txt", in: folder)
        let items = try UnpreservedItems(in: folder, isUnsent: { _ in true })
        try Data().write(to: directory.appending(path: "copies"))

        #expect(throws: UnpreservedItems.Unreadable(path: "Plan.txt")) {
            try items.copyFiles(from: folder, to: directory.appending(path: "copies"))
        }
    }

    @Test func anUnreadableFolderIsNotTakenForAnEmptyOne() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeFolder()
        let locked = path("Sub/Prueba ñ.app/Contents", in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        #expect(throws: UnpreservedItems.Unreadable(path: "Sub/Prueba ñ.app/Contents")) { try UnpreservedItems(in: folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked)
    }
}
