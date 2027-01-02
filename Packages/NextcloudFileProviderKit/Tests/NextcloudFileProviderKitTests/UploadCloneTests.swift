//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit
@testable import NextcloudFileProviderKit
import XCTest

final class UploadCloneTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var source: URL { directory.appendingPathComponent("source") }
    private var parent: URL { directory.appendingPathComponent("tmp", isDirectory: true) }
    private let contents = Data([1, 2, 3, 4])

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try contents.write(to: source)
    }

    override func tearDownWithError() throws {
        _ = chflags(source.path, 0)
        try FileManager.default.removeItem(at: directory)
    }

    private var left: [String] {
        get throws { try FileManager.default.contentsOfDirectory(atPath: parent.path) }
    }

    func testTheCloneKeepsTheContentsAndIsRemovedWithItsDirectory() throws {
        let clone = try UploadClone(of: source, in: parent)
        let handle = try FileHandle(forWritingTo: source)
        try handle.write(contentsOf: Data([9, 9]))
        try handle.close()

        XCTAssertEqual(try Data(contentsOf: clone.url), contents)
        XCTAssertTrue(try left.allSatisfy { $0.hasPrefix(UploadClone.directoryPrefix) })

        clone.remove()
        XCTAssertEqual(try left, [])
    }

    func testACloneOfALockedFileCanBeRemoved() throws {
        XCTAssertEqual(chflags(source.path, UInt32(UF_IMMUTABLE)), 0)

        let clone = try UploadClone(of: source, in: parent)
        XCTAssertEqual(try Data(contentsOf: clone.url), contents)
        clone.remove()

        XCTAssertEqual(try left, [])
    }

    func testACloneOfATransparentlyCompressedFileKeepsItsContents() throws {
        let compressed = directory.appendingPathComponent("compressed")
        let contents = try writeTransparentlyCompressedFile(at: compressed)

        let clone = try UploadClone(of: compressed, in: parent)
        defer { clone.remove() }

        XCTAssertEqual(try Data(contentsOf: clone.url), contents)
    }

    func testACopyCutShortIsRefusedAndLeavesNothing() throws {
        XCTAssertThrowsError(try UploadClone(of: source, in: parent, copy: { _, destination in try Data([1]).write(to: destination) })) {
            XCTAssertEqual($0 as? NKError, .changedWhileRead)
        }
        XCTAssertEqual(try left, [])
    }

    func testTheReserveIsDemandedAlsoForAClone() throws {
        XCTAssertNoThrow(try UploadClone(of: source, in: parent, freeBytes: { _ in UploadClone.reservedBytes }, canClone: { _, _ in true }).remove())

        XCTAssertThrowsError(try UploadClone(of: source, in: parent, freeBytes: { _ in UploadClone.reservedBytes - 1 }, canClone: { _, _ in true })) {
            XCTAssertEqual(($0 as? NKError)?.kind, .localStorageFull)
        }
        XCTAssertEqual(try left, [])
    }

    func testTheSizeIsDemandedTooWhereNoCloneIsPossible() throws {
        let needed = UploadClone.reservedBytes + Int64(contents.count)
        XCTAssertNoThrow(try UploadClone(of: source, in: parent, freeBytes: { _ in needed }, canClone: { _, _ in false }).remove())

        XCTAssertThrowsError(try UploadClone(of: source, in: parent, freeBytes: { _ in needed - 1 }, canClone: { _, _ in false }))
        XCTAssertEqual(try left, [])
    }

    func testAFileWhichCannotBeSetAsideLeavesNothing() throws {
        XCTAssertThrowsError(try UploadClone(of: directory.appendingPathComponent("absent"), in: parent))
        XCTAssertEqual(try left, [])
    }

    func testAFolderWhichCannotBeMadeReportsTheSystemsReason() throws {
        XCTAssertThrowsError(try UploadClone(of: source, in: source)) {
            XCTAssertNotEqual(($0 as? NKError)?.kind, .localStorageFull)
        }
    }

    func testTheVolumeOfTheTestsClones() {
        XCTAssertTrue(UploadClone.canClone(source, into: parent))
    }
}
