//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import os
import Testing

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
/// What the server lists in a share without the right to delete.
private let withoutDeletion = "SGNVW"

private extension UnknownItemFixture {
    static func withoutRightToDelete(_ path: String = "Folder/Report.txt", trash: Bool = true) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: trash)
        fixture.server.setListsTrash()
        fixture.server[path]?.permissions = withoutDeletion
        try await fixture.recordItems()
        return fixture
    }

    func item(_ identifier: String = reportID) async -> Item? {
        await Self.waitForAnswer { answer in
            _ = provider.item(for: .init(identifier), request: NSFileProviderRequest()) { item, _ in answer(item as? Item) }
        }
    }

    func moveToTrash(_ identifier: String = reportID, as name: String, renames: Bool = false) async -> (item: Item?, error: (any Error)?) {
        let isFolder = identifier == folderID
        return await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(identifier, name, in: .trashContainer, contentType: isFolder ? .folder : .plainText),
                baseVersion: .init(contentVersion: Data((isFolder ? "folder-1" : "v1").utf8), metadataVersion: Data()),
                changedFields: renames ? [.parentItemIdentifier, .filename] : .parentItemIdentifier, contents: nil, request: NSFileProviderRequest()
            ) { item, _, _, error in answer((item as? Item, error)) }
        }
    }

    /// macOS asks what changed on the server.
    func changes() async throws -> [String] {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(timeIntervalSinceNow: -2), storeIdentity: manager.storeIdentity))
        let changes = try await observer.identifiers()
        await MainActor.run {}
        return changes
    }

    var removals: [String] {
        server.requests.map(\.method).filter { ["DELETE", "MOVE"].contains($0) }
    }
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Suite("Right to delete")
    struct DeletionRightTests {
        @Test func trashIsOfferedOnlyWithTheRightToDelete() async throws {
            let fixture = try await UnknownItemFixture.withoutRightToDelete()
            defer { fixture.finish() }

            let kept = try #require(await fixture.item())
            #expect(kept.capabilities == [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting])
            #expect(try #require(await fixture.item(folderID)).capabilities.isSuperset(of: [.allowsTrashing, .allowsDeleting]))
        }

        /// macOS keeps what an item allowed until the item is reported again.
        @Test func anUpdateReportsKnownItemsWithoutTheRightOnce() async throws {
            let earlier = try await UnknownItemFixture.withoutRightToDelete()
            earlier.server["Folder/Other.txt"] = .init(number: 43, etag: "v1")
            _ = try await earlier.listFolder()
            let known = [folderID, reportID, UnknownItemFixture.identifier(43)].compactMap(earlier.manager.itemMetadata(ocId:))
            try #require(known.count == 3 && earlier.manager.markReported(known))
            let changes = try await earlier.changes()
            try #require(changes == [])
            let databaseURL = try #require(earlier.manager.databaseURL)
            let defaults = FileProviderDomainDefaults(
                identifier: .init(databaseURL.deletingPathExtension().lastPathComponent), log: FileProviderLogMock(), defaults: DatabaseTestSuites.defaults
            )
            #expect(defaults.hasWithdrawnTrash)
            defaults.hasWithdrawnTrash = false

            let updated = try UnknownItemFixture(restarting: earlier)
            #expect(try await updated.changes() == [reportID])
            let reported = updated.manager.itemMetadata(ocId: reportID)?.syncTime

            let restarted = try UnknownItemFixture(restarting: updated)
            defer { restarted.finish() }
            #expect(restarted.manager.itemMetadata(ocId: reportID)?.syncTime == reported)
        }

        /// The server's trash lists no permissions.
        @Test func whatIsInTheTrashKeepsItsCapabilities() async throws {
            let fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            fixture.server.setListsTrash()
            try await fixture.recordItems()

            let trashed = await fixture.moveToTrash(as: "Report.txt")

            #expect(trashed.error == nil)
            #expect(trashed.item?.parentItemIdentifier == .trashContainer)
            #expect(trashed.item?.capabilities.contains(.allowsTrashing) == true)
        }

        /// A script can still move the item, which Finder does not offer.
        @Test(arguments: [reportID, folderID], [false, true])
        func whatMayNotBeDeletedReturnsFromTheTrash(identifier: String, renamed: Bool) async throws {
            let isFolder = identifier == folderID
            let fixture = try await UnknownItemFixture.withoutRightToDelete(isFolder ? "Folder" : "Folder/Report.txt")
            defer { fixture.finish() }
            let name = isFolder ? "Folder" : "Report.txt"

            let refusal = await fixture.moveToTrash(identifier, as: renamed ? "Other" : name, renames: renamed)

            #expect(refusal.error == nil)
            #expect(refusal.item?.filename == name)
            #expect(refusal.item?.parentItemIdentifier.rawValue == (isFolder ? NSFileProviderItemIdentifier.rootContainer.rawValue : folderID))
            #expect(fixture.removals.isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        @Test func aDeletionWithoutTheRightIsRejected() async throws {
            let fixture = try await UnknownItemFixture.withoutRightToDelete()
            defer { fixture.finish() }

            let error = await fixture.delete() as? NSFileProviderError

            #expect(error?.code == .deletionRejected)
            #expect((error?.userInfo[NSFileProviderErrorItemKey] as? Item)?.itemIdentifier.rawValue == reportID)
            #expect(fixture.removals.isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// The server lists the right, but refuses, as for a folder with something in it that may not be deleted.
        @Test(arguments: [reportID, folderID], [false, true])
        func aRefusedDeletionGivesTheItemBack(identifier: String, renamed: Bool) async throws {
            let fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            try await fixture.recordItems()
            fixture.server.answer { $0.method == "DELETE" ? DAVServerMock.davError(403, "Forbidden") : nil }
            let isFolder = identifier == folderID
            let name = isFolder ? "Folder" : "Report.txt"

            let trashed = await fixture.moveToTrash(identifier, as: renamed ? "Other" : name, renames: renamed)
            let deletion = await fixture.delete(identifier, baseVersion: Data((isFolder ? "folder-1" : "v1").utf8)) as? NSFileProviderError

            #expect(trashed.error == nil)
            #expect(trashed.item?.itemIdentifier.rawValue == identifier)
            #expect(trashed.item?.filename == name)
            #expect(trashed.item?.parentItemIdentifier.rawValue == (isFolder ? NSFileProviderItemIdentifier.rootContainer.rawValue : folderID))
            #expect(fixture.file != nil)
            #expect(deletion?.code == .deletionRejected)
            #expect(fixture.manager.itemMetadata(ocId: identifier)?.deleted == false)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// The item then is where macOS gets it, also when its new name stays.
        @Test(arguments: [reportID, folderID])
        func aNewNameThatCannotBeTakenBackIsTold(identifier: String) async throws {
            let fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            try await fixture.recordItems()
            let moves = OSAllocatedUnfairLock(initialState: 0)
            fixture.server.answer { request in
                if request.method == "DELETE" { return DAVServerMock.davError(403, "Forbidden") }
                guard request.method == "MOVE" else { return nil }
                return moves.withLock { $0 += 1; return $0 } == 1 ? nil : DAVServerMock.davError(503, "ServiceUnavailable")
            }

            let trashed = await fixture.moveToTrash(identifier, as: "Other", renames: true)

            #expect(trashed.error == nil)
            #expect(trashed.item?.filename == "Other")
            #expect(trashed.item?.parentItemIdentifier != .trashContainer)
            #expect(fixture.server[identifier == folderID ? "Other" : "Folder/Other"] != nil)
            #expect(moves.withLock { $0 } == 2)
        }

        /// macOS sends the name again, also when a listing told it that the item has it. The server refuses to move an item onto itself.
        @Test(arguments: [reportID, folderID], [false, true])
        func aTrashingThatFailedAfterTheNewNameIsRepeated(identifier: String, restarts: Bool) async throws {
            var fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            fixture.server.setListsTrash()
            try await fixture.recordItems()
            fixture.server.answer { $0.method == "DELETE" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil }
            #expect(await fixture.moveToTrash(identifier, as: "Other", renames: true).error != nil)
            fixture.server.answer(with: nil)
            if restarts {
                fixture = try UnknownItemFixture(restarting: fixture)
            }

            let trashed = await fixture.moveToTrash(identifier, as: "Other", renames: true)

            #expect(trashed.error == nil)
            #expect(trashed.item?.filename == "Other")
            #expect(trashed.item?.parentItemIdentifier == .trashContainer)
            #expect(fixture.removals == ["MOVE", "DELETE", "DELETE"])
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        @Test(arguments: [reportID, folderID])
        func anItemThatMayOnlyBeDeletedIsTrashedUnderItsName(identifier: String) async throws {
            let fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            fixture.server.setListsTrash()
            try await fixture.recordItems()
            fixture.server.answer { $0.method == "MOVE" ? DAVServerMock.davError(403, "Forbidden") : nil }

            let trashed = await fixture.moveToTrash(identifier, as: "Other", renames: true)

            #expect(trashed.error == nil)
            #expect(trashed.item?.parentItemIdentifier == .trashContainer)
            #expect(trashed.item?.filename == (identifier == folderID ? "Folder" : "Report.txt"))
            #expect(fixture.server[identifier == folderID ? "Folder" : "Folder/Report.txt"] == nil)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// As for the root of an external storage, whose own listing has every right.
        @Test(arguments: [reportID, folderID])
        func anItemThatMayNotBeRenamedOrDeletedReturnsFromTheTrash(identifier: String) async throws {
            let fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            try await fixture.recordItems()
            fixture.server.answer { ["MOVE", "DELETE"].contains($0.method) ? DAVServerMock.davError(403, "Forbidden") : nil }

            let trashed = await fixture.moveToTrash(identifier, as: "Other", renames: true)

            #expect(trashed.error == nil)
            #expect(trashed.item?.filename == (identifier == folderID ? "Folder" : "Report.txt"))
            #expect(trashed.item?.parentItemIdentifier != .trashContainer)
            #expect(fixture.server[identifier == folderID ? "Folder" : "Folder/Report.txt"] != nil)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }

        /// The server keeps the ETag when the rights of a share change, so no listing has told of it.
        @Test(arguments: [reportID, folderID], [false, true])
        func aWithdrawnRightIsRecorded(identifier: String, deletes: Bool) async throws {
            let fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            try await fixture.recordItems()
            let isFolder = identifier == folderID
            fixture.server[isFolder ? "Folder" : "Folder/Report.txt"]?.permissions = isFolder ? "SGNVCK" : withoutDeletion

            let item: Item? = if deletes {
                await (fixture.delete(identifier, baseVersion: Data((isFolder ? "folder-1" : "v1").utf8)) as? NSFileProviderError)?.userInfo[NSFileProviderErrorItemKey] as? Item
            } else {
                await fixture.moveToTrash(identifier, as: isFolder ? "Folder" : "Report.txt").item
            }

            let capabilities = try #require(item).capabilities
            #expect(capabilities.isDisjoint(with: [.allowsTrashing, .allowsDeleting]))
            #expect(capabilities.isSuperset(of: [.allowsRenaming, .allowsWriting]))
            #expect(await fixture.item(identifier)?.capabilities == capabilities)
        }

        @Test func anEditOfWhatMayNotBeDeletedReachesTheServer() async throws {
            let fixture = try await UnknownItemFixture.withoutRightToDelete()
            defer { fixture.finish() }
            let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fixture.edit.write(to: contents)
            defer { try? FileManager.default.removeItem(at: contents) }

            let returned: (item: Item?, error: (any Error)?) = await UnknownItemFixture.waitForAnswer { answer in
                _ = fixture.provider.modifyItem(
                    ItemTemplate(reportID, "Other.txt", in: .trashContainer, contentType: .plainText), baseVersion: .init(contentVersion: Data("v1".utf8), metadataVersion: Data()),
                    changedFields: [.contents, .parentItemIdentifier, .filename], contents: contents, request: NSFileProviderRequest()
                ) { item, _, _, error in answer((item as? Item, error)) }
            }

            #expect(returned.error == nil)
            #expect(returned.item?.filename == "Report.txt")
            #expect(returned.item?.parentItemIdentifier.rawValue == folderID)
            let uploaded = try #require(fixture.file)
            #expect(uploaded.contents == fixture.edit)
            #expect(returned.item.map { String(decoding: $0.itemVersion.contentVersion, as: UTF8.self) } == uploaded.etag)
            #expect(fixture.removals.isEmpty)
        }

        /// Only this Mac has the file, so its failure must stay listed and the folder must not count as settled for it.
        @Test func aFileNeverUploadedKeepsItsFailureInAFolderThatReturns() async throws {
            let fixture = try await UnknownItemFixture.withoutRightToDelete("Folder")
            defer { fixture.finish() }
            fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
            #expect(try await (fixture.create().error as? NSFileProviderError)?.code == .insufficientQuota)
            let listed = try fixture.manager.openFailures().failures.map(\.kind)
            try #require(listed == [.storageFull])

            let returned = await fixture.moveToTrash(folderID, as: "Folder")

            #expect(returned.item?.parentItemIdentifier == .rootContainer)
            #expect(try fixture.manager.openFailures().failures.map(\.kind) == listed)
            fixture.server.answer(with: nil)
            #expect(try await fixture.create().error == nil)
            #expect(fixture.server["Folder/New.txt"]?.contents == fixture.edit)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }
    }
}
