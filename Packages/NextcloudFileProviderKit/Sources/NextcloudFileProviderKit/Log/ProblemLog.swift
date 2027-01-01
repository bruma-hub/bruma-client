//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
import Foundation

/// The errors and faults of the last 14 days, because the detailed log is deleted after one. A day has two files of limited size, and the older one is replaced when the newer one is full.
///
/// A repeated error is written once. How often it happened is written at 10, 100, 1000 times and so on, and by ``flush()``.
struct ProblemLog {
    static let keptDays = 14
    static let longestSegment = 128 * 1024
    static let longestLine = 16 * 1024
    private static let mostRepeats = 500
    private static let longestValue = 1000

    private struct Repeat {
        let line: Data
        let first: Date
        var last: Date
        var count = 1
        var written = 1
    }

    let directory: URL
    private var prunedDay: String?
    /// The errors of ``prunedDay``, by a hash of their whole line without its date.
    private var repeats: [String: Repeat] = [:]
    private let days: DateFormatter
    private let times: DateFormatter

    init(directory: URL) {
        self.directory = directory
        days = DateFormatter()
        days.locale = Locale(identifier: "en_US_POSIX")
        days.dateFormat = "yyyy-MM-dd"
        times = DateFormatter()
        times.locale = days.locale
        times.dateFormat = "yyyy.MM.dd HH:mm:ss.SSS"
    }

    mutating func append(_ line: Data, at date: Date) {
        let day = days.string(from: date)
        if day != prunedDay {
            flush()
            repeats = [:]
            prune(at: date)
        }

        var key = String(decoding: line, as: UTF8.self)
        if let range = key.range(of: #""date":"[^"]*""#, options: .regularExpression) {
            key.removeSubrange(range)
        }

        // Of the whole line, so that lines which differ in what is left out below are not counted as one.
        key = SHA256.hash(data: Data(key.utf8)).description

        if var known = repeats[key] {
            known.last = date
            known.count += 1
            if known.count == known.written * 10 { writeCount(of: &known) }
            repeats[key] = known
            return
        }

        if repeats.count == Self.mostRepeats {
            flush()
            repeats = [:]
        }
        let short = shortened(line)
        repeats[key] = Repeat(line: short, first: date, last: date)
        write(short, at: date)
    }

    // A long value is left out whole, because a secret cut in two would not be found in it later.
    private func shortened(_ line: Data) -> Data {
        guard line.count > Self.longestLine, var entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return line }
        entry = entry.mapValues(leavingOutLongValues)
        if let short = encoded(entry), short.count <= Self.longestLine { return short }
        entry["details"] = [String: Any]()
        return encoded(entry) ?? line
    }

    private func leavingOutLongValues(_ value: Any) -> Any {
        if let text = value as? String { return text.utf8.count > Self.longestValue ? "[left out]" : text }
        if let dictionary = value as? [String: Any] { return dictionary.mapValues(leavingOutLongValues) }
        if let array = value as? [Any] { return array.prefix(20).map(leavingOutLongValues) }
        return value
    }

    /// Writes how often the errors happened which repeated since that was last written.
    mutating func flush() {
        for (key, var known) in repeats.sorted(by: { $0.value.first < $1.value.first }) where known.count > known.written {
            writeCount(of: &known)
            repeats[key] = known
        }
    }

    private func writeCount(of known: inout Repeat) {
        known.written = known.count
        guard var entry = try? JSONSerialization.jsonObject(with: known.line) as? [String: Any] else { return }
        entry["count"] = known.count
        entry["first"] = times.string(from: known.first)
        entry["date"] = times.string(from: known.last)
        if let line = encoded(entry) { write(line, at: known.last) }
    }

    private func encoded(_ entry: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
    }

    private func write(_ line: Data, at date: Date) {
        let day = days.string(from: date)
        let file = directory.appendingPathComponent("problems-\(day).log").path
        var marker: Data?
        // Appending, because a replaced instance of the extension can still write.
        var descriptor = open(file, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        if descriptor >= 0 {
            let size = lseek(descriptor, 0, SEEK_END)
            if size > 0, Int(size) + line.count + 1 > Self.longestSegment {
                close(descriptor)
                let older = directory.appendingPathComponent("problems-\(day).1.log")
                marker = droppedMarker(replacing: older, keeping: URL(fileURLWithPath: file), at: date)
                rename(file, older.path)
                descriptor = open(file, O_WRONLY | O_APPEND | O_CREAT, 0o600)
            }
        }
        // The directory is gone with a removed account, and is not made again.
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        for line in [marker, line].compactMap({ $0 }) {
            _ = (line + Data("\n".utf8)).withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        }
    }

    /// Says how many lines of the day are lost, and from when, once the older file is replaced. The count of the file which
    /// stays holds what was lost before, and this one takes it over. Nil if there is no file to replace.
    private func droppedMarker(replacing older: URL, keeping newer: URL, at date: Date) -> Data? {
        guard let replaced = entries(of: older) else { return nil }
        let before = entries(of: newer)?.last { $0["dropped"] != nil }
        let lost = replaced.filter { $0["dropped"] == nil }
        var entry: [String: Any] = [
            "category": "ProblemLog", "constant": true, "date": times.string(from: date), "details": [String: Any](),
            "dropped": (before?["dropped"] as? Int ?? 0) + lost.count, "level": "error",
            "message": "Older lines were dropped to stay within the size limit. This counts all of the day so far.",
        ]
        entry["from"] = before?["from"] ?? lost.first.flatMap { $0["first"] ?? $0["date"] }
        entry["to"] = lost.last?["date"] ?? before?["to"]
        return encoded(entry)
    }

    // A line which cannot be read counts as a line.
    private func entries(of file: URL) -> [[String: Any]]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return data.split(separator: UInt8(ascii: "\n")).map { bytes in
            (try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any]) ?? [:]
        }
    }

    mutating func prune(at date: Date) {
        prunedDay = days.string(from: date)
        guard let first = Calendar.current.date(byAdding: .day, value: 1 - Self.keptDays, to: date) else { return }
        let oldest = "problems-\(days.string(from: first))"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix("problems-") && name.prefix(oldest.count) < oldest {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
