// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Reads the engine's log files of one account.
enum ReportLogs {
    /// As the engine writes dates, so that lines can be compared as text.
    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy.MM.dd HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    static func hasFiles(in directory: URL) -> Bool {
        !files(in: directory) { $0.hasSuffix(".jsonl") || $0.hasPrefix("problems-") }.isEmpty
    }

    /// The warnings and errors since then, the oldest first.
    static func warnings(in directory: URL, since: Date, isStopped: () -> Bool = { false }) -> [String] {
        let first = stamp(since)
        let all = files(in: directory) { $0.hasPrefix("problems-") && $0.hasSuffix(".log") }
            .flatMap { isStopped() ? [] : lines(of: $0) { date in date >= first } }
        // Each count of dropped lines holds the ones before it of its day.
        let counts = all.indices.filter { all[$0].contains(#""category":"ProblemLog""#) && all[$0].contains(#""dropped":"#) }
        let last = Dictionary(counts.map { (date(of: all[$0][...])?.prefix(10) ?? "", $0) }) { _, later in later }
        let superseded = Set(counts).subtracting(last.values)
        return all.indices.filter { !superseded.contains($0) }.map { all[$0] }
    }

    struct Detailed {
        let lines: [String]
        /// How many lines there are from the time of the problem.
        let around, leftOut, leftOutAround: Int
    }

    /// At most `limit` lines: those from `from` to `to` which are nearest to `time`, then the newest of the others.
    static func detailed(
        in directory: URL, around time: Date, from: Date, to: Date, limit: Int, isStopped: () -> Bool = { false }
    ) -> Detailed {
        let (first, middle, last) = (stamp(from), stamp(time), stamp(to))
        var before: [String] = [], after: [String] = [], others: [String] = []
        var total = 0, around = 0
        for file in files(in: directory, matching: { $0.hasSuffix(".jsonl") }) where !isStopped() {
            let all = lines(of: file) { _ in true }
            let near = all.filter { line in date(of: line[...]).map { $0 >= first && $0 <= last } == true }
            total += all.count
            around += near.count
            // Only what can still be taken is held, because the logs can be large.
            before += near.filter { (date(of: $0[...]) ?? "") <= middle }.suffix(limit)
            after += near.filter { (date(of: $0[...]) ?? "") > middle }.prefix(limit)
            others += all.filter { line in date(of: line[...]).map { $0 < first || $0 > last } == true }.suffix(limit)
        }
        before = sorted(before)
        after = sorted(after)
        let taken = min(before.count, max(limit - limit / 2, limit - after.count))
        let near = Array(before.suffix(taken)) + Array(after.prefix(limit - taken))
        let rest = Array(sorted(others).suffix(limit - near.count))
        return Detailed(
            lines: sorted(near + rest), around: around, leftOut: total - near.count - rest.count, leftOutAround: around - near.count
        )
    }

    // Several processes of the extension can write at the same time.
    private static func sorted(_ lines: [String]) -> [String] {
        lines.sorted { (date(of: $0[...]) ?? "") < (date(of: $1[...]) ?? "") }
    }

    private static func files(in directory: URL, matching: (String) -> Bool) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.filter(matching).sorted().map { directory.appending(path: $0) }
    }

    private static func lines(of file: URL, where isWanted: (Substring) -> Bool) -> [String] {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap { bytes in
            let line = String(decoding: bytes, as: UTF8.self)
            return date(of: line[...]).map(isWanted) == true ? line : nil
        }
    }

    private static func date(of line: Substring) -> Substring? {
        // The keys are sorted, so the entry's own date comes before any in its details.
        guard let key = line.range(of: #""date":""#) else { return nil }
        return line[key.upperBound...].prefix(23)
    }
}
