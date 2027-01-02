// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What folders which are gone left behind when deleting them failed: log files and the list of recent transfers, which hold names. No extension runs for them to delete them.
public enum LeftoverLogs {
    /// `directory` holds one directory for each folder, named by its identifier. Only these are deleted in it.
    public static func delete(in directory: URL, keeping ids: Set<UUID>) throws {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for name in names {
            guard let id = UUID(uuidString: name), !ids.contains(id) else { continue }
            for leftover in ["Logs", "recent.json", "tmp"] {
                do {
                    try FileManager.default.removeItem(at: directory.appending(path: "\(name)/\(leftover)"))
                } catch CocoaError.fileNoSuchFile {}
            }
        }
    }
}
