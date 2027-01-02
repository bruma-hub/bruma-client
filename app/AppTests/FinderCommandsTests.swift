// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing

/// What `project.yml` leaves to macOS in Finder's menu. That macOS shows the command takes a live check.
@Suite("Finder commands of macOS")
struct FinderCommandsTests {
    @Test func macOSOffersDownloadNow() throws {
        let project = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "project.yml")
        let lines = try String(contentsOf: project, encoding: .utf8).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }

        #expect(!lines.contains("NSExtensionFileProviderAllowsContextualMenuDownloadEntry: false"))
    }
}
