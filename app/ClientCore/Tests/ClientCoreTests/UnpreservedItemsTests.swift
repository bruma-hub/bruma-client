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

    @Test func anUnreadableFolderIsNotTakenForAnEmptyOne() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeFolder()
        let locked = path("Sub/Prueba ñ.app/Contents", in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        #expect(throws: UnpreservedItems.Unreadable(path: "Sub/Prueba ñ.app/Contents")) { try UnpreservedItems(in: folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked)
    }
}
