//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Folders for databases and other files of one test, removed when the test process ends.
enum TestFolder {
    /// Not removed earlier, because a request that outlives its test can still use the database in it.
    private static let folderOfThisRun: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NextcloudFileProviderKitTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = atexit_b {
            try? FileManager.default.removeItem(at: folder)
        }
        precondition(result == 0, "Could not register the removal of the test folders.")
        return folder
    }()

    static func make() -> URL {
        let folder = folderOfThisRun.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
