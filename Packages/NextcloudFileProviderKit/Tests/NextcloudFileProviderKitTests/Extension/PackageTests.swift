//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

private let folderID = UnknownItemFixture.identifier(41)
private let packageID = UnknownItemFixture.identifier(60)
private let nestedFolderID = UnknownItemFixture.identifier(61)
private let memberID = UnknownItemFixture.identifier(62)
private let deepMemberID = UnknownItemFixture.identifier(63)

private extension UnknownItemFixture {
    /// macOS has opened a package that is on the server.
    static func withOpenedPackage(offersTrash: Bool = false) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(offersTrash: offersTrash)
        if offersTrash {
            fixture.server.setListsTrash()
        }
        fixture.server["Folder/Doc.rtfd"] = .init(number: 60, directory: true, etag: "package-1")
        fixture.server["Folder/Doc.rtfd/Parts"] = .init(number: 61, directory: true, etag: "parts-1")
        fixture.server["Folder/Doc.rtfd/TXT.rtf"] = .init(number: 62, etag: "v1", contents: Data("text".utf8))
        fixture.server["Folder/Doc.rtfd/Parts/image.png"] = .init(number: 63, etag: "v1", contents: Data("image".utf8))
        try await fixture.recordItems()
        try fixture.materialize(folderID)
        let error: (any Error)? = await waitForAnswer { answer in
            _ = fixture.provider.fetchContents(for: .init(packageID), version: nil, request: NSFileProviderRequest()) { url, _, error in
                if let url { try? FileManager.default.removeItem(at: url) }
                answer(error)
            }
        }
        try #require(error == nil)
        try fixture.materialize(packageID)
        try #require(fixture.manager.itemMetadata(ocId: deepMemberID)?.downloaded == true)
        return fixture
    }

    /// macOS changes the package as one item.
    func changePackage(
        to name: String = "Doc.rtfd", in parent: NSFileProviderItemIdentifier, fields: NSFileProviderItemFields, version: String = "package-1", contents: URL? = nil
    ) async -> (item: Item?, error: (any Error)?) {
        await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(packageID, name, in: parent, contentType: .rtfd),
                baseVersion: .init(contentVersion: Data(version.utf8), metadataVersion: Data()), changedFields: fields, contents: contents, request: NSFileProviderRequest()
            ) { item, _, _, error in answer((item as? Item, error)) }
        }
    }

    func reported(changesSince anchor: Date? = nil) async throws -> [String] {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet, account: server.account, remoteInterface: server.kit, dbManager: manager, domain: nil, scanLimits: .untimed, log: FileProviderLogMock()
        )
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        if let anchor {
            enumerator.enumerateChanges(for: observer, from: Enumerator.syncAnchor(at: anchor, storeIdentity: manager.storeIdentity))
        } else {
            enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
        }
        let identifiers = try await observer.identifiers()
        await MainActor.run {}
        return identifiers
    }
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    /// macOS has a package as one item. It can never place an item inside, and tries again without end.
    @Test func whatIsInAPackageIsNotReportedToMacOS() async throws {
        let fixture = try await UnknownItemFixture.withOpenedPackage()
        defer { fixture.finish() }
        let items = try await fixture.reported()
        #expect(items.contains(packageID))
        #expect(Set([nestedFolderID, memberID, deepMemberID]).isDisjoint(with: items))
    }

    /// A bundle which is no package is an ordinary folder for macOS.
    @Test func whatIsInAFrameworkIsReported() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/F.framework"] = .init(number: 60, directory: true, etag: "framework-1")
        fixture.server["Folder/F.framework/F"] = .init(number: 62, etag: "v1", contents: Data("lib".utf8))
        try await fixture.recordItems()

        let enumerator = try fixture.provider.enumerator(for: .init(packageID), request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))

        #expect(try await observer.identifiers().contains(memberID))
    }

    @Test(arguments: [false, true], [false, true])
    func aSyncedPackageGoesToTheServersTrashAndBack(isOpened: Bool, isRenamed: Bool) async throws {
        let fixture = try await UnknownItemFixture.withOpenedPackage(offersTrash: true)
        defer { fixture.finish() }
        if !isOpened {
            fixture.manager.setMaterializationStates([(ocId: packageID, downloaded: false, visitedDirectory: false)])
        }
        let start = Date()

        let trashed = await fixture.changePackage(to: isRenamed ? "Doc 2.rtfd" : "Doc.rtfd", in: .trashContainer, fields: isRenamed ? [.parentItemIdentifier, .filename] : .parentItemIdentifier)

        #expect(trashed.error == nil)
        #expect(trashed.item?.parentItemIdentifier == .trashContainer)
        #expect(trashed.item?.isBundleOrPackage == true)
        #expect(trashed.item?.itemVersion.contentVersion == Data("package-1".utf8))
        #expect(fixture.server["Folder/Doc.rtfd"] == nil)
        #expect(fixture.server.requests(method: "DELETE").count == 1)
        #expect(try fixture.manager.excludedFromSyncMarkerExists(ocId: packageID) == false)
        #expect(try await Set([nestedFolderID, memberID, deepMemberID]).isDisjoint(with: fixture.reported(changesSince: start)))

        let restored = await fixture.changePackage(to: "Doc.rtfd", in: .init(folderID), fields: isRenamed ? [.parentItemIdentifier, .filename] : .parentItemIdentifier)

        #expect(restored.error == nil)
        #expect(restored.item?.itemIdentifier.rawValue == packageID)
        #expect(restored.item?.filename == "Doc.rtfd")
        #expect(restored.item?.parentItemIdentifier.rawValue == folderID)
        #expect(restored.item?.itemVersion.contentVersion == Data("package-1".utf8))
        #expect(fixture.server["Folder/Doc.rtfd/Parts/image.png"]?.contents == Data("image".utf8))
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    @Test(arguments: [false, true])
    func aPackageIsRestoredIntoAnotherFolder(isRenamed: Bool) async throws {
        let fixture = try await UnknownItemFixture.withOpenedPackage(offersTrash: true)
        defer { fixture.finish() }
        #expect(await fixture.changePackage(in: .trashContainer, fields: .parentItemIdentifier).error == nil)
        let name = isRenamed ? "Doc 2.rtfd" : "Doc.rtfd"

        let restored = await fixture.changePackage(to: name, in: .rootContainer, fields: isRenamed ? [.parentItemIdentifier, .filename] : .parentItemIdentifier)

        #expect(restored.error == nil)
        #expect(restored.item?.filename == name)
        #expect(restored.item?.parentItemIdentifier == .rootContainer)
        #expect(restored.item?.itemVersion.contentVersion == Data("package-1".utf8))
        #expect(fixture.server["Folder/Doc.rtfd"] == nil)
        #expect(fixture.server[name + "/Parts/image.png"]?.contents == Data("image".utf8))
        #expect(fixture.manager.itemMetadata(ocId: deepMemberID)?.serverUrl == fixture.server.account.davFilesUrl + "/" + name + "/Parts")
    }

    /// macOS keeps what is excluded, and its deletion of the item that follows stays on this Mac.
    @Test(arguments: [NSFileProviderItemFields.parentItemIdentifier, [.parentItemIdentifier, .contents]])
    func aPackageWithChangesStaysInTheTrashOfThisMac(fields: NSFileProviderItemFields) async throws {
        let fixture = try await UnknownItemFixture.withOpenedPackage(offersTrash: true)
        defer { fixture.finish() }
        let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: contents) }
        if !fields.contains(.contents) {
            #expect((await fixture.changePackage(in: .init(folderID), fields: .contents, contents: contents).error as? NSFileProviderError)?.code == .excludedFromSync)
        }

        let trashed = await fixture.changePackage(in: .trashContainer, fields: fields, contents: fields.contains(.contents) ? contents : nil)

        #expect((trashed.error as? NSFileProviderError)?.code == .excludedFromSync)
        #expect(await fixture.delete(packageID, baseVersion: Data("package-1".utf8)) == nil)
        #expect(fixture.server["Folder/Doc.rtfd"] != nil)
        #expect(fixture.server.requests(method: "DELETE").isEmpty)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// The edit was made in the Trash, where the server takes none.
    @Test func aPackageEditedInTheTrashStaysOnThisMac() async throws {
        let fixture = try await UnknownItemFixture.withOpenedPackage(offersTrash: true)
        defer { fixture.finish() }
        #expect(await fixture.changePackage(in: .trashContainer, fields: .parentItemIdentifier).error == nil)

        let edited = await fixture.changePackage(in: .trashContainer, fields: .contents, contents: URL(filePath: "/tmp"))

        #expect((edited.error as? NSFileProviderError)?.code == .excludedFromSync)
        #expect(await fixture.delete(packageID, baseVersion: Data("package-1".utf8)) == nil)
        #expect(fixture.server.requests(method: "DELETE").count == 1, "Only the move to the Trash.")
    }

    /// This Mac can have the only copy, and a package is not uploaded.
    @Test func aPackageTheServersTrashNoLongerHasStaysOnThisMac() async throws {
        let fixture = try await UnknownItemFixture.withOpenedPackage(offersTrash: true)
        defer { fixture.finish() }
        #expect(await fixture.changePackage(in: .trashContainer, fields: .parentItemIdentifier).error == nil)
        fixture.server.emptyTrash()

        let restored = await fixture.changePackage(in: .init(folderID), fields: .parentItemIdentifier)

        #expect((restored.error as? NSFileProviderError)?.code == .excludedFromSync)
        #expect(await fixture.delete(packageID, baseVersion: Data("package-1".utf8)) == nil)
        #expect(try fixture.manager.openFailures().totalCount == 0)
    }

    /// macOS downloads a package again as one item when its version changes.
    @Test func aPackageInATrashedFolderKeepsItsVersion() async throws {
        let fixture = try await UnknownItemFixture.withOpenedPackage(offersTrash: true)
        defer { fixture.finish() }
        let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.modifyItem(
                ItemTemplate(folderID, "Folder", in: .trashContainer, contentType: .folder), baseVersion: .init(contentVersion: Data("folder-1".utf8), metadataVersion: Data()),
                changedFields: .parentItemIdentifier, contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }

        #expect(error == nil)
        let row = try #require(fixture.manager.itemMetadata(ocId: packageID))
        #expect(row.isTrashed)
        #expect(row.fileProviderContentVersion == "package-1")
    }

    @Test func aPackageChangedOnTheServerIsReported() async throws {
        let fixture = try await UnknownItemFixture.withOpenedPackage()
        defer { fixture.finish() }
        _ = try await fixture.reported(changesSince: Date())
        fixture.server["Folder/Doc.rtfd/TXT.rtf"] = .init(number: 62, etag: "v2", contents: Data("new text".utf8))
        fixture.server["Folder/Doc.rtfd"]?.etag = "package-2"
        fixture.server["Folder"]?.etag = "folder-2"

        let changes = try await fixture.reported(changesSince: Date())

        #expect(changes.contains(packageID))
        #expect(!changes.contains(memberID))
    }
}
