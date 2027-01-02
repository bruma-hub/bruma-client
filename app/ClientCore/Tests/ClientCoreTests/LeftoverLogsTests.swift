// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Testing

struct LeftoverLogsTests {
    @Test func onlyTheLogsOfFoldersWhichAreGoneAreDeleted() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LeftoverLogsTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (kept, gone) = (UUID(), UUID())
        let files = [kept, gone].flatMap { id in
            ["\(id.uuidString)/Logs/problems-2026-12-31.log", "\(id.uuidString)/\(id.uuidString).sqlite"]
        } + ["Other/Logs/a.log"]
        for file in files {
            let url = directory.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }

        try LeftoverLogs.delete(in: directory, keeping: [kept])

        let left = files.filter { FileManager.default.fileExists(atPath: directory.appending(path: $0).path) }
        #expect(left == [files[0], files[1], files[3], files[4]])
        try LeftoverLogs.delete(in: directory.appending(path: "missing"), keeping: [])
    }

    @Test func theListOfARemovedAccountGoesWithItsLogs() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LeftoverLogsTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (kept, gone) = (UUID(), UUID())
        let files = [kept, gone].map { directory.appending(path: "\($0.uuidString)/recent.json") }
        for url in files {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("[]".utf8).write(to: url)
        }

        try LeftoverLogs.delete(in: directory, keeping: [kept])

        #expect(files.map { FileManager.default.fileExists(atPath: $0.path) } == [true, false])
    }
}
