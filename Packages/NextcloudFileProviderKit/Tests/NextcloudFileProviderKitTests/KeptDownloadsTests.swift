//  SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import NextcloudKit
import TestInterface
import Testing

extension DatabaseTestSuites {
    /// "Always keep downloaded": the listing of what is pinned, and what is still missing on this Mac.
    @Suite("Kept downloads")
    struct KeptDownloadsTests {
        private static let account = DatabaseTestSuites.account
        private static let pinPath = account.davFilesUrl + "/Pin"
        private static let subPath = pinPath + "/Sub"

        let manager = DatabaseTestSuites.makeManager()
        private let server = MockRemoteInterface(account: account, rootItem: MockRemoteItem.rootItem(account: account))
        private let pin: SendableItemMetadata

        init() throws {
            let pinItem = Self.remote("pin", "Pin", in: server.rootItem!, directory: true)
            Self.remote("a", "a.txt", in: pinItem)
            let subItem = Self.remote("sub", "Sub", in: pinItem, directory: true)
            Self.remote("b", "b.txt", in: subItem)
            pin = Self.folder("pin", "Pin", in: Self.account.davFilesUrl)
            manager.addItemMetadata(pin)
        }

        @discardableResult
        private static func remote(_ identifier: String, _ name: String, in parent: MockRemoteItem, directory: Bool = false) -> MockRemoteItem {
            let item = MockRemoteItem(
                identifier: identifier, name: name, remotePath: parent.remotePath + "/" + name, directory: directory,
                data: directory ? nil : Data("x".utf8), account: account.ncKitAccount, username: account.username,
                userId: account.id, serverUrl: account.serverUrl
            )
            parent.addChild(item)
            return item
        }

