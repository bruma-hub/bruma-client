//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudCapabilitiesKit
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import os
import Testing
@testable import TestInterface

///
/// "Lock File" and "Unlock File" in Finder.
///
@Suite("User locks", .timeLimit(.minutes(10)))
struct UserLockTests {
    private static let document = UnknownItemFixture.identifier(42)
    private static let userLock = NKLockType.user.rawValue

    /// A server with a document which macOS has listed.
    private func listed(lockedBy owner: String? = nil, type: Int = Self.userLock) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(locks: true)
        fixture.server["Folder/Report.txt"]?.lockOwnerType = type
        if let owner {
            fixture.server["Folder/Report.txt"]?.lockOwner = owner
            fixture.server["Folder/Report.txt"]?.lockToken = "files_lock/held"
        }
        for path in ["", "/Folder"] {
            let listing = await Enumerator.readServerUrl(
                fixture.server.account.davFilesUrl + path, account: fixture.server.account, remoteInterface: fixture.server.kit,
                dbManager: fixture.manager, log: FileProviderLogMock()
            )
            try #require(listing.error == nil)
        }
        fixture.server.forgetRequests()
        return fixture
    }

    private func perform(_ action: NSFileProviderExtensionActionIdentifier, in fixture: UnknownItemFixture) async -> NSError? {
        await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.performAction(identifier: action, onItemsWithIdentifiers: [.init(Self.document)]) { answer($0 as NSError?) }
        }
    }

    private func stored(_ fixture: UnknownItemFixture) throws -> SendableItemMetadata {
        try #require(fixture.manager.itemMetadata(ocId: Self.document))
    }

    @Test func lockingStoresWhatTheServerAnswers() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }

        #expect(await perform(.lock, in: fixture) == nil)

        #expect(fixture.server.requests(method: "LOCK").count == 1)
        let document = try stored(fixture)
        #expect(document.lock)
        #expect(document.lockOwner == fixture.server.account.id)
        #expect(document.lockOwnerType == Self.userLock)
    }

    @Test func unlockingRemovesTheOwnLock() async throws {
        let fixture = try await listed(lockedBy: "user")
        defer { fixture.server.stop() }

        #expect(await perform(.unlock, in: fixture) == nil)

        #expect(fixture.server.requests(method: "UNLOCK").count == 1)
        #expect(try !stored(fixture).lock)
    }

    /// The menu can be older than the server's state.
    @Test func aLockSomebodyElseTookMeanwhileIsNotRemoved() async throws {
        let fixture = try await listed(lockedBy: "user")
        defer { fixture.server.stop() }
        fixture.server["Folder/Report.txt"]?.lockOwner = "ana"

        let error = await perform(.unlock, in: fixture)

        #expect(error?.localizedDescription == "User has locked this file.")
        #expect(fixture.server.requests(method: "UNLOCK").isEmpty)
        #expect(try stored(fixture).lockOwner == "ana")
    }

    @Test func aLockOfAProgramIsNotRemoved() async throws {
        let fixture = try await listed(lockedBy: "user")
        defer { fixture.server.stop() }
        fixture.server["Folder/Report.txt"]?.lockOwnerType = NKLockType.token.rawValue

        _ = await perform(.unlock, in: fixture)

        #expect(fixture.server.requests(method: "UNLOCK").isEmpty)
        #expect(try stored(fixture).lock)
    }

    @Test func aRefusedLockKeepsTheState() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server.answer { $0.method == "LOCK" ? DAVServerMock.davError(423, "Locked") : nil }

        let error = await perform(.lock, in: fixture)

        #expect(error?.localizedDescription == "This file is locked on the server. Try again later.")
        #expect(try !stored(fixture).lock)
    }

    @Test func aLockedFileIsNotLockedAgain() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server["Folder/Report.txt"]?.lockOwner = "ana"
        fixture.server["Folder/Report.txt"]?.lockToken = "files_lock/held"

        let error = await perform(.lock, in: fixture)

        #expect(error?.localizedDescription == "User has locked this file.")
        #expect(fixture.server.requests(method: "LOCK").isEmpty)
    }

    @Test func unlockingAFileWithoutLockOnTheServerEndsWithoutAnError() async throws {
        let fixture = try await listed(lockedBy: "user")
        defer { fixture.server.stop() }
        fixture.server.answer { $0.method == "UNLOCK" ? DAVServerMock.davError(412, "PreconditionFailed") : nil }

        #expect(await perform(.unlock, in: fixture) == nil)

        #expect(try !stored(fixture).lock)
    }

    @Test(arguments: [DAVServerMock.Reply.offline.status, 429])
    func anUnreachableServerIsNoSignInError(status: Int) async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server.answer { $0.method == "LOCK" ? DAVServerMock.Reply(status: status) : nil }

        let error = await perform(.lock, in: fixture)

        #expect(error?.localizedDescription == "Bruma could not reach your server.")
        #expect(error?.domain != NSFileProviderErrorDomain)
        #expect(try !stored(fixture).lock)
    }

    /// An office suite writes a lock file for the document the person locked, and deletes it when the document is closed.
    @Test func openingAndClosingADocumentKeepsTheOwnLock() async throws {
        let fixture = try await listed(lockedBy: "user")
        defer { fixture.server.stop() }
        let lockFile = ".~lock.Report.txt#"

        let _: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.createItem(
                basedOn: ItemTemplate("lock-file", lockFile, in: .init(UnknownItemFixture.identifier(41)), contentType: .data),
                fields: [.contents, .filename], contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }

        #expect(fixture.server.requests(method: "LOCK").isEmpty)
        #expect(fixture.server.requests(method: "UNLOCK").isEmpty)
        #expect(try stored(fixture).lockOwnerType == Self.userLock)
    }

    // MARK: - Lock files of an office suite

    private static let lockFile = ".~lock.Report.txt#"

    private func open(in fixture: UnknownItemFixture) async {
        let _: (any Error)? = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.createItem(
                basedOn: ItemTemplate("lock-file", Self.lockFile, in: .init(UnknownItemFixture.identifier(41)), contentType: .data),
                fields: [.contents, .filename], contents: nil, request: NSFileProviderRequest()
            ) { _, _, _, error in answer(error) }
        }
    }

    private func close(in fixture: UnknownItemFixture) async -> (any Error)? {
        await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.deleteItem(identifier: .init("lock-file"), baseVersion: NSFileProviderItemVersion(), request: NSFileProviderRequest()) { answer($0) }
        }
    }

    @Test func aLockThePersonTookElsewhereIsNotReplacedByOpeningTheDocument() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server["Folder/Report.txt"]?.lockOwnerType = Self.userLock
        fixture.server["Folder/Report.txt"]?.lockToken = "files_lock/elsewhere"

        await open(in: fixture)

        #expect(fixture.server.requests(method: "LOCK").isEmpty)
        #expect(try stored(fixture).lockOwnerType == Self.userLock)
    }

    @Test func closingADocumentKeepsALockThePersonTookElsewhere() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server["Folder/Report.txt"]?.lockOwnerType = NKLockType.token.rawValue
        await open(in: fixture)
        try #require(fixture.server.requests(method: "LOCK").count == 1)
        fixture.server["Folder/Report.txt"]?.lockOwnerType = Self.userLock
        fixture.server["Folder/Report.txt"]?.lockTime += 600

        #expect(await close(in: fixture) == nil)

        #expect(fixture.server.requests(method: "UNLOCK").isEmpty)
        #expect(fixture.server["Folder/Report.txt"]?.lockToken != nil)
    }

    /// Such a server answers every LOCK with a person's lock.
    @Test func aServerWithoutLockTypesStillHasTheDocumentReleased() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server["Folder/Report.txt"]?.lockOwnerType = Self.userLock
        await open(in: fixture)
        try #require(fixture.server.requests(method: "LOCK").count == 1)

        #expect(await close(in: fixture) == nil)

        #expect(fixture.server.requests(method: "UNLOCK").count == 1)
    }

    /// The person can lock between the read and the LOCK, which a server with lock types then answers with that lock.
    @Test func aPersonsLockAnsweringTheLockOfAServerWithTypesStays() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server.answer { request in
            guard request.path.hasSuffix("/cloud/capabilities") else { return nil }
            let body = #"{"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK"},"data":{"version":{"string":"32.0.5","major":32,"minor":0,"micro":5},"capabilities":{"files":{"locking":"1.0","api-feature-lock-type":true}}}}}"#
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        }
        await open(in: fixture)
        try #require(fixture.server.requests(method: "LOCK").count == 1)

        #expect(await close(in: fixture) == nil)

        #expect(fixture.server.requests(method: "UNLOCK").isEmpty)
    }

    @Test(arguments: [0, -1])
    func aLockWithoutAnEndStaysTheOwnLock(timeout: Int) async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server["Folder/Report.txt"]?.lockTimeout = timeout

        #expect(await perform(.lock, in: fixture) == nil)

        #expect(try stored(fixture).lockTimeOut == nil)
        #expect(try stored(fixture).isUserLocked(by: fixture.server.account.id))
    }

    @Test func anEndedLockOfThePersonTakenHereIsRemoved() throws {
        let manager = DatabaseTestSuites.makeManager()
        var metadata = DatabaseTestSuites.makeFile(ocId: "document", fileName: "Report.txt")
        lock(&metadata, until: .distantPast)
        metadata.lockToken = "files_lock/token"
        manager.addItemMetadata(metadata)

        _ = manager.clearEndedLocks()

        #expect(try #require(manager.itemMetadata(ocId: "document")).lock == false)
    }

    @Test func aStaleMenuOnAFileAnAppLockedSaysSo() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }
        fixture.server["Folder/Report.txt"]?.lockOwnerType = NKLockType.token.rawValue
        fixture.server["Folder/Report.txt"]?.lockToken = "files_lock/held"

        for action in [NSFileProviderExtensionActionIdentifier.lock, .unlock] {
            #expect(await perform(action, in: fixture)?.localizedDescription == "An app has locked this file. Close the file in that app, then try again.")
        }

        #expect(fixture.server.requests(method: "LOCK").isEmpty)
        #expect(fixture.server.requests(method: "UNLOCK").isEmpty)
    }

    @Test func aFolderIsNotLocked() async throws {
        let fixture = try await listed()
        defer { fixture.server.stop() }

        let error: NSError? = await UnknownItemFixture.waitForAnswer { answer in
            _ = fixture.provider.performAction(identifier: .lock, onItemsWithIdentifiers: [.init(UnknownItemFixture.identifier(41))]) { answer($0 as NSError?) }
        }

        #expect(error != nil)
        #expect(fixture.server.requests(method: "LOCK").isEmpty)
    }

    @Test func whatTheServerCanDoIsLearnedWithTheFirstItem() async throws {
        let fixture = UnknownItemFixture(locks: true)
        defer { fixture.server.stop() }
        try #require(!fixture.manager.domainDefaults.serverCanLock)

        fixture.provider.resumeRequestsAfterAccountSetup()
        // What every item handed to macOS asks.
        _ = await fixture.manager.offersTrash(on: fixture.provider.remote)

        let deadline = ContinuousClock.now + asyncTestTimeout
        while !fixture.manager.domainDefaults.serverCanLock, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.manager.domainDefaults.serverCanLock)
    }

    @Test func capabilitiesReadBeforeAreToldToANewReader() async throws {
        let account = UUID().uuidString
        let capabilities = try #require(Capabilities(data: Data(#"{"ocs":{"data":{"version":{"major":32,"minor":0,"micro":0},"capabilities":{}}}}"#.utf8)))
        await RetrievedCapabilitiesActor.shared.setCapabilities(forAccount: account, capabilities: capabilities)
        let told = OSAllocatedUnfairLock(initialState: 0)

        await RetrievedCapabilitiesActor.shared.whenRead(forAccount: account) { _ in told.withLock { $0 += 1 } }

        #expect(told.withLock { $0 } == 1)
    }

    // MARK: - What the menu offers

    private struct Offer: Equatable {
        var lock: Bool
        var unlock: Bool
    }

    private func makeItem(
        canLock: Bool = true, manager: FilesDatabaseManager = DatabaseTestSuites.makeManager(),
        change: (inout SendableItemMetadata) -> Void = { _ in }
    ) -> Item {
        let account = DatabaseTestSuites.account
        var metadata = DatabaseTestSuites.makeFile(ocId: "document", fileName: "Report.txt")
        metadata.fileId = "42"
        metadata.permissions = "RGDNVW"
        metadata.uploaded = true
        change(&metadata)
        manager.domainDefaults.serverCanLock = canLock
        return Item(
            metadata: metadata, parentItemIdentifier: .rootContainer, account: account,
            remoteInterface: MockRemoteInterface(account: account), dbManager: manager,
            displayFileActions: false, remoteSupportsTrash: true, log: FileProviderLogMock()
        )
    }

    private func offer(_ item: Item) -> Offer {
        Offer(lock: item.userInfo?["displayLock"] as? Bool == true, unlock: item.userInfo?["displayUnlock"] as? Bool == true)
    }

    private func lock(_ metadata: inout SendableItemMetadata, owner: String = DatabaseTestSuites.account.id, type: Int = Self.userLock, until end: Date? = nil) {
        metadata.lock = true
        metadata.lockOwner = owner
        metadata.lockOwnerType = type
        metadata.lockTimeOut = end
    }

    @Test func anUnlockedFileCanBeLocked() {
        #expect(offer(makeItem()) == Offer(lock: true, unlock: false))
    }

    @Test func aServerWhichCannotLockOffersNothing() {
        #expect(offer(makeItem(canLock: false)) == Offer(lock: false, unlock: false))
        #expect(offer(makeItem(canLock: false) { lock(&$0) }) == Offer(lock: false, unlock: false))
        #expect(offer(makeItem()) == Offer(lock: true, unlock: false))
    }

    @Test func onlyAFileTheServerHasAndThePersonMayChangeCanBeLocked() {
        #expect(offer(makeItem { $0.permissions = "RGDNV" }) == Offer(lock: false, unlock: false))
        #expect(offer(makeItem { $0.directory = true }) == Offer(lock: false, unlock: false))
        #expect(offer(makeItem { $0.uploaded = false }) == Offer(lock: false, unlock: false))
        #expect(offer(makeItem { $0.fileId = "" }) == Offer(lock: false, unlock: false))
        #expect(offer(makeItem { $0.status = Status.uploadConflictCopy.rawValue }) == Offer(lock: false, unlock: false))
        #expect(offer(makeItem { $0.isLockFileOfLocalOrigin = true }) == Offer(lock: false, unlock: false))
        #expect(offer(makeItem()) == Offer(lock: true, unlock: false))
    }

    @Test func theOwnLockCanBeRemovedAndLeavesTheFileWritable() {
        let item = makeItem { lock(&$0) }

        #expect(offer(item) == Offer(lock: false, unlock: true))
        #expect(item.capabilities.isSuperset(of: [.allowsWriting, .allowsRenaming, .allowsDeleting]))
        #expect(item.fileSystemFlags.contains(.userWritable))
    }

    @Test(arguments: [("ana", NKLockType.user), (DatabaseTestSuites.account.id, .app), (DatabaseTestSuites.account.id, .token)])
    func aLockOfSomebodyElseOrOfAProgramStays(owner: String, type: NKLockType) {
        let item = makeItem { lock(&$0, owner: owner, type: type.rawValue) }

        #expect(offer(item) == Offer(lock: false, unlock: false))
        #expect(!item.capabilities.contains(.allowsWriting))
        #expect(!item.fileSystemFlags.contains(.userWritable))
    }

    @Test func anEndedLockCanBeTakenAgain() {
        #expect(offer(makeItem { lock(&$0, until: .distantPast) }) == Offer(lock: true, unlock: false))
    }

    // MARK: - What the server can do

    private func capabilities(_ files: String, sharing: Bool = true) throws -> Capabilities {
        let body = #"{"ocs":{"meta":{"status":"ok","statuscode":200,"message":"OK"},"data":{"version":{"major":32,"minor":0,"micro":0},"capabilities":{"files":{\#(files)},"files_sharing":{"api_enabled":\#(sharing)}}}}}"#
        return try #require(Capabilities(data: Data(body.utf8)))
    }

    @Test func whatTheServerCanDoIsKeptAndItsItemsAreHandedOverAgainOnce() throws {
        let manager = DatabaseTestSuites.makeManager()
        var metadata = DatabaseTestSuites.makeFile(ocId: "document", fileName: "Report.txt")
        metadata.syncTime = .distantPast
        manager.addItemMetadata(metadata)
        let before = try #require(manager.itemMetadata(ocId: "document")).syncTime

        #expect(try manager.noteServerFeatures(capabilities(#""locking":"1.0""#)))
        #expect(manager.domainDefaults.serverCanLock)
        #expect(manager.domainDefaults.serverCanShare)
        #expect(try #require(manager.itemMetadata(ocId: "document")).syncTime > before)
        #expect(try !manager.noteServerFeatures(capabilities(#""locking":"1.0""#)))

        #expect(try manager.noteServerFeatures(capabilities("", sharing: false)))
        #expect(!manager.domainDefaults.serverCanLock)
        #expect(!manager.domainDefaults.serverCanShare)
    }

    @Test func aChangedSettingGivesAnItemAnotherVersion() {
        let manager = DatabaseTestSuites.makeManager()
        let before = makeItem(canLock: false, manager: manager).itemVersion.metadataVersion

        #expect(makeItem(canLock: true, manager: manager).itemVersion.metadataVersion != before)
    }

    @Test func aServerWithoutSharingOffersNone() {
        let manager = DatabaseTestSuites.makeManager()
        #expect(makeItem(manager: manager).userInfo?["displayShare"] as? Bool == true)

        manager.domainDefaults.serverCanShare = false

        #expect(makeItem(manager: manager).userInfo?["displayShare"] as? Bool != true)
    }
}
