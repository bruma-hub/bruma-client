//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

/// When this process first asked; files older than that belong to no operation of it.
let processStart = Date()

/// Marks the extension's own temporary directory as used by a process for as long as the value lives. Two processes of the extension can run at once.
final class TemporaryFilesUse: Sendable {
    static let marksName = "processes"
    static let shared = TemporaryFilesUse(in: FileManager.default.temporaryDirectory, start: processStart)

    private let marks: URL
    private let start: Date
    /// Open and locked while this process lives; the system releases the lock when it ends in any way.
    private let mark: Int32

    init(in directory: URL, start: Date) {
        marks = directory.appendingPathComponent(Self.marksName, isDirectory: true)
        self.start = start
        try? FileManager.default.createDirectory(at: marks, withIntermediateDirectories: true)
        let name = UUID().uuidString
        // Hidden until it is locked and written.
        let unfinished = marks.appendingPathComponent("." + name)
        mark = open(unfinished.path, O_CREAT | O_WRONLY, 0o600)
        guard mark >= 0 else { return }
        flock(mark, LOCK_EX | LOCK_NB)
        let text = Array(String(start.timeIntervalSinceReferenceDate).utf8)
        _ = write(mark, text, text.count)
        rename(unfinished.path, marks.appendingPathComponent(name).path)
    }

    deinit {
        if mark >= 0 { close(mark) }
    }

    /// The start of the oldest process still running. No running transfer uses what is older.
    var oldestStart: Date {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: marks.path) else { return .distantPast }
        var oldest = start
        for name in names where !name.hasPrefix(".") {
            let url = marks.appendingPathComponent(name)
            let other = open(url.path, O_RDONLY)
            guard other >= 0 else { continue }
            defer { close(other) }
            if flock(other, LOCK_EX | LOCK_NB) == 0 {
                unlink(url.path)
                continue
            }
            let seconds = (try? String(contentsOf: url, encoding: .utf8)).flatMap { TimeInterval($0) }
            oldest = min(oldest, seconds.map { Date(timeIntervalSinceReferenceDate: $0) } ?? .distantPast)
        }
        return oldest
    }
}

/// Deletes what an earlier process left: with `everything` all of it, else the downloads, named as this engine and NextcloudKit
/// name them. A directory stays while anything in it is not older than `date`. A clone of an upload, which has the dates of
/// its file, is deleted whenever no upload holds it.
func removeTemporaryFiles(in directory: URL, createdBefore date: Date, everything: Bool = false) {
    let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
    for item in items {
        let name = item.lastPathComponent
        if name.hasPrefix(UploadClone.directoryPrefix) {
            if !UploadClone.isHeld(item) {
                try? FileManager.default.removeItem(at: item)
            }
            continue
        }
        let isDownload = UUID(uuidString: name) != nil || name.hasPrefix(".nextcloud-download-")
        guard name != TemporaryFilesUse.marksName, everything || isDownload, isWhole(item, createdBefore: date) else { continue }
        try? FileManager.default.removeItem(at: item)
    }
}

private func isWhole(_ item: URL, createdBefore date: Date) -> Bool {
    func isOlder(_ url: URL) -> Bool {
        guard let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate else { return false }
        return created < date
    }
    let contents = FileManager.default.enumerator(at: item, includingPropertiesForKeys: [.creationDateKey])
    return isOlder(item) && (contents?.allObjects as? [URL] ?? []).allSatisfy(isOlder)
}
