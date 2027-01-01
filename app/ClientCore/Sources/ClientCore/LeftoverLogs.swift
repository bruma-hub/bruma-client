// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The log files of folders which are gone, left when deleting them failed. No extension runs for them to delete them.
public enum LeftoverLogs {
    /// `directory` holds one directory for each folder, named by its identifier. Only the logs in it are deleted.
    public static func delete(in directory: URL, keeping ids: Set<UUID>) throws {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for name in names {
            guard let id = UUID(uuidString: name), !ids.contains(id) else { continue }
            do {
                try FileManager.default.removeItem(at: directory.appending(path: "\(name)/Logs"))
            } catch CocoaError.fileNoSuchFile {}
        }
    }
}
