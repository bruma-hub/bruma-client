//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import UniformTypeIdentifiers

@Suite("Types of folders")
struct FolderTypeTests {
    private func folder(named name: String) -> SendableItemMetadata {
        var folder = SendableItemMetadata(ocId: "folder", fileName: name, account: Account(user: "user", id: "user", serverUrl: "https://example.com", password: ""))
        folder.directory = true
        folder.contentType = "httpd/unix-directory"
        return folder
    }

    @Test(arguments: ["Release 26.1", "2024.05.01", "plans.txt", "a.unknown", "site.com", ".git", "ends with."])
    func aFolderWithADotIsAnOrdinaryFolder(name: String) {
        #expect(Item.contentType(for: folder(named: name)) == .folder)
        #expect(!Item.isBundleOrPackage(contentType: Item.contentType(for: folder(named: name)), filename: name))
    }

    @Test(arguments: [("Doc.rtfd", UTType.rtfd), ("Tool.app", .applicationBundle), ("L.framework", .framework)])
    func aFolderOfATypeMacOSKnowsKeepsIt(name: String, type: UTType) {
        #expect(Item.contentType(for: folder(named: name)) == type)
        #expect(Item.isBundleOrPackage(contentType: type, filename: name))
    }
}
