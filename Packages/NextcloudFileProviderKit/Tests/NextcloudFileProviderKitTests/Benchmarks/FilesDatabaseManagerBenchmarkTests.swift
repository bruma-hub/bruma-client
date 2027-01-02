//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import TestInterface
import XCTest

///
/// Timing benchmarks for the metadata database, run only when `NCFPK_BENCHMARKS=1` is set.
///
/// The benchmarks use a file-backed database and XCTest's `measure(metrics:options:)` to report timing and memory metrics.
///
/// Each iteration builds its own fixture outside of the measured interval.
///
final class FilesDatabaseManagerBenchmarkTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "benchUser", id: "benchUserId", serverUrl: "https://bench.nc.com", password: "abcd"
    )

    static let environmentKey = "NCFPK_BENCHMARKS"
    static let iterationCount = 5
    static let flatFolderChildCount = 7000
    static let paginatedFolderChildCount = 2000
    static let workingSetRowCount = 20000
    static let workingSetChangedRowCount = 500
    static let treeDirectoryCount = 1000
    static let treeChildCount = 100
    static let renamedSubdirectoryCount = 100
    static let renamedFilesPerSubdirectory = 1000

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment[Self.environmentKey] == "1",
            "Benchmarks run only with \(Self.environmentKey)=1."
        )
    }

    private func makeManager() -> FilesDatabaseManager {
        try! FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: makeDatabaseDirectory(),
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("benchmark"),
            log: FileProviderLogMock()
        )
    }

    private func makeFile(index: Int, parentUrl: String, etag: String) -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: "file-\(index)", fileName: "file-\(index).txt", account: Self.account)
        metadata.serverUrl = parentUrl
        metadata.etag = etag
        metadata.fileId = String(index)
        metadata.uploaded = true
        metadata.size = Int64(index)
        return metadata
    }

    private func makeDirectory(ocId: String, fileName: String, parentUrl: String, etag: String) -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: ocId, fileName: fileName, account: Self.account)
        metadata.directory = true
        metadata.serverUrl = parentUrl
        metadata.etag = etag
        metadata.uploaded = true
        return metadata
    }

    private var measureOptions: XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = Self.iterationCount
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        return options
    }

    ///
    /// A folder with many files is renamed while another write waits for the database.
    ///
    func testBenchmarkRenameDirectoryWithManyDescendants() throws {
        let debugLogging = UserDefaults.standard.object(forKey: "debugLoggingEnabled")
        UserDefaults.standard.set(false, forKey: "debugLoggingEnabled")
        defer { UserDefaults.standard.set(debugLogging, forKey: "debugLoggingEnabled") }

        let childCount = Self.renamedSubdirectoryCount * Self.renamedFilesPerSubdirectory
        let parentUrl = Self.account.davFilesUrl
        var renames: [Duration] = []
        var waits: [Duration] = []

        for _ in 0 ..< 3 {
            let manager = makeManager()
            try manager.database.writer.write { db in
                try ItemMetadataRecord(makeDirectory(ocId: "big", fileName: "Big", parentUrl: parentUrl, etag: "v1")).upsertRow(db)
                for directory in 0 ..< Self.renamedSubdirectoryCount {
                    try ItemMetadataRecord(makeDirectory(ocId: "sub-\(directory)", fileName: "sub-\(directory)", parentUrl: parentUrl + "/Big", etag: "v1")).upsertRow(db)
                    for file in 0 ..< Self.renamedFilesPerSubdirectory {
                        let index = directory * Self.renamedFilesPerSubdirectory + file
                        try ItemMetadataRecord(makeFile(index: index, parentUrl: parentUrl + "/Big/sub-\(directory)", etag: "v1")).upsertRow(db)
                    }
                }
                try db.execute(sql: "UPDATE itemMetadata SET reportedRevision = revision")
            }

            let clock = ContinuousClock()
            let renamed = DispatchGroup()
            let started = clock.now
            DispatchQueue.global().async(group: renamed) {
                _ = manager.renameDirectoryAndPropagateToChildren(ocId: "big", newServerUrl: parentUrl, newFileName: "Renamed")
            }
            Thread.sleep(forTimeInterval: 0.05)
            waits.append(clock.measure { manager.addItemMetadata(makeFile(index: childCount, parentUrl: parentUrl, etag: "v1")) })
            renamed.wait()
            renames.append(clock.now - started)

            XCTAssertEqual(manager.itemMetadata(ocId: "file-0")?.serverUrl, parentUrl + "/Renamed/sub-0")
        }

        BenchmarkReport.print("rename-directory", items: childCount, durations: renames)
        BenchmarkReport.print("write-waiting-for-rename", items: childCount, durations: waits)
    }

    ///
    /// A flat folder: one cold pass creating every child, then one warm pass where every etag changed.
    ///
    func testBenchmarkDepth1BatchWriteFlatFolder() {
        let folderUrl = Self.account.davFilesUrl + "/Bench"
        let folder = makeDirectory(ocId: "bench-folder", fileName: "Bench", parentUrl: Self.account.davFilesUrl, etag: "folder-v1")
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: measureOptions) {
            let manager = makeManager()
            let cold = [folder] + (0 ..< Self.flatFolderChildCount).map { makeFile(index: $0, parentUrl: folderUrl, etag: "v1") }
            var warmFolder = folder
            warmFolder.etag = "folder-v2"
            let warm = [warmFolder] + (0 ..< Self.flatFolderChildCount).map { makeFile(index: $0, parentUrl: folderUrl, etag: "v2") }

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            let coldChangeSet = try? manager.listingMerge.reconcileDepth1Read(account: Self.account.ncKitAccount, serverUrl: folderUrl, updatedMetadatas: cold, keepExistingDownloadState: true, preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()).changes
            let warmChangeSet = try? manager.listingMerge.reconcileDepth1Read(account: Self.account.ncKitAccount, serverUrl: folderUrl, updatedMetadatas: warm, keepExistingDownloadState: true, preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()).changes
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(coldChangeSet?.created.count, Self.flatFolderChildCount + 1)
            XCTAssertEqual(warmChangeSet?.updated.count, Self.flatFolderChildCount + 1)
        }

        BenchmarkReport.print("Depth1BatchWriteFlatFolder", items: 2 * (Self.flatFolderChildCount + 1), durations: durations)
    }

    ///
    /// Measure persistence of a paginated folder listing on a cold database, followed by an unchanged warm pass.
    /// The target directory shares the first response page with the first children. The inputs are already converted to metadata.
    ///
    func testBenchmarkPersistPaginatedMetadata() {
        let folderUrl = Self.account.davFilesUrl + "/Bench"
        var target = makeDirectory(ocId: "bench-folder", fileName: "Bench", parentUrl: Self.account.davFilesUrl, etag: "folder-v1")
        target.visitedDirectory = true
        let rows = [target] + (0 ..< Self.paginatedFolderChildCount).map { makeFile(index: $0, parentUrl: folderUrl, etag: "v1") }
        let pageSize = Enumerator.defaultBatchSize
        let pages = stride(from: 0, to: rows.count, by: pageSize).map { offset in
            let end = min(offset + pageSize, rows.count)
            return (target: offset == 0 ? target : nil, children: Array(rows[max(1, offset) ..< end]))
        }
        let expectedPageIds = pages.map { $0.children.map(\.ocId) }
        let expectedEtags = Dictionary(uniqueKeysWithValues: rows.map { ($0.ocId, $0.etag) })
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: measureOptions) {
            let manager = makeManager()

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            let cold = pages.map { manager.listingPages.persistPaginatedMetadata(target: $0.target, children: $0.children) }
            let warm = pages.map { manager.listingPages.persistPaginatedMetadata(target: $0.target, children: $0.children) }
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(cold.compactMap { $0?.map(\.ocId) }, expectedPageIds)
            XCTAssertEqual(warm.compactMap { $0?.map(\.ocId) }, expectedPageIds)
            let stored = manager.itemMetadatas(account: Self.account.ncKitAccount)
            XCTAssertEqual(stored.count, rows.count)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: stored.map { ($0.ocId, $0.etag) }), expectedEtags)
            XCTAssertEqual(stored.first { $0.ocId == target.ocId }?.visitedDirectory, true)
        }

        BenchmarkReport.print("PersistPaginatedMetadataColdAndWarm", items: 2 * rows.count, durations: durations)
    }

    ///
    /// The push-notification lookup: many file identifiers, none of which belong to this domain, against a large table.
    ///
    func testBenchmarkContainsAnyItemMetadata() {
        let folderUrl = Self.account.davFilesUrl + "/Bench"
        let absentIds = Set((1_000_000 ..< 1_005_000).map(String.init))
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric()], options: measureOptions) {
            let manager = makeManager()
            for index in 0 ..< Self.workingSetRowCount {
                manager.addItemMetadata(makeFile(index: index, parentUrl: folderUrl, etag: "v1"))
            }

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            let found = manager.containsAnyItemMetadata(fileIds: absentIds)
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertFalse(found)
        }

        BenchmarkReport.print("ContainsAnyItemMetadata", items: absentIds.count, durations: durations)
    }

    ///
    /// Writes which carry local-only state and are therefore committed with full synchronization.
    ///
    func testBenchmarkDurableLocalStateWrites() {
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric()], options: measureOptions) {
            let manager = makeManager()
            let rows = (0 ..< 500).map { makeFile(index: $0, parentUrl: Self.account.davFilesUrl, etag: "v1") }
            for row in rows {
                manager.addItemMetadata(row)
            }

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            for row in rows {
                _ = try? manager.set(keepDownloaded: true, for: row)
                manager.deleteItemMetadata(ocId: row.ocId)
            }
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(manager.itemMetadata(ocId: "file-0")?.keepDownloaded, true)
        }

        BenchmarkReport.print("DurableLocalStateWrites", items: 1000, durations: durations)
    }

    ///
    /// The working-set scan over a large materialized set where only a few rows changed after the anchor.
    ///
    func testBenchmarkPendingWorkingSetChanges() {
        let folderUrl = Self.account.davFilesUrl + "/Bench"
        let anchor = Date()
        let before = anchor.addingTimeInterval(-3600)
        let after = anchor.addingTimeInterval(60)
        var durations: [Duration] = []

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: measureOptions) {
            let manager = makeManager()
            for index in 0 ..< Self.workingSetRowCount {
                var row = makeFile(index: index, parentUrl: folderUrl, etag: "v1")
                row.downloaded = true
                row.syncTime = index < Self.workingSetChangedRowCount ? after : before
                manager.addItemMetadata(row)
            }

            let clock = ContinuousClock()
            startMeasuring()
            let start = clock.now
            let changes = manager.pendingWorkingSetChanges(since: anchor)!
            durations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(changes.updated.count, Self.workingSetChangedRowCount)
            XCTAssertEqual(changes.deleted.count, 0)
        }

        BenchmarkReport.print("PendingWorkingSetChanges", items: Self.workingSetRowCount, durations: durations)
    }

    ///
    /// The shape a folder walk leaves behind: many visited directories, each with children the folder pages just handed to the system.
    ///
    /// Reports the derivation before any page was marked as reported (every child is a working-set change), after every page was marked (nothing is), and the cost of marking one page.
    ///
    func testBenchmarkPendingWorkingSetChangesAfterAFolderWalk() {
        let anchor = Date().addingTimeInterval(-3600)
        var unreportedDurations: [Duration] = []
        var reportedDurations: [Duration] = []
        var markDurations: [Duration] = []

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: measureOptions) {
            let manager = makeManager()
            var pages: [[SendableItemMetadata]] = []
            for directoryIndex in 0 ..< Self.treeDirectoryCount {
                let directoryUrl = Self.account.davFilesUrl + "/Dir-\(directoryIndex)"
                let directory = makeDirectory(ocId: "dir-\(directoryIndex)", fileName: "Dir-\(directoryIndex)", parentUrl: Self.account.davFilesUrl, etag: "v1")
                let children = (0 ..< Self.treeChildCount).map { makeFile(index: directoryIndex * Self.treeChildCount + $0, parentUrl: directoryUrl, etag: "v1") }
                let changes = try? manager.listingMerge.reconcileDepth1Read(account: Self.account.ncKitAccount, serverUrl: directoryUrl, updatedMetadatas: [directory] + children, keepExistingDownloadState: true, preserveDeletedTarget: false, recordVisit: true, listedWithoutStoredRow: [], storedAtListingStart: nil, readStartedAt: Date()).changes
                pages.append(changes?.created ?? [])
            }
            let itemCount = Self.treeDirectoryCount * (Self.treeChildCount + 1)
            XCTAssertEqual(pages.reduce(0) { $0 + $1.count }, itemCount)

            let clock = ContinuousClock()
            startMeasuring()
            var start = clock.now
            let unreported = manager.pendingWorkingSetChanges(since: anchor)!
            unreportedDurations.append(clock.now - start)

            start = clock.now
            manager.markReported(pages[0])
            markDurations.append(clock.now - start)
            for page in pages.dropFirst() {
                manager.markReported(page)
            }

            start = clock.now
            let reported = manager.pendingWorkingSetChanges(since: anchor)!
            reportedDurations.append(clock.now - start)
            stopMeasuring()

            XCTAssertEqual(unreported.updated.count, itemCount, "Before the pages are marked, every visited directory and every child is a working-set change.")
            XCTAssertEqual(reported.updated.count, 0, "After the pages are marked, nothing is.")
        }

        let itemCount = Self.treeDirectoryCount * (Self.treeChildCount + 1)
        BenchmarkReport.print("PendingWorkingSetChangesAfterFolderWalkUnreported", items: itemCount, durations: unreportedDurations)
        BenchmarkReport.print("PendingWorkingSetChangesAfterFolderWalkReported", items: itemCount, durations: reportedDurations)
        BenchmarkReport.print("MarkReportedPage", items: Self.treeChildCount + 1, durations: markDurations)
    }
}
