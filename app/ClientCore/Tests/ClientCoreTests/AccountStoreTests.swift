// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

private func account(
    server: String = "https://cloud.example.com",
    loginName: String = "ana@example.com",
    userID: String = "ana",
    displayName: String = "Ana"
) -> Account {
    Account(server: URL(string: server)!, loginName: loginName, userID: userID, displayName: displayName)
}

struct AccountTests {
    @Test(arguments: [
        ("https://cloud.example.com", "ana", "cloud.example.com", "cloud.example.com (ana)"),
        ("https://cloud.example.com:8443", "ana", "cloud.example.com:8443", "cloud.example.com-8443 (ana)"),
        ("https://example.com/nextcloud", "a/b:c", "example.com", "example.com (a-b-c)"),
        ("https://cloud.example.com", "ana@cloud.app", "cloud.example.com", "cloud.example.com (ana@cloud.app)"),
    ])
    func namesTheServerAndFolder(server: String, userID: String, label: String, folder: String) {
        let account = account(server: server, userID: userID)
        #expect(account.serverLabel == label)
        #expect(account.folderName == folder)
    }

    @Test func isTheSameUserDespiteAnotherLoginAndDisplayName() {
        #expect(account().isSameUser(as: account(loginName: "ana", displayName: "Ana Ruiz")))
    }

    @Test func isAnotherUserOnAnotherServerOrWithAnotherUserID() {
        #expect(!account().isSameUser(as: account(server: "https://other.example.com")))
        #expect(!account().isSameUser(as: account(userID: "bea")))
    }
}

struct AccountStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var fileURL: URL { directory.appending(path: "accounts.json") }
    private var store: AccountStore { AccountStore(fileURL: fileURL) }

    private func removeDirectory() {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func loadsWhatWasSaved() throws {
        defer { removeDirectory() }
        let accounts = [account(), account(server: "https://cloud.example.com:8443", userID: "bea")]
        try store.save(accounts)
        #expect(try store.load() == accounts)
    }

    @Test func loadsAMissingFileAsNoAccounts() throws {
        #expect(try store.load() == [])
    }

    @Test func tellsAMissingFileFromAnEmptyList() throws {
        defer { removeDirectory() }
        #expect(!store.fileExists)
        try store.save([])
        #expect(store.fileExists)
        #expect(try store.load() == [])
    }

    @Test func refusesAnInvalidFileAndLeavesItUnchanged() throws {
        defer { removeDirectory() }
        let contents = Data("{ not json".utf8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try contents.write(to: fileURL)

        #expect(throws: DecodingError.self) { try store.load() }
        #expect(try Data(contentsOf: fileURL) == contents)
    }

    @Test func refusesTwoAccountsWithTheSameIDAndLeavesTheFileUnchanged() throws {
        defer { removeDirectory() }
        let ana = account()
        try store.save([ana, ana])
        let contents = try Data(contentsOf: fileURL)

        #expect(throws: DecodingError.self) { try store.load() }
        #expect(try Data(contentsOf: fileURL) == contents)
    }

    @Test func refusesAnUnreadableFile() throws {
        defer { removeDirectory() }
        try store.save([account()])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: fileURL.path)

        #expect(throws: CocoaError.self) { try store.load() }
    }
}

struct ReconciliationTests {
    @Test func addsAccountsWithoutADomainAndRemovesDomainsWithoutAnAccount() {
        let kept = account()
        let new = account(userID: "bea")
        let orphan = UUID()

        let plan = Reconciliation.plan(accounts: [kept, new], domainIDs: [orphan, kept.id])

        #expect(plan.add == [new])
        #expect(plan.remove == [orphan])
    }
}
