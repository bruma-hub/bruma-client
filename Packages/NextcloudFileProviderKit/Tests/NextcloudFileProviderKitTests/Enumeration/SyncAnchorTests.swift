//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

///
/// Coverage for the version tag embedded in sync anchors.
///
struct SyncAnchorTests {
    let storeIdentity = UUID().uuidString

    @Test func anchorsCarryTheExtensionVersionStoreVersionAndIdentity() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        let anchor = Enumerator.syncAnchor(at: date, storeIdentity: storeIdentity)
        let raw = try #require(String(data: anchor.rawValue, encoding: .utf8))

        #expect(raw.hasPrefix(Enumerator.currentExtensionVersion() + "+store\(StoreVersion.current)+\(storeIdentity)|"))
        let parsed = try #require(Enumerator.parseSyncAnchor(anchor))
        #expect(parsed.version == Enumerator.anchorVersionTag(storeIdentity: storeIdentity))
        #expect(parsed.date == date)
    }

    @Test func anchorsFromAnotherStoreVersionDoNotMatchTheRunningTag() throws {
        let raw = "\(Enumerator.currentExtensionVersion())+store\(StoreVersion.current + 1)+\(storeIdentity)|2024-01-01T00:00:00Z"
        let anchor = try NSFileProviderSyncAnchor(#require(raw.data(using: .utf8)))

        let parsed = try #require(Enumerator.parseSyncAnchor(anchor))
        #expect(parsed.version != Enumerator.anchorVersionTag(storeIdentity: storeIdentity))
    }

    @Test func anchorsFromAnotherStoreIdentityDoNotMatchTheRunningTag() throws {
        let anchor = Enumerator.syncAnchor(at: Date(), storeIdentity: UUID().uuidString)

        let parsed = try #require(Enumerator.parseSyncAnchor(anchor))
        #expect(parsed.version != Enumerator.anchorVersionTag(storeIdentity: storeIdentity))
    }

    @Test func anchorsWithoutAStoreIdentityDoNotMatchTheRunningTag() throws {
        // The tag of the builds which carried only the store version.
        let raw = "\(Enumerator.currentExtensionVersion())+store1|2024-01-01T00:00:00Z"
        let anchor = try NSFileProviderSyncAnchor(#require(raw.data(using: .utf8)))

        let parsed = try #require(Enumerator.parseSyncAnchor(anchor))
        #expect(parsed.version != Enumerator.anchorVersionTag(storeIdentity: storeIdentity))
    }

    /// Right after macOS accepted the changes, and before that is recorded, it can ask with the new anchor. Two enumerators of the same second must not share one, or this request gets the same changes again and nobody looks at the server.
    @Test func aSearchRightAfterAnotherOneLooksAtTheServer() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        try fixture.materialize(UnknownItemFixture.identifier(41))
        func makeEnumerator() throws -> Enumerator {
            try Enumerator(
                enumeratedItemIdentifier: .workingSet, account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, scanLimits: .untimed, log: FileProviderLogMock()
            )
        }
        var enumerators = try [makeEnumerator(), makeEnumerator(), makeEnumerator()]
        while try Set(enumerators.map { try #require(Enumerator.parseSyncAnchor($0.currentAnchor)).date }).count > 1 {
            enumerators = try [makeEnumerator(), makeEnumerator(), makeEnumerator()]
        }
        defer { enumerators.forEach { $0.invalidate() } }
        let (accepted, search, nextSearch) = (enumerators[0].currentAnchor, enumerators[1], enumerators[2])
        let nextObserver = RecordingObserver()

        search.enumerateChanges(for: FinishObserver { anchor in
            fixture.server["New.txt"] = .init(number: 48, etag: "n")
            let requests = fixture.server.requests.count
            nextSearch.enumerateChanges(for: nextObserver, from: anchor)
            // The first search records that its changes were accepted once this returns.
            let end = ContinuousClock.now + asyncTestTimeout
            while fixture.server.requests.count == requests, ContinuousClock.now < end {
                usleep(1000)
            }
        }, from: accepted)

        #expect(try await nextObserver.identifiers().contains(UnknownItemFixture.identifier(48)))
    }

    @Test func anchorsOfEarlierBuildsStayValid() throws {
        let raw = "\(Enumerator.anchorVersionTag(storeIdentity: storeIdentity))|2024-01-01T00:00:00Z"

        let parsed = try #require(Enumerator.parseSyncAnchor(NSFileProviderSyncAnchor(Data(raw.utf8))))

        #expect(parsed.version == Enumerator.anchorVersionTag(storeIdentity: storeIdentity))
        #expect(parsed.date == Date(timeIntervalSince1970: 1_704_067_200))
    }
}

private final class FinishObserver: NSObject, NSFileProviderChangeObserver, @unchecked Sendable {
    private let finish: (NSFileProviderSyncAnchor) -> Void

    init(finish: @escaping (NSFileProviderSyncAnchor) -> Void) {
        self.finish = finish
    }

    func didUpdate(_: [any NSFileProviderItemProtocol]) {}
    func didDeleteItems(withIdentifiers _: [NSFileProviderItemIdentifier]) {}
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing _: Bool) { finish(anchor) }
    func finishEnumeratingWithError(_: any Error) {}
}
