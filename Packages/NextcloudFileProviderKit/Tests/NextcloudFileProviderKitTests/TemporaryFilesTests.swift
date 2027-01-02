//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import XCTest

final class TemporaryFilesTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let chunkFolder = chunkUploadIdentifier(forItemWithIdentifier: "ocid", fileSize: 3, modificationDate: Date(), chunkSize: 3)
    private let item = UUID().uuidString
    private let staging = ".nextcloud-download-" + UUID().uuidString
    private let partial = "CFNetworkDownload_1.tmp"

    override func setUpWithError() throws {
        for name in [item, chunkFolder, staging, partial] {
            try make(name)
        }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func make(_ name: String, created: Date? = nil) throws {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if let created {
            try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        }
    }

    private func names() throws -> Set<String> {
        try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)).subtracting([TemporaryFilesUse.marksName])
    }

    func testDeletesOnlyDownloadsOfAnEarlierProcess() throws {
        removeTemporaryFiles(in: directory, createdBefore: .distantPast)
        XCTAssertEqual(try names().count, 4)

        removeTemporaryFiles(in: directory, createdBefore: .distantFuture)
        XCTAssertEqual(try names(), [chunkFolder, partial])
    }

    func testEmptiesEverythingOldButNotADirectoryInUse() throws {
        let start = Date(timeIntervalSinceNow: -60)
        try make("old", created: start.addingTimeInterval(-60))
        try make("reused/new")
        try make("reused", created: start.addingTimeInterval(-60))
        try make(TemporaryFilesUse.marksName)

        removeTemporaryFiles(in: directory, createdBefore: start, everything: true)
        XCTAssertEqual(try names(), [item, chunkFolder, staging, partial, "reused"])

        removeTemporaryFiles(in: directory, createdBefore: .distantFuture, everything: true)
        XCTAssertEqual(try names(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(TemporaryFilesUse.marksName).path))
    }

    func testFilesOfAProcessStillRunningAreNotOld() throws {
        let earlier = Date(timeIntervalSinceReferenceDate: 100)
        let later = Date(timeIntervalSinceReferenceDate: 200)
        var first: TemporaryFilesUse? = TemporaryFilesUse(in: directory, start: earlier)
        let second = TemporaryFilesUse(in: directory, start: later)
        XCTAssertEqual(second.oldestStart, earlier)

        XCTAssertNotNil(first)
        first = nil
        XCTAssertEqual(second.oldestStart, later)
    }

    func testACloneStaysWhileItIsHeldAndNoLonger() throws {
        let file = directory.appendingPathComponent(partial).appendingPathComponent("file")
        try Data([1]).write(to: file)
        let clone = try UploadClone(of: file, in: directory)
        let folder = clone.url.deletingLastPathComponent()

        removeTemporaryFiles(in: directory, createdBefore: .distantFuture)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clone.url.path))

        clone.remove()
        // As a process leaves it which ends while it sends: nobody holds the directory.
        try make(folder.lastPathComponent)
        removeTemporaryFiles(in: directory, createdBefore: .distantPast)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}
