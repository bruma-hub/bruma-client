//  SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import TestInterface
import Testing

extension DatabaseTestSuites {
    /// Long lists are complete, and the work for them does not grow with their square.
    @Suite("Many files")
    struct ManyFilesTests {
        private static let account = DatabaseTestSuites.account

        let manager = DatabaseTestSuites.makeManager()

        private func addDownloadedFiles(_ identifiers: [String]) throws {
            for identifier in identifiers {
                var file = DatabaseTestSuites.makeFile(ocId: identifier, fileName: identifier)
                file.downloaded = true
                try manager.insertForTesting(file)
            }
        }

        @Test func canceledUploadsAreNeverCut() throws {
            try manager.database.writer.write { db in
                for number in 0 ... FilesDatabaseManager.longestFailureList {
                    try PendingDecisionRecord(
                        itemIdentifier: "\(number)", situation: PendingDecisionRecord.noSituation, operation: SyncOperationKind.create.rawValue,
                        name: "\(number)", path: "\(number)", baseVersion: nil, contentsDigest: nil, reason: nil, state: .cancelled, revision: 1,
                        date: Double(number)
                    ).insert(db)
                }
            }

            #expect(try manager.cancelledUploads().count == FilesDatabaseManager.longestFailureList + 1)
        }

        @Test func aFailureWhichTheCutListLeavesOutIsStillFound() throws {
            try manager.database.writer.write { db in
                for number in 0 ... FilesDatabaseManager.longestFailureList {
                    try OpenFailureRecord(
                        itemIdentifier: "\(number)", operation: SyncOperationKind.modify.rawValue, name: "\(number)", path: nil,
                        kind: SyncFailureKind.temporary.rawValue, date: Double(number), putsInTrash: false
                    ).insert(db)
                }
            }

            #expect(try !manager.openFailures().failures.contains { $0.itemIdentifier == "0" })
            #expect(try manager.hasFailure(.modify, ofItem: "0"))
            #expect(try !manager.hasFailure(.create, ofItem: "0"))
        }

        private func addFailures(_ count: Int, of operation: SyncOperationKind, kind: SyncFailureKind = .temporary) throws {
            try manager.database.writer.write { db in
                for number in 0 ..< count {
                    try OpenFailureRecord(
                        itemIdentifier: "\(number)", operation: operation.rawValue, name: "\(number)", path: nil, kind: kind.rawValue, date: Double(number)
                    ).insert(db)
                }
            }
        }

        @Test(arguments: [0, 500, 501]) func everyWaitingChangeIsCounted(_ count: Int) throws {
            try addFailures(count, of: .modify)

            let queue = try manager.queueList(running: [])

            #expect(queue.operations.count == min(count, FilesDatabaseManager.longestFailureList))
            #expect(queue.waitingCount == count)
        }

        /// The items of a download and of a change are the same ones.
        @Test(arguments: [0, 500, 501]) func anItemWhichWaitsTwiceIsCountedOnce(_ count: Int) throws {
            try addFailures(count, of: .fetch)
            try addFailures(count, of: .modify)

            #expect(try manager.queueList(running: []).waitingCount == count)
        }

        @Test(arguments: [0, 500, 501]) func whatAQuestionListsIsNotCountedAsWaiting(_ count: Int) throws {
            try addFailures(count, of: .modify)
            try addQuestions(min(count, 1))

            let queue = try manager.queueList(running: [])

            #expect(queue.waitingCount == max(0, count - 1))
            #expect(queue.operations.count == min(max(0, count - 1), FilesDatabaseManager.longestFailureList))
        }

        @Test func aReplyWithoutACountOfItemsSaysSo() throws {
            let list = try manager.openFailures()
            let archive = try NSKeyedArchiver.archivedData(withRootObject: list, requiringSecureCoding: true)
            var plist = try #require(PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any])
            let objects = try #require(plist["$objects"] as? [Any])
            #expect(objects.contains { ($0 as? [String: Any])?["itemCount"] != nil })
            plist["$objects"] = objects.map { object -> Any in
                guard var fields = object as? [String: Any] else { return object }
                fields["itemCount"] = nil
                return fields
            }
            let earlier = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)