        private static func folder(_ ocId: String, _ name: String, in serverUrl: String) -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: name, serverUrl: serverUrl)
            metadata.directory = true
            return metadata
        }

        private func listing(_ manager: FilesDatabaseManager? = nil) -> KeptFolderListing {
            KeptFolderListing(account: Self.account, remoteInterface: server, dbManager: manager ?? self.manager, log: FileProviderLogMock())
        }

        private func status() throws -> KeptDownloadsStatus {
            try manager.keptDownloads()
        }

        private func isKept(_ ocId: String) -> Bool {
            manager.itemMetadata(ocId: ocId)?.keepDownloaded == true
        }

        @Test func keepingAFolderListsEverythingBelowIt() async throws {
            try await listing().keep(pin)

            #expect(["pin", "a", "sub", "b"].allSatisfy(isKept))
            let status = try status()
            #expect(status.hasKeptItems && !status.isListing)
            #expect(Set(status.missingFiles) == ["a", "b"])
        }

        @Test func aSubfolderWhichFailsKeepsTheListingOpenUntilItIsListed() async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
            let start = Date()

            try await listing().keep(pin)
            #expect(try status().isListing)

            server.enumerateErrorBySuffix = [:]
            await listing().listDueFolders(at: start.addingTimeInterval(3600))

            #expect(try !status().isListing)
            #expect(isKept("b"))
        }

        @Test func aFailedFolderWaitsBeforeTheNextAttempt() async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
            try await listing().keep(pin)
            let reads = server.readOperationCount

            await listing().listDueFolders(at: Date())

            #expect(server.readOperationCount == reads)
        }

        @Test func anUnreachableServerStopsTheRun() async throws {
            let unreachable = NKError(errorCode: NSURLErrorCannotConnectToHost, errorDescription: "")
            let other = Self.folder("other", "Other", in: Self.account.davFilesUrl)
            manager.addItemMetadata(other)
            try manager.beginKeeping(pin)
            try manager.beginKeeping(other)
            server.enumerateErrorBySuffix = ["/Pin": unreachable, "/Other": unreachable]

            await listing().listDueFolders()

            #expect(server.readOperationCount == 1)
            #expect(try status().isListing)
        }

        @Test func anInterruptedListingIsCompletedAfterARestart() async throws {
            try manager.beginKeeping(pin)
            let url = try #require(manager.databaseURL)
            let restarted = try FilesDatabaseManager(
                account: Self.account, databaseDirectory: url.deletingLastPathComponent(),
                fileProviderDomainIdentifier: .init(url.deletingPathExtension().lastPathComponent),
                log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults
            )
            #expect(try restarted.keptDownloads().isListing)

            await listing(restarted).listDueFolders()

            #expect(try !restarted.keptDownloads().isListing)
            #expect(Set(try restarted.keptDownloads().missingFiles) == ["a", "b"])
        }

        @Test func aSubfolderNotFoundStaysOpenUntilItsRowIsGone() async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = .notFoundOnServer
            let start = Date()

            try await listing().keep(pin)
            // It can have been renamed, and then it is listed at its new path.
            #expect(try status().isListing)

            manager.deleteItemMetadata(ocId: "sub")
            await listing().listDueFolders(at: start.addingTimeInterval(3600))

            #expect(try !status().isListing && !status().hasUnreadableFolders)
        }

        @Test func aTopFolderWhichCannotBeListedIsNotKept() async throws {
            server.enumerateErrorBySuffix["/Pin"] = NKError(statusCode: 500, fallbackDescription: "Internal Server Error")

            await #expect(throws: (any Error).self) { try await listing().keep(pin) }

            #expect(!isKept("pin"))
            let status = try status()
            #expect(!status.isListing && !status.hasKeptItems)
        }

        @Test func unpinningTheFolderEndsTheListing() async throws {
            try manager.beginKeeping(pin)
            _ = try manager.set(keepDownloaded: false, for: pin)

            await listing().listDueFolders()

            #expect(server.readOperationCount == 0)
            #expect(try !status().isListing && !status().hasKeptItems)
        }

        @Test func removingTheAccountEndsTheListing() throws {
            try manager.beginKeeping(pin)

            try manager.eraseFailures()

            let recorded = try manager.database.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM unlistedKeptFolder") }
            #expect(recorded == 0)
        }

        @Test func aFolderNeverListedBelowAPinKeepsTheAnswerOpen() async throws {
            try await listing().keep(pin)
            manager.addItemMetadata(Self.folder("new", "New", in: Self.pinPath))

            #expect(try status().isListing)
        }

        // MARK: - Unpinning while the listing runs

        @Test func unpinningDuringTheListingWinsAtOnce() async throws {
            let (manager, pin) = (manager, pin)
            server.enumerateHandler = {
                // The row of Sub is there once Pin is listed, so this is the read of Sub.
                if manager.itemMetadata(ocId: "sub") != nil { _ = try? manager.stopKeeping(pin) }
            }

            try await listing().keep(pin)

            #expect(!["pin", "a", "sub", "b"].contains(where: isKept))
            let status = try status()
            #expect(!status.hasKeptItems && !status.isListing)
        }

        @Test func aPinWhichFailsAfterAnUnpinDoesNotComeBack() throws {
            try manager.beginKeeping(pin)
            _ = try manager.stopKeeping(pin)

            try manager.abandonKeeping(pin, wasKept: true)

            #expect(!isKept("pin"))
        }

        // MARK: - Folders which cannot be listed

        @Test func aRefusedFolderIsReportedAndNoLongerChecked() async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = NKError(statusCode: 403, fallbackDescription: "Forbidden")
            let start = Date()

            try await listing().keep(pin)

            var status = try status()
            #expect(!status.isListing && status.hasUnreadableFolders && status.missingFiles == ["a"])
            let failure = try #require(try manager.openFailures().failures.first)
            #expect(failure.name == "Sub" && failure.operation == .enumerate && failure.kind == .notPermitted)

            server.enumerateErrorBySuffix = [:]
            await listing().listDueFolders(at: start.addingTimeInterval(3600))

            status = try self.status()
            #expect(!status.hasUnreadableFolders && Set(status.missingFiles) == ["a", "b"])
            #expect(try manager.openFailures().failures.isEmpty)
        }

        @Test func aFolderWhichKeepsFailingIsReported() async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
            let start = Date()
            try await listing().keep(pin)

            await listing().listDueFolders(at: start.addingTimeInterval(3600))
            #expect(try status().isListing)
            await listing().listDueFolders(at: start.addingTimeInterval(7200))

            #expect(try !status().isListing && status().hasUnreadableFolders)
            #expect(try manager.openFailures().failures.map(\.name) == ["Sub"])
        }

        @Test func unpinningRemovesWhatWasReported() async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = NKError(statusCode: 403, fallbackDescription: "Forbidden")
            try await listing().keep(pin)

            _ = try manager.stopKeeping(pin)

            #expect(try manager.openFailures().failures.isEmpty)
            #expect(try !status().hasUnreadableFolders)
        }

        @Test func pinningAgainRemovesWhatWasReported() async throws {
            try manager.beginKeeping(pin)
            server.enumerateErrorBySuffix["/Pin"] = NKError(statusCode: 403, fallbackDescription: "Forbidden")
            await listing().listDueFolders()
            #expect(try manager.openFailures().failures.map(\.name) == ["Pin"])

            server.enumerateErrorBySuffix = [:]
            try await listing().keep(pin)

            #expect(try manager.openFailures().failures.isEmpty)
        }

        @Test func aServerWhichOnlyTimesOutEndsTheRun() async throws {
            let timeout = NKError(errorCode: NSURLErrorTimedOut, errorDescription: "")
            for name in ["One", "Two", "Three", "Four"] {
                let folder = Self.folder(name, name, in: Self.account.davFilesUrl)
                manager.addItemMetadata(folder)
                try manager.beginKeeping(folder)
                server.enumerateErrorBySuffix["/" + name] = timeout
            }

            await listing().listDueFolders()

            #expect(server.readOperationCount == 3)
        }

        @Test func aFolderAnotherRunReadsIsNotReadAgain() async throws {
            try manager.beginKeeping(pin)
            #expect(manager.claimListing(of: "pin"))

            await listing().listDueFolders()

            #expect(server.readOperationCount == 0)
            manager.endClaim(of: "pin")
            await listing().listDueFolders()
            #expect(server.readOperationCount == 2)
        }

        // MARK: - Folders which become pinned without being listed

        @Test func aPinRestoredFromTheTrashBeforeItWasListedIsListed() async throws {
            try manager.beginKeeping(pin)
            var moved = try #require(manager.itemMetadata(ocId: "pin"))
            moved.serverUrl = Self.account.trashUrl
            manager.addItemMetadata(moved)
            await listing().listDueFolders()
            #expect(server.readOperationCount == 0)
            #expect(try !status().isListing && !status().hasKeptItems)

            moved.serverUrl = Self.account.davFilesUrl
            manager.addItemMetadata(moved)
            #expect(try status().isListing)
            await listing().listDueFolders()

            #expect(isKept("b"))
        }

        @Test func aFolderMovedIntoAPinIsPinnedAndListed() async throws {
            try await listing().keep(pin)
            var folder = Self.folder("moved", "Moved", in: Self.account.davFilesUrl)
            folder.visitedDirectory = true
            manager.addItemMetadata(folder)

            folder.serverUrl = Self.pinPath
            manager.addItemMetadata(folder)

            #expect(isKept("moved"))
            #expect(try status().isListing)
        }

        @Test func aFolderPinnedByAnUnpinElsewhereIsListed() throws {
            try keptFolder()
            manager.addItemMetadata(Self.folder("late", "Late", in: Self.account.davFilesUrl))

            _ = try manager.set(keepDownloaded: true, for: Self.folder("late", "Late", in: Self.account.davFilesUrl))

            #expect(try status().isListing)
        }

        // MARK: - Pins set by a move, which the write of the listed or restored row must keep

        enum Read: CaseIterable {
            case folder, pages, item
        }

        @Test(arguments: Read.allCases)
        func aFolderMovedOnTheServerIntoAPinStaysPinned(read: Read) async throws {
            try await listing().keep(pin)
            let moved = Self.remote("moved", "Moved", in: server.rootItem!.children[0], directory: true)
            Self.remote("deep", "Deep", in: moved, directory: true)
            var stored = Self.folder("moved", "Moved", in: Self.account.davFilesUrl)
            stored.visitedDirectory = true
            stored.etag = "before"
            manager.addItemMetadata(stored)
            manager.addItemMetadata(Self.folder("deep", "Deep", in: Self.account.davFilesUrl + "/Moved"))
            server.pagination = read == .pages

            let result = await Enumerator.readServerUrl(
                read == .item ? Self.pinPath + "/Moved" : Self.pinPath,
                pageSettings: read == .pages ? (page: nil, index: 0, size: 100) : nil,
                account: Self.account,
                remoteInterface: server,
                dbManager: manager,
                depth: read == .item ? .target : .targetAndDirectChildren,
                log: FileProviderLogMock()
            )

            #expect(result.error == nil)
            #expect(manager.itemMetadata(ocId: "moved")?.serverUrl == Self.pinPath)
            #expect(isKept("moved") && isKept("deep"))
            #expect(try status().isListing)
        }

        @Test func aFolderRestoredIntoAPinStaysPinned() async throws {
            try await listing().keep(pin)
            let trash = MockRemoteItem.rootTrashItem(account: Self.account)
            let trashed = Self.remote("back", "Back", in: trash, directory: true)
            trashed.trashbinOriginalLocation = "Pin/Back"
            Self.remote("deep", "Deep", in: trashed, directory: true)
            let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: server.rootItem!, rootTrashItem: trash)
            var stored = trashed.toItemMetadata(account: Self.account)
            stored.visitedDirectory = true
            manager.addItemMetadata(stored)
            manager.addItemMetadata(Self.folder("deep", "Deep", in: Self.account.trashUrl + "/Back"))
            func item(_ parent: NSFileProviderItemIdentifier) -> Item {
                Item(metadata: stored, parentItemIdentifier: parent, account: Self.account, remoteInterface: remoteInterface, dbManager: manager)
            }

            let (restored, error) = await item(.trashContainer).modify(
                itemTarget: item(.init("pin")), changedFields: [.parentItemIdentifier], contents: nil, dbManager: manager
            )

            #expect(error == nil)
            #expect((restored as? Item)?.keepDownloaded == true)
            #expect(isKept("back") && isKept("deep"))
            #expect(try status().isListing)
        }

        @Test func aMoveWritesEveryFolderAfterItsParent() async throws {
            try await listing().keep(pin)
            manager.addItemMetadata(Self.folder("grand", "Grand", in: Self.account.davFilesUrl + "/Out/Child"))
            manager.addItemMetadata(Self.folder("child", "Child", in: Self.account.davFilesUrl + "/Out"))
            manager.addItemMetadata(Self.folder("out", "Out", in: Self.account.davFilesUrl))

            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "out", newServerUrl: Self.pinPath, newFileName: "Out")

            #expect(["out", "child", "grand"].allSatisfy(isKept))
        }

        @Test func aWriteOfValuesReadBeforeAPinKeepsThePin() throws {
            let before = Self.folder("late", "Late", in: Self.account.davFilesUrl)
            manager.addItemMetadata(before)
            _ = try manager.set(keepDownloaded: true, for: before)

            manager.addItemMetadata(before)

            #expect(isKept("late"))
            _ = try manager.set(keepDownloaded: false, for: before)
            #expect(!isKept("late"))
        }

        // MARK: - Outages, and folders which are gone

        @Test(arguments: [NSURLErrorTimedOut, 502, 503, 504])
        func anOutageIsNoAnswerAboutAFolder(code: Int) async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = NKError(errorCode: code, errorDescription: "")
            let start = Date()
            try await listing().keep(pin)

            for hour in 1 ... 5 {
                await listing().listDueFolders(at: start.addingTimeInterval(Double(hour) * 3600))
            }

            let status = try status()
            #expect(status.isListing && !status.hasUnreadableFolders)
            #expect(try manager.openFailures().failures.isEmpty)
        }

        @Test(arguments: [false, true])
        func aProblemGoesWithItsFolder(isDeleted: Bool) async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = NKError(statusCode: 403, fallbackDescription: "Forbidden")
            try await listing().keep(pin)

            if isDeleted {
                manager.deleteItemMetadata(ocId: "sub")
            } else {
                var sub = try #require(manager.itemMetadata(ocId: "sub"))
                sub.serverUrl = Self.account.trashUrl
                manager.addItemMetadata(sub)
            }
            // At once, though the folder is not due.
            await listing().listDueFolders()

            #expect(try manager.openFailures().failures.isEmpty)
            #expect(try !status().hasUnreadableFolders && !status().isListing)
        }

        // MARK: - Left out of a kept folder

        private func choice(_ ocId: String) throws -> Int? {
            try manager.database.writer.read { try Int.fetchOne($0, sql: "SELECT keepChoice FROM itemMetadata WHERE ocId = ?", arguments: [ocId]) }
        }

        private func stored(_ ocId: String) throws -> SendableItemMetadata {
            try #require(manager.itemMetadata(ocId: ocId))
        }

        private func isLeftOut(_ ocId: String) -> Bool {
            manager.isLeftOut(ocId) && !isKept(ocId)
        }

        private func keepAndLeaveOutSub() async throws {
            try await listing().keep(pin)
            try manager.stopKeeping(stored("sub"))
        }

        @Test func aSubfolderLeftOutLeavesTheFolderKept() async throws {
            try await keepAndLeaveOutSub()

            #expect(isLeftOut("sub"))
            #expect(["pin", "a"].allSatisfy(isKept) && !isKept("b"))
            #expect(try status().missingFiles == ["a"])
            #expect(try !status().isListing)
        }

        @Test func whatArrivesInALeftOutFolderIsLeftOut() async throws {
            try await keepAndLeaveOutSub()
            let sub = try #require(server.rootItem!.children[0].children.first { $0.identifier == "sub" })
            Self.remote("late", "late.txt", in: sub)
            Self.remote("lateFolder", "Late", in: sub, directory: true)

            _ = await Enumerator.readServerUrl(Self.subPath, account: Self.account, remoteInterface: server, dbManager: manager, log: FileProviderLogMock())
            await listing().listDueFolders()

            #expect(!isKept("late") && !isKept("lateFolder"))
            #expect(try status().missingFiles == ["a"])
        }

        @Test func listingTheKeptFolderAgainDoesNotBringALeftOutOneBack() async throws {
            try await keepAndLeaveOutSub()

            // Recorded to be listed as after a repair. `beginKeeping` would be the user choosing the folder again.
            try await manager.database.writer.write { try $0.execute(sql: "INSERT INTO unlistedKeptFolder (ocId) VALUES ('pin')") }
            let reads = server.readOperationCount
            await listing().listDueFolders()
            _ = try manager.keepKnownDescendants(of: pin)

            #expect(server.readOperationCount == reads + 1)
            #expect(isLeftOut("sub") && !isKept("b"))
        }

        @Test func aWriteOfValuesReadBeforeLeavingOutDoesNotKeepAgain() async throws {
            try await listing().keep(pin)
            let readBefore = try stored("sub")
            try manager.stopKeeping(readBefore)

            manager.addItemMetadata(readBefore)

            #expect(isLeftOut("sub"))
        }

        @Test func choosingToKeepAgainBringsItBack() async throws {
            try await keepAndLeaveOutSub()

            try manager.chooseToKeep(stored("sub"))
            try await listing().keep(stored("sub"))

            #expect(isKept("sub") && isKept("b") && !manager.isLeftOut("sub"))
            #expect(try Set(status().missingFiles) == ["a", "b"])
        }

        @Test func aLeftOutItemStaysSoThroughRenamesAndMoves() async throws {
            try await keepAndLeaveOutSub()
            var other = Self.folder("other", "Other", in: Self.pinPath)
            other.keepDownloaded = true
            other.visitedDirectory = true
            manager.addItemMetadata(other)

            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "sub", newServerUrl: Self.pinPath, newFileName: "Renamed")
            #expect(isLeftOut("sub") && !isKept("b"))

            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "sub", newServerUrl: Self.pinPath + "/Other", newFileName: "Renamed")
            #expect(isLeftOut("sub") && !isKept("b"))

            // A move out of everything kept leaves the choice, and back in it is still left out.
            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "sub", newServerUrl: Self.account.davFilesUrl, newFileName: "Sub")
            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "sub", newServerUrl: Self.pinPath, newFileName: "Sub")
            #expect(isLeftOut("sub") && !isKept("b"))
        }

        @Test func aKeptFileMovedIntoALeftOutFolderIsLeftOutUntilItIsMovedBack() async throws {
            try await keepAndLeaveOutSub()
            var file = try stored("a")

            file.serverUrl = Self.subPath
            manager.addItemMetadata(file)
            #expect(isLeftOut("a"))

            file = try stored("a")
            file.serverUrl = Self.pinPath
            manager.addItemMetadata(file)
            #expect(isKept("a") && !manager.isLeftOut("a"))
        }

        @Test func aKeptFolderMovedIntoALeftOutFolderIsLeftOutWithWhatItHolds() async throws {
            try await keepAndLeaveOutSub()
            var other = Self.folder("other", "Other", in: Self.pinPath)
            other.keepDownloaded = true
            manager.addItemMetadata(other)
            var inner = DatabaseTestSuites.makeFile(ocId: "inner", fileName: "inner.txt", serverUrl: Self.pinPath + "/Other")
            inner.keepDownloaded = true
            manager.addItemMetadata(inner)

            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "other", newServerUrl: Self.subPath, newFileName: "Other")

            #expect(!isKept("other") && !isKept("inner"))
        }

        @Test func whatWasChosenInsideALeftOutFolderStaysKeptWhenTheFolderMoves() async throws {
            try await keepAndLeaveOutSub()
            try manager.chooseToKeep(stored("b"))
            _ = try manager.set(keepDownloaded: true, for: stored("b"))

            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "sub", newServerUrl: Self.pinPath, newFileName: "Renamed")

            #expect(isKept("b") && isLeftOut("sub"))
        }

        @Test func anItemWhichTakesALeftOutNameIsLeftOut() async throws {
            try await keepAndLeaveOutSub()
            try manager.stopKeeping(stored("a"))
            var replacement = DatabaseTestSuites.makeFile(ocId: "a2", fileName: "a.txt", serverUrl: Self.pinPath)
            replacement.keepDownloaded = true

            manager.addItemMetadata(replacement)

            #expect(isLeftOut("a2"))
        }

        @Test func aFolderWhichTakesALeftOutNameIsLeftOut() async throws {
            try await keepAndLeaveOutSub()
            let pinItem = server.rootItem!.children[0]
            pinItem.children.removeAll { $0.identifier == "sub" }
            let replacement = Self.remote("sub2", "Sub", in: pinItem, directory: true)
            Self.remote("c", "c.txt", in: replacement)

            _ = await Enumerator.readServerUrl(Self.pinPath, account: Self.account, remoteInterface: server, dbManager: manager, log: FileProviderLogMock())
            await listing().listDueFolders()

            #expect(isLeftOut("sub2") && !isKept("c"))
            #expect(try status().missingFiles == ["a"])
        }

        @Test func whatOnlyWentWithALeftOutFolderIsNotKeptAgainByAWriter() async throws {
            try await listing().keep(pin)
            let readBefore = try stored("b")
            try manager.stopKeeping(stored("sub"))

            manager.addItemMetadata(readBefore)

            #expect(!isKept("b"))
        }

        @Test func aKeptFolderKeepsWhatItHoldsThroughALeftOutFolderAndBack() async throws {
            try await keepAndLeaveOutSub()
            var other = Self.folder("other", "Other", in: Self.pinPath)
            other.keepDownloaded = true
            manager.addItemMetadata(other)
            var inner = DatabaseTestSuites.makeFile(ocId: "inner", fileName: "inner.txt", serverUrl: Self.pinPath + "/Other")
            inner.keepDownloaded = true
            manager.addItemMetadata(inner)

            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "other", newServerUrl: Self.subPath, newFileName: "Other")
            _ = manager.renameDirectoryAndPropagateToChildren(ocId: "other", newServerUrl: Self.pinPath, newFileName: "Other")

            #expect(isKept("other") && isKept("inner"))
            #expect(!manager.isLeftOut("other") && !manager.isLeftOut("inner"))
        }

        @Test func aLeftOutItemAsksMacOSNotToKeepItInAKeptFolder() async throws {
            try await keepAndLeaveOutSub()

            let item = try Item(
                metadata: stored("sub"), parentItemIdentifier: .init("pin"), account: Self.account,
                remoteInterface: server, dbManager: manager
            )

            #expect(item.contentPolicy == .downloadLazily)
        }

        @Test func keepingEverythingLeavesOutWhatWasLeftOut() async throws {
            try await keepAndLeaveOutSub()
            manager.addRootRowIfMissing()
            let root = try #require(manager.itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue))

            try await listing().keep(root, keepingChoices: true)

            #expect(manager.keepsEverythingDownloaded)
            #expect(isLeftOut("sub") && !isKept("sub") && !isKept("b"))
            #expect(try status().missingFiles == ["a"])
        }

        @Test func everythingIsRefusedOnlyIfItIsKnownNotToFit() {
            #expect(KeptRoom.refusal(needed: 2, free: KeptRoom.margin + 1) != nil)
            #expect(KeptRoom.refusal(needed: 2, free: KeptRoom.margin + 2) == nil)
            #expect(KeptRoom.refusal(needed: 2, free: nil) == nil)
            #expect(KeptRoom.refusal(needed: 0, free: 0) == nil)
        }

        @Test func roomIsAskedForWhatIsNeitherHereNorLeftOut() async throws {
            try await keepAndLeaveOutSub()
            for (ocId, size) in [("sub", 30), ("b", 5), ("a", 20)] {
                var row = try stored(ocId)
                row.size = Int64(size)
                row.downloaded = ocId != "sub"
                manager.addItemMetadata(row)
            }

            #expect(try manager.bytesToKeepEverything(total: 100) == 50)
        }

        @Test func thereIsNoRoomBeforeAnythingIsMarked() async throws {
            server.rootItem?.data = Data(count: 10)

            let refusal = try await manager.refusalToKeepEverything(account: Self.account, remoteInterface: server, free: 0)

            #expect(refusal != nil)
            #expect(!manager.keepsEverythingDownloaded && !isKept("a"))
        }

        @Test func anItemUnderAKeptAccountFolderCanBeLeftOut() throws {
            var root = Self.folder(NSFileProviderItemIdentifier.rootContainer.rawValue, NextcloudKit.shared.nkCommonInstance.rootFileName, in: Self.account.davFilesUrl)
            root.keepDownloaded = true
            manager.addItemMetadata(root)
            var top = DatabaseTestSuites.makeFile(ocId: "top", fileName: "top.txt", serverUrl: Self.account.davFilesUrl)
            top.keepDownloaded = true
            manager.addItemMetadata(top)

            try manager.stopKeeping(top)

            #expect(isLeftOut("top"))
            #expect(isKept(NSFileProviderItemIdentifier.rootContainer.rawValue))
            #expect(try !status().missingFiles.contains("top"))
        }

        @Test func whatIsLeftOutStaysSoAfterARestartAndARepair() async throws {
            try await keepAndLeaveOutSub()

            let (manager, losses) = try repaired()

            #expect(losses.isEmpty)
            #expect(manager.isLeftOut("sub"))
            #expect(manager.itemMetadata(ocId: "sub")?.keepDownloaded == false)
        }

        // MARK: - Stopping

        @Test func aCanceledListingThrowsAndPuttingBackLeavesNothingKept() async throws {
            let keep = try manager.beginKeep(of: pin)
            let task = Task { [listing = listing(), pin] in
                try await listing.keep(pin, didBegin: { withUnsafeCurrentTask { $0?.cancel() } })
            }
            await #expect(throws: CancellationError.self) { try await task.value }

            try manager.cancelKeep(keep)

            #expect(!isKept("pin"))
            #expect(try !status().hasKeptItems && !status().isListing)
        }

        @Test func puttingBackKeepsWhatWasKeptAndLeftOutBefore() async throws {
            try await keepAndLeaveOutSub()
            let keep = try manager.beginKeep(of: stored("sub"))
            try await listing().keep(stored("sub"))

            try manager.cancelKeep(keep)

            #expect(isLeftOut("sub") && !isKept("b"))
            #expect(isKept("pin") && isKept("a"))
        }

        @Test func cancelingInsideAFolderWhichWasKeptMeanwhileLeavesItKept() async throws {
            let outer = try manager.beginKeep(of: pin)
            try manager.beginKeeping(pin)
            manager.addItemMetadata(Self.folder("sub", "Sub", in: Self.pinPath))
            let inner = try manager.beginKeep(of: stored("sub"))
            try await listing().keep(stored("sub"))
            try await listing().keep(pin)
            manager.endKeep(outer)

            try manager.cancelKeep(inner)

            #expect(["pin", "a", "sub", "b"].allSatisfy(isKept))
        }

        @Test func cancelingTheOuterKeepLeavesTheRunningInnerOne() async throws {
            manager.addItemMetadata(Self.folder("sub", "Sub", in: Self.pinPath))
            let outer = try manager.beginKeep(of: pin)
            try manager.beginKeeping(pin)
            let inner = try manager.beginKeep(of: stored("sub"))
            try await listing().keep(stored("sub"))

            try manager.cancelKeep(outer)

            #expect(!isKept("pin"))
            #expect(isKept("sub") && isKept("b"))

            try manager.cancelKeep(inner)

            #expect(!isKept("sub") && !isKept("b"))
            #expect(try !status().hasKeptItems && !status().isListing)
        }

        @Test func cancelingDoesNotUndoARemovalChosenMeanwhile() async throws {
            try await listing().keep(pin)
            try manager.stopKeeping(stored("pin"))
            try manager.chooseToKeep(stored("a"))
            let keep = try manager.beginKeep(of: stored("a"))
            try manager.chooseToKeep(stored("a"))
            try manager.stopKeeping(stored("a"))

            try manager.cancelKeep(keep)

            #expect(!isKept("a"))
        }

        @Test func whatArrivedInAFolderKeptBeforeIsKeptAfterCanceling() async throws {
            var sub = Self.folder("sub", "Sub", in: Self.pinPath)
            sub.keepDownloaded = true
            manager.addItemMetadata(sub)
            let keep = try manager.beginKeep(of: pin)
            try await listing().keep(pin)

            try manager.cancelKeep(keep)

            #expect(!isKept("pin") && !isKept("a"))
            #expect(isKept("sub") && isKept("b"))
            #expect(try status().missingFiles == ["b"])
        }

        @Test func keepingWaitsForAFolderAnotherRunReads() async throws {
            #expect(manager.claimListing(of: "pin"))
            let other = Task { [manager] in
                try await Task.sleep(nanoseconds: 200_000_000)
                manager.endClaim(of: "pin")
            }

            try await listing().keep(pin)
            try await other.value

            #expect(["pin", "a", "sub", "b"].allSatisfy(isKept))
        }

        @Test func theListingReportsHowFarItIs() async throws {
            var reports = [[Int]]()

            try await listing().keep(pin, report: { reports.append([$0, $1]) })

            #expect(reports == [[1, 2], [2, 2]])
        }

        // MARK: - Repair

        private func repaired() throws -> (manager: FilesDatabaseManager, losses: DatabaseRepair.Losses) {
            let url = try #require(manager.databaseURL)
            let losses = try DatabaseRepair.salvage(url)
            try DatabaseRepair.install(at: url)
            let repaired = try FilesDatabaseManager(
                account: Self.account, databaseDirectory: url.deletingLastPathComponent(),
                fileProviderDomainIdentifier: .init(url.deletingPathExtension().lastPathComponent),
                log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults
            )
            return (repaired, losses)
        }

        @Test func aRepairKeepsItsRecordsAndTheirState() async throws {
            server.enumerateErrorBySuffix["/Pin/Sub"] = NKError(statusCode: 403, fallbackDescription: "Forbidden")
            try await listing().keep(pin)

            let (manager, losses) = try repaired()

            let status = try manager.keptDownloads()
            #expect(losses.isEmpty)
            #expect(status.hasUnreadableFolders && !status.isListing)
        }

        @Test func aRepairWhichCannotReadTheRecordsListsThePinsAgain() throws {
            try keptFolder()
            try manager.database.writer.write { try $0.execute(sql: "DROP TABLE unlistedKeptFolder") }

            #expect(try repaired().manager.keptDownloads().isListing)
        }

        // MARK: - What is missing

        /// A kept folder which is listed, so that only its files count.
        private func keptFolder() throws {
            var folder = pin
            folder.keepDownloaded = true
            folder.visitedDirectory = true
            manager.addItemMetadata(folder)
            try manager.discardListing(of: folder.ocId)
        }

        private func file(_ ocId: String, downloaded: Bool, etag: String = "1") -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: ocId + ".txt", serverUrl: Self.pinPath)
            metadata.downloaded = downloaded
            metadata.etag = etag
            return metadata
        }

        @Test func theCountIsNotCutAt500() throws {
            try keptFolder()
            for index in 0 ..< 600 {
                manager.addItemMetadata(file("file-\(index)", downloaded: false))
            }

            #expect(try status().missingFiles.count == 600)
        }

        @Test func anOlderVersionIsNotOnThisMac() throws {
            try keptFolder()
            var metadata = file("f", downloaded: true)
            manager.addItemMetadata(metadata)
            #expect(try status().missingFiles.isEmpty)

            metadata.etag = "2"
            manager.addItemMetadata(metadata)

            #expect(try status().missingFiles == ["f"])
        }

        @Test func aDownloadBringsTheNewVersion() throws {
            try keptFolder()
            var metadata = file("f", downloaded: true)
            manager.addItemMetadata(metadata)
            metadata.etag = "2"
            manager.addItemMetadata(metadata)
            let log = FileProviderLogMock()
            let operation = DownloadOperation(ocId: "f", cancellation: NetworkOperationCancellation(log: log), log: log)
            _ = try #require(manager.beginDownload(operation))

            _ = try manager.finishDownload(operation, status: .normal, downloaded: true)

            #expect(try status().missingFiles.isEmpty)
        }

        @Test func anUploadFromThisMacIsOnThisMac() throws {
            try keptFolder()
            var metadata = file("f", downloaded: true)
            manager.addItemMetadata(metadata)
            metadata.etag = "2"
            manager.addItemMetadata(metadata)
            #expect(try status().missingFiles == ["f"])
            var record = ItemMetadataRecord(metadata)
            record.acceptUpload(etag: "3", modificationDate: Date(), size: 1, checksum: nil)

            manager.addItemMetadata(record.metadata)

            #expect(try status().missingFiles.isEmpty)
        }

        @Test func aLockDoesNotMakeAFileOlder() throws {
            try keptFolder()
            var metadata = file("f", downloaded: true)
            manager.addItemMetadata(metadata)
            metadata.etag = "2"
            metadata.fileProviderContentVersion = "1"

            manager.addItemMetadata(metadata)

            #expect(try status().missingFiles.isEmpty)
            // Without this, the test would pass when nothing makes a file older.
            metadata.etag = "3"
            metadata.fileProviderContentVersion = nil
            manager.addItemMetadata(metadata)
            #expect(try status().missingFiles == ["f"])
        }

        @Test func aPackageCountsAsOneItem() throws {
            try keptFolder()
            var package = Self.folder("package", "Notes.rtfd", in: Self.pinPath)
            package.visitedDirectory = true
            manager.addItemMetadata(package)
            manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "member", fileName: "TXT.rtf", serverUrl: Self.pinPath + "/Notes.rtfd"))

            #expect(try status().missingFiles == ["package"])
        }

        @Test func aFileMovedIntoAPinnedFolderCounts() throws {
            try keptFolder()
            var sub = Self.folder("sub", "Sub", in: Self.pinPath)
            sub.visitedDirectory = true
            manager.addItemMetadata(sub)
            manager.addItemMetadata(DatabaseTestSuites.makeFile(ocId: "moved", fileName: "m.txt", serverUrl: Self.subPath))

            #expect(try status().missingFiles == ["moved"])
        }

        @Test func nothingKeptIsSaid() throws {
            manager.addItemMetadata(file("f", downloaded: false))

            let status = try status()

            #expect(!status.hasKeptItems && status.missingFiles.isEmpty && !status.isListing)
        }
    }

    /// "Remove Downloaded Items" goes on past what macOS refuses.
    @Suite("Download removal")
    struct DownloadRemovalTests {
        private let items = ["a", "b", "c"].map { NSFileProviderItemIdentifier($0) }

        @Test func aRefusalDoesNotStopTheRest() async {
            var asked = [String]()

            let tally = await DownloadRemoval.remove(items) { identifier in
                asked.append(identifier.rawValue)
                if identifier.rawValue == "a" { throw NSFileProviderError(.nonEvictable) }
            }

            #expect(asked == ["a", "b", "c"])
            #expect(tally == DownloadRemoval.Tally(removed: 2, kept: 1))
        }

        @Test func anItemMacOSDoesNotHaveIsNotKept() async {
            let tally = await DownloadRemoval.remove(items) { _ in throw NSFileProviderError(.noSuchItem) }

            #expect(tally == DownloadRemoval.Tally())
        }

        @Test func anUnsentEditAloneIsRefusedAndNothingIsEvicted() async {
            await #expect(throws: (any Error).self) {
                _ = try await DownloadRemoval.remove(items[0], holdsUnsentEdit: true, isAlone: true) { _ in Issue.record("Evicted") }
            }
        }

        @Test func anUnsentEditAmongOthersStaysAndIsCounted() async throws {
            let tally = try await DownloadRemoval.remove(items[0], holdsUnsentEdit: true, isAlone: false) { _ in Issue.record("Evicted") }

            #expect(tally == DownloadRemoval.Tally(kept: 1))
        }

        @Test func theReportCountsWhatStayed() {
            let text = DownloadRemoval.error(for: .init(removed: 1, kept: 3)).localizedDescription

            #expect(text.contains("3") && text.contains("other downloads"))
        }

        @Test func theReportDoesNotSayOthersWereRemovedWhenNoneWere() {
            let text = DownloadRemoval.error(for: .init(kept: 3)).localizedDescription

            #expect(text.contains("3") && !text.contains("other downloads"))
        }
    }

    @Suite("Kept download requests")
    struct KeptDownloadRequestsTests {
        private let requests = KeptDownloadRequests()

        private let start = Date(timeIntervalSinceReferenceDate: 0)

        /// - Returns: The items asked for, how often macOS was told, and whether the list was read.
        private func run(listed: Bool = false, after seconds: Double = 0, missing: [String] = ["a"], refusing: Set<String> = []) async -> (asked: [String], told: Int, isRead: Bool) {
            var asked = [String]()
            var told = 0
            var isRead = false
            await requests.run(listed: listed, at: start.addingTimeInterval(seconds), tell: { told += 1 }, missing: { isRead = true; return missing }) { identifier in
                asked.append(identifier)
                if refusing.contains(identifier) { throw NSFileProviderError(.noSuchItem) }
            }
            return (asked, told, isRead)
        }

        @Test func aListingTellsMacOSAndAsksForWhatIsMissing() async {
            let result = await run(listed: true)

            #expect(result.asked == ["a"] && result.told == 1)
        }

        @Test func aRefusedRequestIsAskedAgainAfterAWhile() async {
            _ = await run(listed: true, refusing: ["a"])

            let soon = await run(after: 10)
            let later = await run(after: 60)
            let afterwards = await run(after: 3600)

            #expect(!soon.isRead && soon.told == 0)
            #expect(later.asked == ["a"] && later.told == 1)
            #expect(!afterwards.isRead && afterwards.told == 0)
        }

        @Test func aRefusedRequestIsNeverGivenUp() async {
            var asked = 0
            for hour in 0 ..< 20 {
                asked += await run(listed: hour == 0, after: Double(hour) * 3600, refusing: ["a"]).asked.count
            }

            #expect(asked == 20)
        }

        @Test func aListingAsksAgainAtOnce() async {
            _ = await run(listed: true, refusing: ["a"])

            let result = await run(listed: true, after: 1)

            #expect(result.asked == ["a"])
        }

        @Test func onceNothingIsMissingNothingIsRead() async {
            _ = await run(listed: true, refusing: ["a"])
            _ = await run(after: 3600, missing: [])

            let result = await run(after: 7200)

            #expect(!result.isRead && result.told == 0)
        }

        @Test func withNothingToDoTheListIsNotRead() async {
            let result = await run()

            #expect(!result.isRead)
        }

        @Test func askingForEverythingWaitsForTheNextRun() async {
            requests.askForAll()

            let result = await run(listed: false)

            #expect(result.asked == ["a"])
        }
    }
}
