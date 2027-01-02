//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
@testable import NextcloudKit
import os
import Testing
@testable import TestInterface

private final class OpenRecordingApp: SyncStatusCapturingAppProxy {
    let opened = OSAllocatedUnfairLock(initialState: [[String]]())

    override func openItemInBrowser(_ fileID: String, remoteItemPath: String, forDomainIdentifier domain: String) {
        opened.withLock { $0.append([fileID, remoteItemPath, domain]) }
    }
}

@Suite("Open in Browser on the main folder", .timeLimit(.minutes(10)))
struct RootOpenInBrowserTests {
    @Test func theMainFolderOffersIt() {
        let account = DatabaseTestSuites.account
        let root = Item.rootContainer(
            account: account, remoteInterface: MockRemoteInterface(account: account), dbManager: DatabaseTestSuites.makeManager(),
            remoteSupportsTrash: true, log: FileProviderLogMock()
        )

        #expect(root.userInfo?["displayOpenInBrowser"] as? Bool == true)
        #expect(root.userInfo?["displayCopyInternalLink"] as? Bool != true)
    }

    @Test func itAsksTheAppForAllFiles() async throws {
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Test")
        let provider = FileProviderExtension(domain: domain, ncKit: NextcloudKit(), clientCodeRequirement: { "always" })
        defer { provider.invalidate() }
        let app = OpenRecordingApp()
        provider.app = app
        let connection = try NSXPCConnection(listenerEndpoint: provider.makeListenerEndpoint())
        defer { connection.invalidate() }
        #expect(provider.addConnection(connection))

        let error: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = provider.performAction(identifier: .openInBrowser, onItemsWithIdentifiers: [.rootContainer]) { answer($0) }
        }

        #expect(error == nil)
        #expect(app.opened.withLock { $0 } == [["", "/", domain.identifier.rawValue]])
    }
}