            #expect(try NSKeyedUnarchiver.unarchivedObject(ofClass: OpenFailureList.self, from: earlier)?.itemCount == -1)
        }

        @Test(arguments: [0, 500, 501]) func everyItemIsCountedOnce(_ count: Int) throws {
            try addFailures(count, of: .fetch)
            // A second failure of the same items, and one which only concerns reading.
            try addFailures(count, of: .modify, kind: .permanent)
            try addFailures(1, of: .enumerate)

            #expect(try manager.openFailures().itemCount == count)
        }

        /// Refused edits, the oldest first.
        private func addQuestions(_ count: Int, answered: Int = 0) throws {
            try manager.database.writer.write { db in
                for number in 0 ..< count {
                    try PendingDecisionRecord(
                        itemIdentifier: "\(number)", situation: QuestionSituation.permanent.rawValue, operation: SyncOperationKind.modify.rawValue,
                        name: "\(number)", path: "\(number)", baseVersion: nil, contentsDigest: nil, reason: nil, state: number < answered ? .answered : .asked,
                        revision: 1, date: Double(number)
                    ).insert(db)
                }
            }
        }

        private func listedQuestions(page: Int = 0, following: String? = nil) throws -> Set<String> {
            var window = QuestionWindow()
            window.page = page
            if let following { window.follow(following) }
            return try Set(manager.questionList(window).listed.map(\.itemIdentifier))
        }

        @Test(arguments: [0, 500, 501]) func everyRefusedEditCanBeReached(_ count: Int) throws {
            try addQuestions(count)

            #expect(try manager.questionList().total == count)
            #expect(try listedQuestions() == Set((0 ..< min(count, 500)).map(String.init)))
            #expect(try listedQuestions().union(listedQuestions(page: 1)) == Set((0 ..< count).map(String.init)))
            #expect(try listedQuestions(page: 2) == listedQuestions())
            var window = QuestionWindow()
            window.page = 2
            #expect(try manager.questionList(window).page == 0)
        }

        /// The newest failures are the ones the queue leaves out, more of them than it reads.
        @Test(arguments: [0, 500, 501]) func refusedEditsDoNotHideOlderWaitingChanges(_ count: Int) throws {
            try addFailures(count + 1501, of: .modify)
            try addQuestions(count + 1501)
            try manager.database.writer.write { db in
                for number in 0 ..< count { _ = try PendingDecisionRecord.deleteOne(db, key: "\(number)") }
            }

            let queue = try manager.queueList(running: [])

            #expect(queue.waitingCount == count)
            #expect(Set(queue.operations.map(\.itemIdentifier)) == Set((max(0, count - 500) ..< count).map(String.init)))
        }

        @Test func anAnsweredQuestionMakesRoomForOneWhichWasNotListed() throws {
            try addQuestions(501, answered: 1)

            #expect(try listedQuestions() == Set((1 ... 500).map(String.init)))
            #expect(try listedQuestions(following: "0") == Set((0 ... 500).map(String.init)))
        }

        @Test func offlineAnsweredQuestionsDoNotHideAnUnansweredOne() throws {
            try addQuestions(501, answered: 500)

            #expect(try listedQuestions() == Set((Array(0 ..< 499) + [500]).map(String.init)))
            #expect(try listedQuestions(page: 1) == ["499"])
        }

        @Test(arguments: [0, 500, 501]) func everyQuestionAboutVersionsIsCounted(_ count: Int) throws {
            try manager.database.writer.write { db in
                for number in 0 ..< count {
                    var question = VersionQuestionRecord(
                        itemIdentifier: "\(number)", copyIdentifier: "", situation: QuestionSituation.changedOnBothSides.rawValue, name: "\(number)",
                        path: nil, version: "v1", revision: 1, date: Double(number)
                    )
                    // The oldest one is being carried out, so it is listed besides the page.
                    question.progress = (number == 0 ? QuestionProgress.replacing : .asked).rawValue
                    try question.insert(db)
                }
            }

            let questions = try manager.questionList()

            #expect(questions.total == count)
            #expect(questions.listed.count == count)
            #expect(questions.listed.contains { $0.itemIdentifier == "0" } == (count > 0))
            #expect(try manager.openFailures().itemCount == count)
            #expect(try Set(manager.itemsCounted(among: (0 ... count).map(String.init))) == Set((0 ..< count).map(String.init)))
        }

