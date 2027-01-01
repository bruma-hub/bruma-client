//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import os
@testable import NextcloudFileProviderKit
import XCTest

final class ProblemLogTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ProblemLogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func makeLog() -> FileProviderLog {
        FileProviderLog(fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), logsDirectory: directory)
    }

    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("problems-") }.sorted()
    }

    private func kept() throws -> String {
        try files().map { try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8) }.joined()
    }

    private func lines() throws -> [[String: Any]] {
        try kept().split(separator: "\n").map { try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
    }

    func testOnlyErrorsAndFaultsAreKept() async throws {
        let log = makeLog()
        for level in [OSLogType.debug, .info, .error, .fault] {
            await log.write(category: "Test", level: level, message: "level \(level.rawValue)", details: [:], file: #file, function: #function, line: #line)
        }

        XCTAssertEqual(try lines().compactMap { $0["level"] as? String }, ["error", "fault"])
    }

    func testALiteralMessageIsMarkedAndAnInterpolatedOneIsNot() async throws {
        let log = makeLog()
        let logger = FileProviderLogger(category: "Test", log: log)
        let name = "Payroll.xlsx"

        logger.error("Could not move the item.", [.name: name])
        logger.error("Could not move \(name).")
        try await waitForLines(2)

        let marked = try lines().filter { $0["constant"] as? Bool == true }.compactMap { $0["message"] as? String }
        XCTAssertEqual(marked, ["Could not move the item."])
    }

    private func waitForLines(_ count: Int) async throws {
        let isWritten = try await waitForCondition { (try? lines().count) ?? 0 >= count }
        XCTAssertTrue(isWritten)
    }

    func testWhatIsOlderThanFourteenDaysIsDeleted() throws {
        var log = ProblemLog(directory: directory)
        let today = Date()
        log.append(Data("old".utf8), at: today.addingTimeInterval(-14 * 86400))
        log.append(Data("kept".utf8), at: today.addingTimeInterval(-13 * 86400))
        log.append(Data("new".utf8), at: today)

        XCTAssertEqual(try kept(), "kept\nnew\n")
    }

    func testTheNewestLinesOfADayAreKeptWithinTheSizeLimit() throws {
        var log = ProblemLog(directory: directory)
        let today = Date()
        let filler = String(repeating: "x", count: 1000)
        for index in 0 ..< 600 {
            log.append(Data("\(index) \(filler)".utf8), at: today)
        }

        XCTAssertEqual(try files().count, 2)
        for file in try files() {
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file).path)[.size] as? Int)
            XCTAssertLessThanOrEqual(size, ProblemLog.longestSegment)
        }
        XCTAssertTrue(try kept().contains("599 "))
    }

    private func writeHuge(_ log: FileProviderLog, name: Character) async {
        let details: [FileProviderLogDetailKey: (any Sendable)?] = [.item: "id7", .name: String(repeating: name, count: 100_000)]
        await log.write(category: "Test", level: .error, message: "Too much.", details: details, file: #file, function: #function, line: 1)
    }

    func testAHugeLineKeepsItsShortDetails() async throws {
        let log = makeLog()

        await writeHuge(log, name: "n")

        let line = try XCTUnwrap(try lines().first)
        XCTAssertEqual(line["message"] as? String, "Too much.")
        let details = try XCTUnwrap(line["details"] as? [String: Any])
        XCTAssertEqual(details["item"] as? String, "id7")
        XCTAssertEqual(details["name"] as? String, "[left out]")
        XCTAssertLessThan(try kept().utf8.count, ProblemLog.longestLine)
    }

    func testHugeLinesWhichDifferAreNotCountedAsOne() async throws {
        let log = makeLog()

        for name in ["a", "b", "a"] as [Character] {
            await writeHuge(log, name: name)
        }
        await log.flushProblems()

        XCTAssertEqual(try lines().compactMap { $0["count"] as? Int }, [2])
        XCTAssertEqual(try lines().count, 3)
    }

    private func error(_ message: String, second: Int) -> Data {
        Data(#"{"category":"Test","date":"2026.12.31 10:00:\#(String(format: "%02d", second % 60)).000","details":{},"level":"error","message":"\#(message)"}"#.utf8)
    }

    func testARepeatedErrorIsWrittenOnceWithItsCountAndTimes() throws {
        var log = ProblemLog(directory: directory)
        let today = Date()
        for second in 0 ..< 3 {
            log.append(error("Again.", second: second), at: today.addingTimeInterval(TimeInterval(second)))
        }
        XCTAssertEqual(try lines().count, 1)

        log.flush()
        log.flush()

        let written = try lines()
        XCTAssertEqual(written.count, 2)
        let summary = try XCTUnwrap(written.last)
        XCTAssertEqual(summary["count"] as? Int, 3)
        XCTAssertNotNil(summary["first"] as? String)
        XCTAssertEqual(summary["message"] as? String, "Again.")
    }

    func testAnOlderErrorSurvivesAStorm() throws {
        var log = ProblemLog(directory: directory)
        let today = Date()
        log.append(error("The first one.", second: 0), at: today)
        for second in 0 ..< 5000 {
            log.append(error("Again.", second: second), at: today)
        }
        log.flush()

        XCTAssertTrue(try kept().contains("The first one."))
        XCTAssertEqual(try lines().compactMap { $0["count"] as? Int }.max(), 5000)
        XCTAssertLessThan(try lines().count, 10)
    }

    func testWhatIsDroppedIsSaid() throws {
        var log = ProblemLog(directory: directory)
        let today = Date()
        let filler = String(repeating: "x", count: 1000)
        for index in 0 ..< 600 {
            log.append(error("\(index) \(filler)", second: index), at: today)
        }

        let all = try lines()
        let marker = try XCTUnwrap(all.filter { $0["dropped"] != nil }.max { ($0["dropped"] as? Int ?? 0) < ($1["dropped"] as? Int ?? 0) })
        let stayed = all.filter { $0["dropped"] == nil }.count
        XCTAssertEqual((marker["dropped"] as? Int ?? 0) + stayed, 600)
        XCTAssertNotNil(marker["from"] as? String)
        XCTAssertNotNil(marker["to"] as? String)
        XCTAssertEqual(marker["constant"] as? Bool, true)
    }

    func testOnlyTheOwnerCanReadTheFiles() throws {
        var log = ProblemLog(directory: directory)
        log.append(error("x", second: 0), at: Date())

        let file = directory.appendingPathComponent(try XCTUnwrap(try files().first)).path
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int, 0o600)
    }

    func testTheDailyCleanupOfTheDetailedLogLeavesThemAlone() async throws {
        var log = ProblemLog(directory: directory)
        log.append(Data("yesterday".utf8), at: Date().addingTimeInterval(-2 * 86400))
        let detailed = makeLog()

        await detailed.write(category: "Test", level: .info, message: "start", details: [:], file: #file, function: #function, line: #line)

        XCTAssertEqual(try kept(), "yesterday\n")
    }
}
