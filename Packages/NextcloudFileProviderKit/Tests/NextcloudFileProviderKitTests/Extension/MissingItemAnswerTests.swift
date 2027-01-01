//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import os
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)
private let path = "Folder/Report.txt"

private func isMissing(_ error: (any Error)?) -> Bool { (error as? NSFileProviderError)?.code == .noSuchItem }

/// macOS deletes an item from disk when a change of it is answered with `noSuchItem`, and creates the folder of a new item again.
extension BlockSyncTests {
    @Suite("Answers about missing items")
    struct MissingItemAnswerTests {
        /// The database knows the folder, but not the file.
        private func fixtureWithoutRow() async throws -> UnknownItemFixture {
            let fixture = UnknownItemFixture()
            let file = fixture.server[path]
            fixture.server[path] = nil
            try await fixture.recordItems()
            fixture.server[path] = file
            return fixture
        }

        /// A deeper function can throw it about any item.
        @Test(arguments: [reportID, folderID, "another", nil])
        func noFunctionCanReportAnEditAsMissing(named: String?) async throws {
            let fixture = UnknownItemFixture()
            defer { fixture.finish() }
            let thrown = named.map { NSError.fileProviderErrorForNonExistentItem(withIdentifier: .init($0)) } ?? NSFileProviderError(.noSuchItem) as NSError
            let edit = OfferedChange(operation: .init(kind: .modify, item: .init(reportID)), baseVersion: nil, contents: nil, progress: Progress(), server: ServerAccess(fixture.server.kit))
            let creation = OfferedChange(operation: .init(kind: .create, item: .init("new"), parent: .init(folderID), name: "Report.txt"), baseVersion: nil, contents: nil, progress: Progress(), server: ServerAccess(fixture.server.kit))

            let edited = await fixture.provider.conclude(edit, with: thrown, in: fixture.manager)
            let created = await fixture.provider.conclude(creation, with: thrown, in: fixture.manager)
            #expect((edited as? CocoaError)?.code == .fileWriteUnknown)
            #expect(isMissing(created) == (named == folderID))
            #expect(try fixture.manager.openFailures().totalCount == 2)
        }

        /// The edit waits for the user, and macOS sends only the new name.
        @Test func aRenameDoesNotRemoveAHeldEdit() async throws {
            let fixture = try await fixtureWithoutRow()
            defer { fixture.finish() }
            fixture.server[path] = nil
            #expect(try await (fixture.modify().error as? NSFileProviderError)?.code == .cannotSynchronize)

            let question = try #require(try fixture.manager.questions().first)

            // macOS repeats it by itself.
            for _ in 0 ..< 3 {
                #expect(try await !isMissing(fixture.modify(fields: [.filename], name: "Renamed.txt").error))
            }

            #expect(try fixture.manager.questions().map(\.revision) == [question.revision])
        }

        /// - Parameter search: The one before whose answer somebody deletes the file.
        @Test(arguments: 1 ... 5)
        func anEditOfferedAsNewIsNeverReportedAsMissing(search: Int) async throws {
            let fixture = try await fixtureWithoutRow()
            defer { fixture.finish() }
            let searches = OSAllocatedUnfairLock(initialState: 0)
            fixture.server.run { [server = fixture.server] in
                guard $0.method == "SEARCH", searches.withLock({ $0 += 1; return $0 }) == search else { return }
                server[path] = nil
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fixture.edit.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
                _ = fixture.provider.createItem(
                    basedOn: ItemTemplate(reportID, "Report.txt", in: .init(folderID), contentType: .plainText), fields: [.contents, .filename], contents: url,
                    options: .deletionConflicted, request: NSFileProviderRequest()
                ) { _, _, _, error in answer(error) }
            }

            #expect(!isMissing(error))
        }

        /// The other case is `aRenameOfAFileTheServerNoLongerHasRemovesIt`.
        @Test func theMissingFolderOfANewFileIsReported() async throws {
            let fixture = UnknownItemFixture()
            defer { fixture.finish() }
            fixture.server["Folder"] = nil
            fixture.server[path] = nil

            let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
                _ = fixture.provider.createItem(
                    basedOn: ItemTemplate("new", "New.txt", in: .init(folderID), contentType: .plainText), fields: [.contents, .filename], contents: URL(filePath: "/dev/null"),
                    request: NSFileProviderRequest()
                ) { _, _, _, error in answer(error) }
            }

            #expect(isMissing(error))
        }
    }
}