        /// A page is read from where the one before ended, not by counting the rows in front of it.
        @Test func anItemWhichGoesBetweenTwoWorkingSetPagesDoesNotHideAnother() async throws {
            try addDownloadedFiles(["a", "b", "c", "d"])
            let enumerator = try Enumerator(
                enumeratedItemIdentifier: .workingSet, account: Self.account,
                remoteInterface: MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account)),
                dbManager: manager, scanLimits: .untimed, log: FileProviderLogMock()
            )
            let observer = MockEnumerationObserver(enumerator: enumerator)
            observer.suggestedPageSize = 2

            try await observer.enumerateItemsPage(page: NSFileProviderPage.initialPageSortedByName as NSFileProviderPage)
            manager.removeItemMetadata(ocId: "a")
            try await observer.enumerateItemsPage(page: #require(observer.page))

            #expect(observer.items.map(\.itemIdentifier.rawValue) == ["a", "b", "c", "d"])
            #expect(observer.page == nil)
        }

        @Test func aDirectoryIsLookedThroughOnlyWhenTheDecisionNeedsIt() {
            var visited = DatabaseTestSuites.makeFile(ocId: "visited", fileName: "visited")
            visited.directory = true
            visited.visitedDirectory = true
            var unknown = visited
            unknown.visitedDirectory = false
            var materialisedLookups = 0
            var externalLookups = 0
            func materialised() -> Bool {
                materialisedLookups += 1
                return false
            }
            func external() -> Bool {
                externalLookups += 1
                return false
            }

            _ = ScanDescentDecision(child: visited, holdsMaterialisedItem: materialised(), holdsExternalStorage: external(), reconciledState: nil)
            #expect((materialisedLookups, externalLookups) == (0, 1))
            _ = ScanDescentDecision(child: unknown, holdsMaterialisedItem: materialised(), holdsExternalStorage: external(), reconciledState: nil)
            #expect((materialisedLookups, externalLookups) == (1, 1))
        }

        @Test func anAccountWithoutExternalStorageIsKnown() throws {
            var file = DatabaseTestSuites.makeFile(ocId: "mounted", fileName: "mounted")
            try manager.insertForTesting(file)
            #expect(manager.hasExternalStorage(of: Self.account) == false)

            file.mountType = "external"
            manager.addItemMetadata(file)
            #expect(manager.hasExternalStorage(of: Self.account) == true)
        }

        @Test func everyFolderAboveAnUploadHoldsIt() {
            var state = WorkingSetScanState(scannedRemoteStates: [:], deadline: .now)
            state.noteUploads(at: ["https://host/files/a/b/new.txt", "https://host/files/c"])
            let subtree = state.forSubtree()

            #expect(subtree.holdsUpload(below: "https://host/files/a"))
            #expect(subtree.holdsUpload(below: "https://host/files/a/b"))
            #expect(!subtree.holdsUpload(below: "https://host/files/a/b/new.txt"))
            #expect(!subtree.holdsUpload(below: "https://host/files/c"))
        }

        /// The first chunk is the last to finish.
        @Test func theResultsOfConcurrentChunksKeepTheirOrder() async throws {
            let numbers = Array(0 ..< 200)
            let results = try await numbers.concurrentChunkedCompactMap(into: 64) { number in
                if number == 0 {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                return number
            }

            #expect(results == numbers)
        }

        @Test func everyItemWithoutItsFolderIsNamedAtOnce() async throws {
            let items = ["one", "two"].map {
                DatabaseTestSuites.makeFile(ocId: $0, fileName: $0, serverUrl: Self.account.davFilesUrl + "/" + $0)
            }

            let converted = try await items.convertedToFileProviderItems(
                account: Self.account,
                remoteInterface: MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account)),
                dbManager: manager, log: FileProviderLogMock()
            )

            #expect(converted.items.isEmpty)
            #expect(converted.withoutFolder.map(\.ocId) == ["one", "two"])
        }
    }
}
