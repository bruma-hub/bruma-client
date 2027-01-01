//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

private let folderID = UnknownItemFixture.identifier(41)
private let reportID = UnknownItemFixture.identifier(42)

private extension UnknownItemFixture {
    /// A process that starts while the server cannot be reached.
    static func startedOffline(offersTrash: Bool, wasOnline: Bool = true) async throws -> UnknownItemFixture {
        let earlier = UnknownItemFixture(offersTrash: offersTrash)
        try await earlier.recordItems()
        if wasOnline {
            #expect(await earlier.allowsTrashing() == offersTrash)
        }
        let fixture = try UnknownItemFixture(restarting: earlier)
        let account = fixture.server.account.ncKitAccount
        if let known = await RetrievedCapabilitiesActor.shared.getCapabilities(for: account) {
            await RetrievedCapabilitiesActor.shared.setCapabilities(forAccount: account, capabilities: known.capabilities, retrievedAt: .distantPast)
        }
        fixture.server.answer { _ in .offline }
        return fixture
    }

    /// As macOS keeps it until the item is reported again.
    func allowsTrashing() async -> Bool? {
        await Self.waitForAnswer { answer in
            _ = provider.item(for: .init(reportID), request: NSFileProviderRequest()) { item, _ in answer(item?.capabilities?.contains(.allowsTrashing)) }
        }
    }
}

/// What macOS is told about the Trash while the server does not answer. The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Suite("The Trash without the server")
    struct TrashSupportTests {
        @Test(arguments: [true, false])
        func whatTheServerSaidLastCounts(offersTrash: Bool) async throws {
            let fixture = try await UnknownItemFixture.startedOffline(offersTrash: offersTrash)
            defer { fixture.finish() }
            #expect(await fixture.allowsTrashing() == offersTrash)

            let row = try #require(fixture.manager.itemMetadata(ocId: reportID))
            let listed = try await [row].toFileProviderItems(account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock())
            #expect(listed.map { $0.capabilities.contains(.allowsTrashing) } == [offersTrash])
        }

        @Test func unknownIsNotNo() async throws {
            let fixture = try await UnknownItemFixture.startedOffline(offersTrash: true, wasOnline: false)
            defer { fixture.finish() }
            #expect(await fixture.allowsTrashing() == true)
        }

        @Test func aServerThatLosesItsTrashIsBelieved() async throws {
            let fixture = try await UnknownItemFixture.startedOffline(offersTrash: true)
            defer { fixture.finish() }
            fixture.server.answer { request in
                request.path.hasSuffix("/cloud/capabilities")
                    ? .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK"},"data":{"version":{"string":"32.0.5","minor":0,"micro":5,"major":32},"capabilities":{"files":{"undelete":false}}}}}"#.utf8))
                    : nil
            }
            #expect(await fixture.allowsTrashing() == false)
        }

        /// The folder has another version than the user deleted. Only with a trash on the server may that be looked into.
        @Test func nothingIsDeletedForGoodBecauseTheTrashWasThereBefore() async throws {
            let fixture = try await UnknownItemFixture.startedOffline(offersTrash: true)
            defer { fixture.finish() }
            fixture.server["Folder"]?.etag = "folder-2"
            fixture.server.answer { $0.path.hasSuffix("/cloud/capabilities") ? .init(status: 503) : nil }

            #expect((await fixture.delete(folderID, baseVersion: Data("folder-1".utf8)) as? NSFileProviderError)?.code == .deletionRejected)

            #expect(fixture.server.requests(method: "DELETE").isEmpty)
            #expect(await fixture.allowsTrashing() == true)
        }
    }
}
