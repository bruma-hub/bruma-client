//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)

private extension UnknownItemFixture {
    /// macOS gives the target of a link, and no contents.
    func createLink(_ name: String = "link", in parent: NSFileProviderItemIdentifier, options: NSFileProviderCreateItemOptions = []) async -> (any Error)? {
        await Self.waitForAnswer { answer in
            _ = provider.createItem(
                basedOn: ItemTemplate("__fp/fs/fileID(1)", name, in: parent, contentType: .symbolicLink), fields: [.contents, .filename], contents: nil, options: options,
                request: NSFileProviderRequest()
            ) { answer($3) }
        }
    }
}

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Suite("Symbolic links")
    struct SymbolicLinkTests {
        /// macOS repeats the creation without end after any other error, and offers the link again when the app asks for it.
        @Test(arguments: [(NSFileProviderItemIdentifier.rootContainer, "/link"), (.init(folderID), "/Folder/link")], [NSFileProviderCreateItemOptions(), .mayAlreadyExist])
        func aLinkStaysOnThisMacAndIsReported(place: (parent: NSFileProviderItemIdentifier, path: String), options: NSFileProviderCreateItemOptions) async throws {
            let fixture = UnknownItemFixture()
            defer { fixture.finish() }
            try await fixture.recordItems()
            let app = ExclusionCapturingAppProxy()
            fixture.provider.app = app
            let requests = fixture.server.requests.count

            let error = await fixture.createLink(in: place.parent, options: options)

            #expect((error as? NSFileProviderError)?.code == .excludedFromSync)
            #expect(app.captured.map(\.relativePath) == [place.path])
            #expect(app.captured.map(\.fileName) == ["link"])
            #expect(app.captured.first?.reason == ItemExclusionReporter.reasonText(for: .symbolicLink))
            // `SYNC_FAILED` comes with a new search for changes.
            #expect(app.reportedSyncStatuses == ["SYNC_STARTED", "SYNC_FINISHED"])
            #expect(try fixture.manager.openFailures().totalCount == 0)
            #expect(fixture.server.requests.count == requests)
            // macOS then asks for the deletion of what it excluded.
            #expect(await fixture.delete("__fp/fs/fileID(1)") == nil)
            #expect(fixture.server.requests(method: "DELETE").isEmpty)
        }

        @Test func aLinkOnTheIgnoreListIsReportedAsIgnored() async throws {
            let fixture = UnknownItemFixture()
            defer { fixture.finish() }
            try await fixture.recordItems()
            fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.part"], log: FileProviderLogMock())
            let app = ExclusionCapturingAppProxy()
            fixture.provider.app = app

            #expect(await (fixture.createLink("link.part", in: .rootContainer) as? NSFileProviderError)?.code == .excludedFromSync)
            #expect(app.captured.map(\.reason) == [ItemExclusionReporter.reasonText(for: .ignored)])
        }

        /// Its path has the engine's own name for the folder until a listing places it again.
        @Test(arguments: [("link", UTType.symbolicLink), ("Doc.rtfd", .package), ("Notes.part", .plainText)])
        func whatStaysOnThisMacIsNotReportedInAParkedFolder(name: String, contentType: UTType) async throws {
            let fixture = UnknownItemFixture()
            defer { fixture.finish() }
            try await fixture.recordItems()
            fixture.provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: ["*.part"], log: FileProviderLogMock())
            let app = ExclusionCapturingAppProxy()
            fixture.provider.app = app
            let folder = try #require(fixture.manager.itemMetadata(ocId: folderID))
            var parked = folder
            parked.fileName += FolderPlacement.holdingNameSeparator + "1"
            fixture.manager.addItemMetadata(parked)
            try #require(fixture.manager.itemMetadata(ocId: folderID)?.isAtHoldingPath == true)

            func create() async -> (any Error)? {
                await UnknownItemFixture.waitForAnswer { answer in
                    _ = fixture.provider.createItem(
                        basedOn: ItemTemplate("__fp/fs/fileID(1)", name, in: .init(folderID), contentType: contentType), fields: .filename, contents: nil, request: NSFileProviderRequest()
                    ) { answer($3) }
                }
            }
            let answer = await create()
            if contentType == .plainText {
                #expect((answer as? NSFileProviderError)?.code == .excludedFromSync)
            } else {
                // macOS repeats this one.
                #expect((answer as? CocoaError)?.code == .fileWriteUnknown)
            }
            #expect(app.captured.isEmpty)

            fixture.manager.addItemMetadata(folder)
            #expect((await create() as? NSFileProviderError)?.code == .excludedFromSync)
            #expect(app.captured.map(\.relativePath) == ["/Folder/" + name])
        }

        /// Without an item macOS would remove the link, and there is nothing of it on the server.
        @Test(arguments: [NSFileProviderItemIdentifier.trashContainer, .init(folderID)], [NSFileProviderCreateItemOptions(), .mayAlreadyExist])
        func aLinkInTheTrashStaysThereWithoutAReport(parent: NSFileProviderItemIdentifier, options: NSFileProviderCreateItemOptions) async throws {
            let fixture = UnknownItemFixture(offersTrash: true)
            defer { fixture.finish() }
            fixture.server.setListsTrash()
            try await fixture.recordItems()
            let trashingError: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
                _ = fixture.provider.modifyItem(
                    ItemTemplate(folderID, "Folder", in: .trashContainer, contentType: .folder), baseVersion: .init(contentVersion: Data("folder-1".utf8), metadataVersion: Data()),
                    changedFields: .parentItemIdentifier, contents: nil, request: NSFileProviderRequest()
                ) { answer($3) }
            }
            try #require(trashingError == nil)
            let app = ExclusionCapturingAppProxy()
            fixture.provider.app = app

            #expect(await (fixture.createLink(in: parent, options: options) as? NSFileProviderError)?.code == .excludedFromSync)
            #expect(app.captured.isEmpty)
            #expect(try fixture.manager.openFailures().totalCount == 0)
        }
    }
}
