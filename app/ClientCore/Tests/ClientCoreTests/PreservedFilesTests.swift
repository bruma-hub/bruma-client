// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

struct PreservedFilesTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var fileURL: URL { directory.appending(path: "PreservedFiles.json") }
    private var store: PreservedFilesStore { PreservedFilesStore(fileURL: fileURL) }
    private let files = PreservedFiles(accountName: "Ana", server: "cloud.example.com", location: URL(filePath: "/a b/ñ"))

    @Test func addsLoadsAndRemoves() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let others = PreservedFiles(accountName: "Bea", server: nil, location: URL(filePath: "/b"))
        #expect(try store.load() == [])
        try store.add(files)
        try store.add(others)
        #expect(try store.load() == [files, others])
        try store.remove(files.id)
        #expect(try store.load() == [others])
    }

    @Test func readsRecordsOfEarlierBuildsAndReplacesARecord() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let earlier = #"[{"id":"\#(files.id)","accountName":"Ana","server":"cloud.example.com","location":"file:///a%20b","date":0}]"#
        try Data(earlier.utf8).write(to: fileURL)
        #expect(try store.load().map(\.lostItems) == [[]])
        let removalID = UUID()
        let withNote = earlier.replacing(#""date""#, with: #""lostItems":[],"note":"interrupted","folderID":"\#(removalID)","date""#)
        try Data(withNote.utf8).write(to: fileURL)
        #expect(try store.load().map(\.notes) == [[.locationUnknown]])
        #expect(try store.load().map(\.removalID) == [removalID])

        let later = PreservedFiles(
            id: files.id, accountName: "Ana", server: nil, location: nil, separateItems: URL(filePath: "/c d"), lostItems: ["a", "b", "c", "d"], notes: [.locationUnknown, .notChecked], removalID: UUID()
        )
        try store.add(later)
        #expect(try store.load() == [later])
        #expect(later.problem?.contains("a, b, c and 1 more. The folder was turned off") == true)
        #expect(later.problem?.contains("macOS did not say where") == true)
        #expect(later.problem?.contains("“/c d”") == true)
        #expect(files.problem == nil)
    }

    @Test func keepsAnUnreadableFileAsideWhenAdding() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let contents = Data("{ not json".utf8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try contents.write(to: fileURL)

        #expect(throws: DecodingError.self) { try store.load() }
        try store.add(files)

        #expect(try store.load() == [files])
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0 != fileURL.lastPathComponent }
        #expect(names.count == 1)
        #expect(try names.first.map { try Data(contentsOf: directory.appending(path: $0)) } == contents)
    }

    @Test func changesNothingWhenTheFileCannotBeRead() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.add(files)
        let contents = try Data(contentsOf: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: fileURL.path)

        #expect(throws: CocoaError.self) { try store.add(files) }
        #expect(throws: CocoaError.self) { try store.remove(files.id) }

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        #expect(try Data(contentsOf: fileURL) == contents)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [fileURL.lastPathComponent])
    }

    @Test func onlyWhatIsNotThereIsMissing() throws {
        let parent = directory.appending(path: "closed")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path(percentEncoded: false))
            try? FileManager.default.removeItem(at: directory)
        }
        #expect(!PreservedFiles.isMissing(parent))
        #expect(PreservedFiles.isMissing(parent.appending(path: "kept ñ")))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: parent.path(percentEncoded: false))
        #expect(!PreservedFiles.isMissing(parent.appending(path: "kept ñ")))
    }
}

struct InstanceLockTests {
    @Test func onlyOneCopyHoldsIt() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "Instance.lock")

        var first = try InstanceLock(fileURL: fileURL)
        #expect(first != nil)
        #expect(try InstanceLock(fileURL: fileURL) == nil)
        first = nil
        #expect(try InstanceLock(fileURL: fileURL) != nil)
    }
}
