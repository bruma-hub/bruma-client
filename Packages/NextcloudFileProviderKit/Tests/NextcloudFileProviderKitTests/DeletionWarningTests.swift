//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import os
import Testing
@testable import TestInterface

extension DatabaseTestSuites {
    /// What folders tell the rules of the system's deletion alert.
    @Suite("Deletion warning")
    struct DeletionWarningTests {
        let manager = DatabaseTestSuites.makeManager()
        private let remote = MockRemoteInterface(account: DatabaseTestSuites.account)
        private let root = DatabaseTestSuites.account.davFilesUrl

        @discardableResult
        private func folder(_ name: String, in parent: String? = nil) throws -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: name, fileName: name, serverUrl: parent ?? root)
            metadata.directory = true
            try manager.insertForTesting(metadata)
            return metadata
        }

        @discardableResult
        private func files(_ range: ClosedRange<Int>, in parent: String) throws -> [SendableItemMetadata] {
            try range.map { number in
                let file = DatabaseTestSuites.makeFile(ocId: "file\(number)", fileName: "\(number).txt", serverUrl: parent)
                try manager.insertForTesting(file)
                return file
            }
        }

        private func item(_ metadata: SendableItemMetadata) -> Item {
            Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: DatabaseTestSuites.account, remoteInterface: remote, dbManager: manager)
        }

        private func limit(_ metadata: SendableItemMetadata) -> Int? {
            item(metadata).userInfo?["deletionThreshold.inherited"] as? Int
        }

        private func fileCount(_ metadata: SendableItemMetadata) -> Int? {
            item(metadata).userInfo?["fileCount"] as? Int
        }

        private func reportedChanges(since date: Date) -> [String] {
            (manager.pendingWorkingSetChanges(since: date)?.updated ?? []).map(\.ocId).sorted()
        }

        @Test func aFolderCarriesTheStandardLimitUntilTheAppSendsOne() throws {
            let folder = try folder("Projects")

            #expect(limit(folder) == 100)
            #expect(fileCount(folder) == 0, "Nothing is known of a folder never listed.")
        }

        @Test func aFileCarriesNeitherLimitNorCount() throws {
            let file = try #require(files(1 ... 1, in: root).first)

            #expect(limit(file) == nil)
            #expect(fileCount(file) == nil)
        }

        @Test func filesAtAnyDepthAreCountedAndNothingElse() throws {
            let folder = try folder("Projects")
            try files(1 ... 2, in: root + "/Projects")
            try self.folder("Inner", in: root + "/Projects")
            try files(3 ... 4, in: root + "/Projects/Inner")
            try self.folder("Projects2")
            try files(5 ... 5, in: root + "/Projects2")
            var gone = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "gone.txt", serverUrl: root + "/Projects")
            gone.deleted = true
            try manager.insertForTesting(gone)
            var lock = DatabaseTestSuites.makeFile(ocId: "lock", fileName: "~$a.docx", serverUrl: root + "/Projects")
            lock.isLockFileOfLocalOrigin = true
            try manager.insertForTesting(lock)

            #expect(fileCount(folder) == 4)
        }

        /// The count stops one above the limit, which is all the rules compare.
        @Test(arguments: [
            (limit: 0, files: 1, counted: 1),
            (limit: 3, files: 3, counted: 3),
            (limit: 3, files: 4, counted: 4),
            (limit: 3, files: 6, counted: 4),
            (limit: 999_999_999, files: 6, counted: 6)
        ])
        func theCountReachesOneAboveTheLimit(limit value: Int, files number: Int, counted: Int) throws {
            manager.domainDefaults.deletionWarningLimit = value
            let folder = try folder("Projects")
            try files(1 ... number, in: root + "/Projects")

            #expect(limit(folder) == value)
            #expect(fileCount(folder) == counted)
        }

        @Test func neverCountsNothing() throws {
            manager.domainDefaults.deletionWarningLimit = 1_000_000_000
            let folder = try folder("Projects")
            try files(1 ... 1, in: root + "/Projects")

            #expect(limit(folder) == 1_000_000_000)
            #expect(fileCount(folder) == nil)
        }

        @Test func theTopLevelAndTrashFoldersCountNothing() throws {
            try files(1 ... 1, in: root)
            let containers = [
                Item.rootContainer(account: DatabaseTestSuites.account, remoteInterface: remote, dbManager: manager, remoteSupportsTrash: true, log: FileProviderLogMock()),
                Item.trashContainer(remoteInterface: remote, account: DatabaseTestSuites.account, dbManager: manager, remoteSupportsTrash: true, log: FileProviderLogMock())
            ]

            for container in containers {
                #expect(container.userInfo?["deletionThreshold.inherited"] as? Int == 100)
                #expect(container.userInfo?["fileCount"] == nil)
            }
        }

        @Test(arguments: [(sent: Int.max, kept: 1_000_000_000), (sent: -1, kept: 0)])
        func aLimitOutOfRangeIsBroughtIntoIt(sent: Int, kept: Int) {
            manager.domainDefaults.deletionWarningLimit = sent

            #expect(manager.domainDefaults.deletionWarningLimit == kept)
        }

        @Test func filesBelowBothLevelsShareTheCap() throws {
            manager.domainDefaults.deletionWarningLimit = 3
            let folder = try folder("Projects")
            try files(1 ... 3, in: root + "/Projects")
            try self.folder("Inner", in: root + "/Projects")
            try files(4 ... 6, in: root + "/Projects/Inner")

            #expect(fileCount(folder) == 4)
        }

        @Test func aNewLimitOrCountIsANewVersionOfTheFolder() throws {
            manager.domainDefaults.deletionWarningLimit = 2
            let folder = try folder("Projects")
            let empty = item(folder).itemVersion.metadataVersion

            try files(1 ... 3, in: root + "/Projects")
            let above = item(folder).itemVersion.metadataVersion
            #expect(above != empty)

            try files(4 ... 4, in: root + "/Projects")
            #expect(item(folder).itemVersion.metadataVersion == above, "Further files decide nothing.")

            manager.domainDefaults.deletionWarningLimit = 10
            #expect(item(folder).itemVersion.metadataVersion != above)
        }

        @Test(arguments: [10, 1000])
        func aRaisedOrLoweredLimitHandsOverEveryFolderOnce(value: Int) throws {
            let known = try folder("Known")
            // As a batch of changes leaves one: no mark, and in a folder which is not materialized.
            try folder("FromABatch", in: root + "/Known")
            let file = try #require(files(1 ... 1, in: root).first)
            manager.markReported([known, file])
            let before = Date().addingTimeInterval(-1)
            #expect(reportedChanges(since: before).isEmpty)

            #expect(manager.setDeletionWarningLimit(value))

            #expect(reportedChanges(since: before) == ["FromABatch", "Known"])
            #expect(manager.domainDefaults.deletionWarningLimit == value)
            let later = Date()
            #expect(!manager.setDeletionWarningLimit(value))
            #expect(reportedChanges(since: later).isEmpty)
        }

        @Test func aFolderWithoutAMarkStaysUnseenOrOwnAsBefore() throws {
            let parent = try folder("Parent")
            var others = DatabaseTestSuites.makeFile(ocId: "others", fileName: "others", serverUrl: root + "/Parent")
            others.directory = true
            others.etag = "1"
            try manager.insertForTesting(others)
            var own = DatabaseTestSuites.makeFile(ocId: "own", fileName: "own", serverUrl: root + "/Parent")
            own.directory = true
            own.etag = "1"
            own.fileProviderContentVersion = "1"
            try manager.insertForTesting(own)

            manager.setDeletionWarningLimit(10)

            #expect(manager.revisionsForTesting(ocId: "others")?.reported == -1)
            #expect(manager.revisionsForTesting(ocId: "own")?.reported == 0)
            #expect(manager.holdsUnseenChange(below: parent) == true)
        }

        @Test func aFileWithoutAMarkInABatchChangesTheCountsAboveIt() throws {
            let told = OSAllocatedUnfairLock(initialState: [Set<String>]())
            manager.whenFolderCountsChange { files in told.withLock { $0.append(files) } }
            let folder = try folder("Projects")
            let both = try files(1 ... 2, in: root + "/Projects")
            manager.markReported([both[0]])
            told.withLock { $0 = [] }

            manager.folderCountsChanged(byUnmarkedFilesIn: [folder] + both)

            #expect(told.withLock { $0 } == [["file2"]])
        }

        /// A folder macOS got before it carried a limit is handed over when the database opens.
        @Test func openingTheDatabaseHandsOverFoldersWhichNeverCarriedALimit() throws {
            let known = try folder("Known")
            manager.markReported([known])
            manager.domainDefaults.reportedDeletionWarningLimit = nil
            let before = Date().addingTimeInterval(-1)
            let url = try #require(manager.databaseURL)

            let reopened = try FilesDatabaseManager(
                account: DatabaseTestSuites.account,
                databaseDirectory: url.deletingLastPathComponent(),
                fileProviderDomainIdentifier: .init(url.deletingPathExtension().lastPathComponent),
                log: FileProviderLogMock(),
                defaults: DatabaseTestSuites.defaults,
                notificationCenter: NotificationCenter()
            )

            #expect(reopened.pendingWorkingSetChanges(since: before)?.updated.map(\.ocId) == ["Known"])
        }

        @Test func aFileHandedOverForTheFirstTimeChangesTheCountsAboveIt() throws {
            let told = OSAllocatedUnfairLock(initialState: [Set<String>]())
            manager.whenFolderCountsChange { files in told.withLock { $0.append(files) } }
            let folder = try folder("Projects")
            let file = try #require(files(1 ... 1, in: root + "/Projects").first)

            manager.markReported([folder, file])
            manager.markReported([folder, file])

            #expect(told.withLock { $0 } == [["file1"]])
        }

        @Test func handingOverABatchOfChangesTellsOfItsNewFiles() async throws {
            let told = OSAllocatedUnfairLock(initialState: [Set<String>]())
            manager.whenFolderCountsChange { files in told.withLock { $0.append(files) } }
            let file = try #require(files(1 ... 1, in: root).first)
            let enumerator = try Enumerator(
                enumeratedItemIdentifier: .workingSet, account: DatabaseTestSuites.account, remoteInterface: remote, dbManager: manager, log: FileProviderLogMock()
            )
            let observer = MockChangeObserver(enumerator: enumerator)

            await withCheckedContinuation { continuation in
                observer.beforeFinishEnumeratingChanges = { continuation.resume() }
                enumerator.completeChangesBatch(
                    observer, updated: [file], deleted: [], anchor: enumerator.syncAnchor(at: Date()), moreComing: false, acknowledgement: nil
                )
            }

            #expect(told.withLock { $0 } == [["file1"]])
        }

        @Test func aMoveChangesTheCountsAboveTheNewLocation() throws {
            let told = OSAllocatedUnfairLock(initialState: [Set<String>]())
            manager.whenFolderCountsChange { files in told.withLock { $0.append(files) } }
            let folder = try folder("Projects")
            try self.folder("Inner", in: root + "/Projects")
            let file = try #require(files(1 ... 1, in: root + "/Projects/Inner").first)
            let empty = try self.folder("Empty")

            manager.folderCountsChanged(byMoving: folder)
            manager.folderCountsChanged(byMoving: file)
            manager.folderCountsChanged(byMoving: empty)

            #expect(told.withLock { $0 } == [["file1"], ["file1"]])
        }

        @Test @MainActor func aReplyToAMoveChangesTheCountsAboveTheNewLocation() throws {
            let file = try #require(files(1 ... 1, in: root).first)
            manager.markReported([file])
            let told = OSAllocatedUnfairLock(initialState: [Set<String>]())
            manager.whenFolderCountsChange { files in told.withLock { $0.append(files) } }

            FileProviderExtension.markReported(item(file), changedFields: .filename, error: nil, dbManager: manager)
            FileProviderExtension.markReported(item(file), changedFields: .parentItemIdentifier, error: nil, dbManager: manager)

            #expect(told.withLock { $0 } == [["file1"]])
        }
    }
}
