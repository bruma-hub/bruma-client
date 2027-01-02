//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
@testable import NextcloudKit
import os
import Testing
import TestInterface

///
/// What the extension saves of its session, what a new instance does with it, and what the app is told about an account.
///
/// Every test has its own domain, server name and database, and removes its Keychain items and settings.
///
@Suite(
    "Session restoration",
    .enabled(
        if: LoginKeychainFixture.isUsable() || LoginKeychainFixture.isRequired,
        "The default keychain is not usable. Set NEXTCLOUD_REQUIRE_LOGIN_KEYCHAIN_TESTS=1 to fail instead of skipping."
    ),
    .loginKeychainTurn,
    // One at a time: they wait for the Keychain and for restorations on the threads that all suites share.
    .serialized,
    .timeLimit(.minutes(10))
)
final class SessionRestorationTests: Sendable {
    private enum ServerReply {
        case accepted
        case rejected
        case unreachable
    }

    private struct ServerState {
        var reply = ServerReply.accepted
        var heldRequests: [@Sendable () -> Void]?
        var authorizations = [String]()
    }

    private let id = UUID().uuidString.lowercased()
    private let otherID = UUID().uuidString.lowercased()
    private let directory: URL
    private let account: Account
    private let server = OSAllocatedUnfairLock(initialState: ServerState())

    private var host: String {
        id + ".invalid"
    }

    init() throws {
        try #require(LoginKeychainFixture.isUsable(), "The default keychain is not usable.")
        account = Account(user: id, id: "server-user", serverUrl: "https://" + id + ".invalid", password: "saved-password")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        startServer()
    }

    deinit {
        MockHTTPURLProtocol.removeHandlers(forHost: host)
        try? FileManager.default.removeItem(at: directory)
        for service in [id, otherID] {
            LoginKeychainFixture.removeAll(service: service)
            UserDefaults.standard.removeObject(forKey: service)
        }
    }

    // MARK: - Fixtures

    private func startServer() {
        let root = URL(string: account.davFilesUrl)?.path ?? ""
        let listing = Data("""
        <d:multistatus xmlns:d="DAV:"><d:response><d:href>\(root)/</d:href><d:propstat>
        <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat></d:response></d:multistatus>
        """.utf8)
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { [server] request in
                let answer: @Sendable () -> Void = {
                    switch server.withLock({ $0.reply }) {
                        case .accepted: request.respond(status: 207, body: listing)
                        case .rejected: request.respond(status: 401)
                        case .unreachable: request.client?.urlProtocol(request, didFailWithError: URLError(.cannotConnectToHost))
                    }
                }
                let isHeld = server.withLock { state in
                    state.authorizations.append(request.request.value(forHTTPHeaderField: "Authorization") ?? "")
                    state.heldRequests?.append(answer)
                    return state.heldRequests != nil
                }
                if !isHeld {
                    answer()
                }
            },
            stop: { _ in }
        )
    }

    private func setServer(_ reply: ServerReply) {
        server.withLock { $0.reply = reply }
    }

    private static func installSession(in remote: NextcloudKit, account: Account, key: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        remote.nkCommonInstance.nksessions.append(NKSession(
            nkCommonInstance: remote.nkCommonInstance,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            account: key,
            userAgent: "FileProvider-test",
            groupIdentifier: "",
            httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1,
            httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: Alamofire.Session(configuration: configuration)
        ))
    }

    private func makeDomain(_ identifier: String) -> NSFileProviderDomain {
        NSFileProviderDomain(identifier: .init(identifier), displayName: LoginKeychainFixture.label)
    }

    private func makeProvider(logDirectory: URL? = nil, httpCache: URLCache? = nil, keychainCalls: Keychain.Calls = .init(), itemImport: ItemImport? = nil) -> FileProviderExtension {
        let remote = NextcloudKit()
        Self.installSession(in: remote, account: account, key: id)
        return FileProviderExtension(
            domain: makeDomain(id),
            ncKit: remote,
            databaseDirectory: directory,
            makeDAVValidationSession: { remote, account, _ in
                let key = UUID().uuidString
                Self.installSession(in: remote, account: account, key: key)
                return key
            },
            nextcloudKitLogDirectory: logDirectory,
            httpCache: httpCache,
            keychainCalls: keychainCalls,
            itemImport: itemImport
        )
    }

    private func makeStore(_ identifier: String) -> SessionStore {
        let log = FileProviderLogMock()
        return SessionStore(
            config: FileProviderDomainDefaults(identifier: .init(identifier), log: log),
            keychain: Keychain(domain: makeDomain(identifier), log: log),
            logDirectory: nil,
            httpCache: URLCache(memoryCapacity: 0, diskCapacity: 0)
        )
    }

    /// Saves the session as an earlier process did.
    private func saveSession(ignoring patterns: [String] = ["*.ignored"]) {
        let store = makeStore(id)
        #expect(store.save(account.preservingAccountKey(from: store.config), passwordIsRequired: true))
        store.config.ignoreList = patterns
    }

    /// Every reply `configureAccount` gives.
    private func configure(_ provider: FileProviderExtension, with account: Account) -> AsyncStream<NSError?> {
        let (replies, reply) = AsyncStream<NSError?>.makeStream()
        provider.configureAccount(
            withUser: account.username, userId: account.id, serverUrl: account.serverUrl, password: account.password, userAgent: "FileProvider-test"
        ) { error in
            reply.yield(error as NSError?)
        }
        return replies
    }

    private func reply(_ replies: AsyncStream<NSError?>) async throws -> NSError?? {
        try await nextTestValue(from: replies)
    }

    private func code(_ reply: NSError??) throws -> AccountSetupError.Code? {
        let error = try #require(reply)
        return try error.map { try #require($0 as? AccountSetupError).code }
    }

    private func eventually(within limit: Duration = asyncTestTimeout, _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The answer comes once the requests of the account have ended.
    private func forget(_ provider: FileProviderExtension) async throws -> Bool? {
        let (answers, answer) = AsyncStream<Bool>.makeStream()
        provider.forgetSession { answer.yield($0) }
        return try await nextTestValue(from: answers)
    }

    private func replacing(user: String? = nil, id: String? = nil, serverUrl: String? = nil, password: String? = nil) -> Account {
        Account(
            user: user ?? account.username, id: id ?? account.id, serverUrl: serverUrl ?? account.serverUrl, password: password ?? account.password
        )
    }

    // MARK: - A hold for the server

    private func release(_ provider: FileProviderExtension) async {
        await withCheckedContinuation { continuation in
            provider.setServerHold(nil, completionHandler: { continuation.resume() })
        }
    }

    @Test func withoutAnAccountTheAppEndsASavedTermsHold() async {
        makeStore(id).config.serverHold = ServerHoldReason.terms.rawValue
        let provider = makeProvider()
        defer { provider.invalidate() }
        #expect(provider.serverHold == .terms)

        await release(provider)

        #expect(provider.serverHold == nil)
    }

    @Test(arguments: [ServerHoldReason.terms, .unsupportedVersion])
    func aHoldDoesNotRefuseAnAccount(reason: ServerHoldReason) async throws {
        makeStore(id).config.serverHold = reason.rawValue
        let provider = makeProvider()
        defer { provider.invalidate() }

        #expect(try await code(reply(configure(provider, with: account))) == nil)
    }

    @Test(arguments: [ServerHoldReason.terms, .unsupportedVersion])
    func removingTheAccountEndsTheHold(reason: ServerHoldReason) async throws {
        let provider = makeProvider()
        defer { provider.invalidate() }
        _ = try await reply(configure(provider, with: account))
        provider.setServerHold(reason)

        provider.removeAccountConfig()

        #expect(provider.serverHold == nil)
    }

    // MARK: - Saving

    @Test func aSavedSessionLoadsEqualAndKeepsThePasswordInTheKeychainOnly() throws {
        let store = makeStore(id)
        let saved = account.preservingAccountKey(from: store.config)

        #expect(store.save(saved, passwordIsRequired: true))
        store.config.ignoreList = ["*.tmp", "Icon\r"]

        #expect(makeStore(id).loadAccount() == saved)
        #expect(makeStore(id).config.ignoreList == ["*.tmp", "Icon\r"])
        #expect(LoginKeychainFixture.password(service: id, account: account.username) == account.password)
        let settings = try #require(UserDefaults.standard.dictionary(forKey: id))
        #expect(!"\(settings)".contains(account.password))
    }

    @Test func setupKeepsThePasswordOutOfDefaultsAndFiles() async throws {
        let provider = makeProvider()
        defer { provider.invalidate() }
        #expect(try await code(reply(configure(provider, with: account))) == nil)

        #expect(LoginKeychainFixture.password(service: id, account: account.username) == account.password)
        #expect(!"\(UserDefaults.standard.dictionaryRepresentation())".contains(account.password))
        let items = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey])?.allObjects as? [URL])
        let files = try items.filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true }
        #expect(!files.isEmpty)
        for file in files {
            #expect(try Data(contentsOf: file).range(of: Data(account.password.utf8)) == nil, "\(file.lastPathComponent)")
        }
    }

    @Test func concurrentChangesOfTheSettingsLoseNothing() async {
        let id = id
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let lostChanges = OSAllocatedUnfairLock(initialState: 0)

        // Threads of their own, because a queue may run the writers one after the other.
        for writer in 0 ..< 2 {
            Thread.detachNewThread {
                let config = FileProviderDomainDefaults(identifier: .init(id), log: FileProviderLogMock())
                for value in 1 ... 1000 {
                    if writer == 0 {
                        config.latestSeenDatabaseVersion = value
                    } else {
                        config.ignoreList = ["\(value)"]
                    }
                    let isKept = writer == 0 ? config.latestSeenDatabaseVersion == value : config.ignoreList == ["\(value)"]
                    if !isKept {
                        lostChanges.withLock { $0 += 1 }
                    }
                }
                finish.yield()
            }
        }

        var iterator = finished.makeAsyncIterator()
        await iterator.next()
        await iterator.next()
        #expect(lostChanges.withLock { $0 } == 0)
    }

    // MARK: - Restoring

    @Test func aNewInstanceHasTheSavedAccountAndIgnoreListWithoutTheApp() async throws {
        do {
            let earlier = makeProvider()
            defer { earlier.invalidate() }
            earlier.setIgnoreList(["*.ignored"])
            #expect(try await code(reply(configure(earlier, with: account))) == nil)
        }

        let provider = makeProvider()
        defer { provider.invalidate() }

        let restored = try await provider.awaitAccount()
        #expect(restored.username == account.username)
        #expect(restored.id == account.id)
        #expect(restored.serverUrl == account.serverUrl)
        #expect(restored.password == account.password)
        #expect(provider.dbManager != nil)
        #expect(provider.ignoredFiles?.isExcluded("file.ignored") == true)
        #expect(provider.ignoredFiles?.isExcluded("file.txt") == false)
    }

    @Test func aNewInstanceWithoutASessionWaitsForTheApp() async throws {
        let provider = makeProvider()
        defer { provider.invalidate() }

        #expect(throws: NSFileProviderError(.notAuthenticated)) {
            _ = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        }
        #expect(provider.ncAccount == nil)
        #expect(provider.ignoredFiles == nil)
        #expect(UserDefaults.standard.object(forKey: id) == nil)
        #expect(try await code(reply(configure(provider, with: account))) == nil)
        #expect(provider.ncAccount != nil)
    }

    @Test func aSessionWithoutPasswordIsNotRestored() throws {
        saveSession()
        LoginKeychainFixture.removeAll(service: id)
        let provider = makeProvider()
        defer { provider.invalidate() }

        #expect(throws: NSFileProviderError(.notAuthenticated)) {
            _ = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        }
        #expect(provider.ncAccount == nil)
    }

    @Test func requestsThatArriveDuringTheRestorationWaitForIt() async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }

        // An ignored file is refused without asking the server, but only once account and ignore list are there.
        let item = MockFileProviderItem(identifier: .init("item"), filename: "file.ignored", isUploaded: false)
        let (errors, reply) = AsyncStream<(any Error)?>.makeStream()
        _ = provider.createItem(basedOn: item, fields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in
            reply.yield(error)
        }

        let error = try #require(try await nextTestValue(from: errors))
        #expect((error as? NSFileProviderError)?.code == .excludedFromSync)
        #expect(throws: Never.self) { _ = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest()) }
    }

    @Test(arguments: [NSFileProviderError.Code.serverUnreachable, .notAuthenticated])
    func aRestoredSessionOutlivesAServerThatDoesNotAcceptIt(expected: NSFileProviderError.Code) async throws {
        saveSession()
        setServer(expected == .notAuthenticated ? .rejected : .unreachable)
        let provider = makeProvider()
        defer { provider.invalidate() }

        let enumerator = try provider.enumerator(for: .rootContainer, request: NSFileProviderRequest())
        let observer = MockEnumerationObserver(enumerator: enumerator)
        let error = await #expect(throws: (any Error).self) { try await observer.enumerateItems() }

        #expect((error as? NSFileProviderError)?.code == expected)
        #expect(provider.ncAccount?.password == account.password)
        #expect(makeStore(id).loadAccount()?.password == account.password)
    }

    @Test func aRemovalDuringTheRestorationWins() async throws {
        saveSession()
        let (reads, passwordIsRead) = AsyncStream<Void>.makeStream()
        let continueRestoration = DispatchSemaphore(value: 0)
        var calls = Keychain.Calls()
        calls.copyMatching = { query, item in
            let status = SecItemCopyMatching(query, item)
            passwordIsRead.yield()
            continueRestoration.wait()
            return status
        }
        let provider = makeProvider(keychainCalls: calls)
        defer { provider.invalidate() }
        try #require(try await nextTestValue(from: reads) != nil)
        let (removals, removed) = AsyncStream<Bool>.makeStream()

        DispatchQueue.global().async {
            provider.deletePassword { removed.yield($0) }
        }
        let removalStarted = try await eventually { provider.setupGeneration == 1 }
        continueRestoration.signal()

        #expect(removalStarted)
        #expect(try await nextTestValue(from: removals) == true)
        provider.waitForRestoration()
        #expect(provider.ncAccount == nil)
        #expect(LoginKeychainFixture.count(service: id) == 0)
        #expect(makeStore(id).hasAccount == false)
    }

    // MARK: - Telling the app

    @Test(arguments: [false, true])
    func anotherServerOrUserIsRefusedAndChangesNothing(otherServer: Bool) async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }
        let other = otherServer ? replacing(serverUrl: account.serverUrl + "/other") : replacing(id: "other-user")

        #expect(try await code(reply(configure(provider, with: other))) == .differentAccount)

        #expect(provider.ncAccount?.id == account.id)
        #expect(provider.ncAccount?.serverUrl == account.serverUrl)
        #expect(makeStore(id).loadAccount() == provider.ncAccount)
        #expect(LoginKeychainFixture.count(service: id) == 1)
        #expect(server.withLock { $0.authorizations.isEmpty }, "The password is not sent to a server the domain does not belong to.")
    }

    @Test func anotherUserIsRefusedAfterSigningOut() async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }
        provider.removeAccountConfig()

        #expect(try await code(reply(configure(provider, with: replacing(id: "other-user")))) == .differentAccount)
        #expect(try await code(reply(configure(provider, with: account))) == nil)
        #expect(provider.ncAccount?.id == account.id)
    }

    @Test func theSameAccountWithANewPasswordIsAccepted() async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }

        #expect(try await code(reply(configure(provider, with: replacing(password: "new-password")))) == nil)

        #expect(provider.ncAccount?.password == "new-password")
        #expect(makeStore(id).loadAccount()?.password == "new-password")
    }

    @Test func aNewPasswordDiscardsNoUploadThatCanBeRunning() async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        let database = try #require(provider.dbManager)
        #expect(database.recordPendingChunkUploadCleanup(uploadId: id))

        #expect(try await code(reply(configure(provider, with: replacing(password: "new-password")))) == nil)

        #expect(database.pendingChunkUploadCleanupIdentifiers() == [id])
    }

    @Test(arguments: [false, true])
    func anUnreachableServerAndARejectedPasswordGiveDifferentErrors(isRestored: Bool) async throws {
        if isRestored {
            saveSession()
        }
        let provider = makeProvider()
        defer { provider.invalidate() }
        provider.waitForRestoration()

        setServer(.unreachable)
        #expect(try await code(reply(configure(provider, with: account))) == .connection)
        setServer(.rejected)
        #expect(try await code(reply(configure(provider, with: account))) == .invalidCredentials)

        #expect((provider.ncAccount != nil) == isRestored)
    }

    @Test func setupContinuesAfterItReportedAnUnreachableServerOnce() async throws {
        let provider = makeProvider()
        defer { provider.invalidate() }
        setServer(.unreachable)
        let replies = configure(provider, with: account)
        #expect(try await code(reply(replies)) == .connection)

        setServer(.accepted)

        #expect(try await eventually { provider.ncAccount != nil && provider.dbManager != nil })
        await #expect(throws: URLError.self) { try await nextTestValue(from: replies, timeout: .milliseconds(300)) }
    }

    @Test func aNewPasswordSupersedesTheRetriesOfAnEarlierOne() async throws {
        let provider = makeProvider()
        defer { provider.invalidate() }
        let (delays, delay) = AsyncStream<Void>.makeStream()
        let (ends, end) = AsyncStream<Void>.makeStream()
        let waited = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let (handled, handle) = AsyncStream<Void>.makeStream()
        provider.didHandleRetry = { handle.yield() }
        provider.waitBeforeRetry = { nanoseconds in
            waited.withLock { $0.append(nanoseconds) }
            delay.yield()
            var iterator = ends.makeAsyncIterator()
            _ = await iterator.next()
        }
        setServer(.unreachable)
        #expect(try await code(reply(configure(provider, with: account))) == .connection)
        _ = try await nextTestValue(from: delays)
        setServer(.accepted)
        #expect(try await code(reply(configure(provider, with: replacing(password: "new-password")))) == nil)

        end.yield()
        _ = try await nextTestValue(from: handled)

        #expect(waited.withLock { $0 } == [AuthenticationTimeouts[0]])
        #expect(provider.ncAccount?.password == "new-password")
        #expect(server.withLock { $0.authorizations.count } == 2)
    }

    @Test(arguments: [false, true])
    func setupInterruptedByRemovalOrTeardownRepliesOnce(teardown: Bool) async throws {
        let provider = makeProvider()
        defer { provider.invalidate() }
        server.withLock { $0.heldRequests = [] }
        let replies = configure(provider, with: account)
        try #require(try await eventually { server.withLock { $0.heldRequests?.count == 1 } })

        if teardown {
            provider.invalidate()
        } else {
            provider.deletePassword(completionHandler: nil)
        }
        server.withLock { $0.heldRequests }?.forEach { $0() }

        #expect(try await code(reply(replies)) == .missingAccountInformation)
        await #expect(throws: URLError.self) { try await nextTestValue(from: replies, timeout: .milliseconds(300)) }
        #expect(provider.ncAccount == nil)
        #expect(LoginKeychainFixture.count(service: id) == 0)
    }

    @Test func aTornDownInstanceSetsUpAndDeletesNothing() async throws {
        saveSession()
        let provider = makeProvider()
        _ = try await provider.awaitAccount()

        provider.invalidate()

        #expect(try await code(reply(configure(provider, with: replacing(password: "new-password")))) == .missingAccountInformation)
        var deleted: Bool?
        provider.deletePassword { deleted = $0 }
        #expect(deleted == false)
        provider.removeAccountConfig()
        provider.setIgnoreList(["other"])
        #expect(makeStore(id).loadAccount()?.password == account.password)
        #expect(makeStore(id).config.ignoreList == ["*.ignored"])
        #expect(server.withLock { $0.authorizations.isEmpty })
    }

    /// Keychain calls that refuse to add an item while the returned state is `false`.
    private func failingKeychain() -> (Keychain.Calls, OSAllocatedUnfairLock<Bool>) {
        let accepts = OSAllocatedUnfairLock(initialState: false)
        var calls = Keychain.Calls()
        calls.add = { accepts.withLock { $0 } ? SecItemAdd($0, nil) : errSecInteractionNotAllowed }
        return (calls, accepts)
    }

    @Test func aPasswordThatCannotBeSavedIsReportedAndSavedLater() async throws {
        let (calls, accepts) = failingKeychain()
        let provider = makeProvider(keychainCalls: calls)
        defer { provider.invalidate() }

        #expect(try await code(reply(configure(provider, with: account))) == .credentialStorageUnavailable)
        #expect(provider.ncAccount?.password == account.password, "The account works until the extension restarts.")
        #expect(provider.dbManager != nil)
        #expect(try await code(reply(configure(provider, with: account))) == .credentialStorageUnavailable)

        accepts.withLock { $0 = true }

        #expect(try await code(reply(configure(provider, with: account))) == nil)
        #expect(makeStore(id).loadAccount()?.password == account.password)
    }

    @Test func aNewPasswordThatCannotBeSavedIsUsedAndReported() async throws {
        saveSession()
        let (calls, _) = failingKeychain()
        let provider = makeProvider(keychainCalls: calls)
        defer { provider.invalidate() }

        #expect(try await code(reply(configure(provider, with: replacing(password: "new-password")))) == .credentialStorageUnavailable)

        #expect(provider.ncAccount?.password == "new-password")
    }

    @Test(arguments: [false, true])
    func settingUpAnAccountDoesNotUseTheKeychainOnTheMainThread(isRepeated: Bool) async throws {
        let mainThreadCalls = OSAllocatedUnfairLock(initialState: 0)
        let accepts = OSAllocatedUnfairLock(initialState: !isRepeated)
        var calls = Keychain.Calls()
        calls.add = { attributes in
            if Thread.isMainThread {
                mainThreadCalls.withLock { $0 += 1 }
            }
            return accepts.withLock { $0 } ? SecItemAdd(attributes, nil) : errSecInteractionNotAllowed
        }
        let provider = makeProvider(keychainCalls: calls)
        defer { provider.invalidate() }

        _ = try await reply(configure(provider, with: account))
        if isRepeated {
            accepts.withLock { $0 = true }
            _ = try await reply(configure(provider, with: account))
        }

        #expect(LoginKeychainFixture.password(service: id, account: account.username) == account.password)
        #expect(mainThreadCalls.withLock { $0 } == 0)
    }

    @Test func anInstanceCanBeTornDownWhileItWaitsForTheKeychain() async throws {
        let isAdding = DispatchSemaphore(value: 0)
        let continueAdding = DispatchSemaphore(value: 0)
        var calls = Keychain.Calls()
        calls.add = { attributes in
            isAdding.signal()
            continueAdding.wait()
            return SecItemAdd(attributes, nil)
        }
        let provider = makeProvider(keychainCalls: calls)
        let replies = configure(provider, with: account)
        let (tornDown, tearDown) = AsyncStream<Void>.makeStream()
        DispatchQueue.global().async {
            isAdding.wait()
            provider.invalidate()
            tearDown.yield()
        }

        let finished = try? await nextTestValue(from: tornDown)
        continueAdding.signal()

        #expect(finished != nil, "Tearing down does not wait for the Keychain.")
        #expect(try await code(reply(replies)) == .missingAccountInformation)
        #expect(provider.ncAccount == nil)
    }

    @Test func setupOfAReleasedExtensionReplies() async throws {
        saveSession()
        let replies = configure(makeProvider(), with: account)

        #expect(try await reply(replies) != nil)
    }

    @Test func incompleteAccountInformationIsReported() async throws {
        let provider = makeProvider()
        defer { provider.invalidate() }

        #expect(try await code(reply(configure(provider, with: replacing(password: "")))) == .missingAccountInformation)
    }

    // MARK: - Deleting

    @Test func deletingThePasswordErasesOnlyWhatTheDomainSaved() async throws {
        saveSession()
        let otherAccount = Account(user: otherID, id: "other", serverUrl: "https://other.invalid", password: "other-password")
        let otherStore = makeStore(otherID)
        #expect(otherStore.save(otherAccount, passwordIsRequired: true))
        otherStore.config.ignoreList = ["other"]
        let logDirectory = directory.appendingPathComponent("Logs")
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: false)
        for name in ["log.txt", "log-2026-01-31.txt", "log-notes.txt", "catalog.txt"] {
            try Data("https://cloud.example".utf8).write(to: logDirectory.appendingPathComponent(name))
        }
        let httpCache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 0)
        let url = try #require(URL(string: account.serverUrl + "/thumbnail"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=3600"]))
        httpCache.storeCachedResponse(CachedURLResponse(response: response, data: Data("image".utf8)), for: URLRequest(url: url))
        let provider = makeProvider(logDirectory: logDirectory, httpCache: httpCache)
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        let database = try #require(provider.dbManager)
        var edit = DatabaseTestSuites.makeFile(ocId: "edited", fileName: "edited.txt", account: account.preservingAccountKey(from: provider.config))
        edit.status = Status.uploadError.rawValue
        edit.uploaded = false
        database.addItemMetadata(edit)

        var deleted: Bool?
        provider.deletePassword { deleted = $0 }

        #expect(deleted == true)
        #expect(LoginKeychainFixture.count(service: id) == 0)
        #expect(provider.ncAccount == nil)
        #expect(provider.ignoredFiles == nil)
        #expect(makeStore(id).loadAccount() == nil)
        #expect(makeStore(id).config.ignoreList == nil)
        #expect(try await eventually { httpCache.cachedResponse(for: URLRequest(url: url)) == nil })
        #expect(try FileManager.default.contentsOfDirectory(atPath: logDirectory.path).sorted() == ["catalog.txt", "log-notes.txt"])
        #expect(otherStore.loadAccount()?.password == otherAccount.password)
        #expect(otherStore.config.ignoreList == ["other"])
        #expect(database.uploads.workingSetPendingUploads()?.map(\.ocId) == [edit.ocId])

        let next = makeProvider()
        defer { next.invalidate() }
        #expect(next.ignoredFiles == nil)
        #expect(throws: NSFileProviderError(.notAuthenticated)) {
            _ = try next.enumerator(for: .workingSet, request: NSFileProviderRequest())
        }
    }

    /// Also when the engine had to forget a refused password before.
    @Test(arguments: [false, true])
    func deletingThePasswordErasesTheListOfFailures(isSignedOut: Bool) async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        let database = try #require(provider.dbManager)
        let failure = NSFileProviderError(.serverUnreachable)
        provider.failureLog.record(failure, of: .init(kind: .create, item: .init("new"), parent: .rootContainer, name: "private.txt"))
        #expect(try database.openFailures().totalCount == 1)
        if isSignedOut {
            provider.removeAccountConfig()
        }

        provider.deletePassword(completionHandler: nil)
        // The answer to a request which was still running.
        provider.failureLog.record(failure, of: .init(kind: .fetch, item: .init("late")))
        // A search for changes writes by itself.
        try database.record(.failed(.temporary), to: .init(kind: .enumerate, item: .init("late"), name: "private"), at: Date())
        database.recordScan(isFinished: false, failure: .temporary)
        #expect(try database.openFailures().totalCount == 0)
    }

    @Test func forgettingTheSessionKeepsTheListOfFailures() async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        let database = try #require(provider.dbManager)
        provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: .init(kind: .create, item: .init("new"), parent: .rootContainer, name: "private.txt"))

        #expect(try await forget(provider) == true)
        #expect(LoginKeychainFixture.count(service: id) == 0)
        #expect(provider.ncAccount == nil)
        #expect(try database.openFailures().totalCount == 1)
    }

    /// A rebuilt Finder folder has the same domain, and the app deleted the database of the old one.
    @Test func afterForgettingTheSessionANewDatabaseIsOpenedWithoutAFault() async throws {
        saveSession()
        do {
            let provider = makeProvider()
            defer { provider.invalidate() }
            _ = try await provider.awaitAccount()
            #expect(provider.dbManager != nil)
            #expect(try await forget(provider) == true)
        }
        try removeDatabase()

        let next = makeProvider()
        defer { next.invalidate() }
        #expect(try await code(reply(configure(next, with: account))) == nil)

        let fault = await withCheckedContinuation { continuation in
            next.getDatabaseFault { continuation.resume(returning: $0) }
        }
        #expect(fault == nil)
        #expect(next.dbManager != nil)
    }

    /// The setup had authenticated its account right before the removal.
    @Test func aSetupOvertakenByTheRemovalPublishesNoDatabase() async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        let database = try #require(provider.dbManager)
        let generation = provider.setupGeneration
        provider.deletePassword(completionHandler: nil)

        #expect(!provider.useDatabase(database, generation: generation))
        provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: .init(kind: .create, item: .init("late"), parent: .rootContainer, name: "private.txt"))
        #expect(try database.openFailures().totalCount == 0)
    }

    @Test func aListThatCannotBeDeletedIsReported() async throws {
        saveSession()
        let provider = makeProvider()
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        let database = try #require(provider.dbManager)
        provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: .init(kind: .create, item: .init("new"), parent: .rootContainer, name: "private.txt"))
        try await database.database.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON openFailure BEGIN SELECT RAISE(ABORT, 'refused'); END") }

        var deleted: Bool?
        provider.deletePassword { deleted = $0 }
        #expect(deleted == false)
        #expect(LoginKeychainFixture.count(service: id) == 0)

        try await database.database.writer.write { try $0.execute(sql: "DROP TRIGGER refuse") }
        provider.deletePassword { deleted = $0 }
        #expect(deleted == true)
        #expect(try database.openFailures().totalCount == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func afterDeletionTheDomainAcceptsOnlyItsFormerOwner(restarts: Bool, otherServer: Bool) async throws {
        saveSession()
        var provider = makeProvider()
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        provider.deletePassword(completionHandler: nil)
        // Deleting again must not forget the owner.
        provider.deletePassword(completionHandler: nil)
        if restarts {
            provider.invalidate()
            provider = makeProvider()
        }
        let settings = "\(UserDefaults.standard.dictionary(forKey: id) ?? [:])"
        for value in [account.id, account.username, account.serverUrl, host, account.password] {
            #expect(!settings.contains(value))
        }

        let other = otherServer ? replacing(serverUrl: account.serverUrl + "/other") : replacing(id: "other-user")
        #expect(try await code(reply(configure(provider, with: other))) == .differentAccount)
        #expect(server.withLock { $0.authorizations.isEmpty })
        #expect(LoginKeychainFixture.count(service: id) == 0)

        #expect(try await code(reply(configure(provider, with: account))) == nil)
        #expect(provider.ncAccount?.id == account.id)
    }

    @Test func theOwnerMarkerIgnoresHowTheServerIsWrittenAndDiffersPerDomain() throws {
        func marker(of store: SessionStore) throws -> Data {
            try #require(UserDefaults.standard.dictionary(forKey: store.keychain.service)?["ownerMarker"] as? Data)
        }
        let stores = [makeStore(id), makeStore(otherID)]
        for store in stores {
            #expect(store.save(replacing(serverUrl: "https://cloud.example/nextcloud"), passwordIsRequired: true))
            #expect(store.erase())
        }

        #expect(stores[0].accepts(replacing(serverUrl: "HTTPS://Cloud.Example:443/nextcloud/")))
        #expect(!stores[0].accepts(replacing(serverUrl: "https://cloud.example/Nextcloud")))
        #expect(!stores[0].accepts(replacing(serverUrl: "http://cloud.example/nextcloud")))
        #expect(!stores[0].accepts(replacing(serverUrl: "https://cloud.example:8443/nextcloud")))
        #expect(!stores[0].accepts(replacing(id: "Server-User", serverUrl: "https://cloud.example/nextcloud")))
        #expect(try marker(of: stores[0]) != marker(of: stores[1]))
    }

    @Test func logsInTheContainerAreDeleted() throws {
        let logDirectory = directory.appendingPathComponent("Documents/Logs")
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        try Data().write(to: logDirectory.appendingPathComponent("log.txt"))
        let store = SessionStore(
            config: makeStore(id).config,
            keychain: makeStore(id).keychain,
            logDirectory: SessionStore.containerLogDirectory(home: "/Users/me/Library/Containers/app.files/Data", logDirectory: logDirectory),
            httpCache: URLCache(memoryCapacity: 0, diskCapacity: 0)
        )

        #expect(store.erase())

        #expect(try FileManager.default.contentsOfDirectory(atPath: logDirectory.path).isEmpty)
    }

    @Test func logsOutsideAContainerAreNeverDeleted() {
        #expect(SessionStore.containerLogDirectory() == nil, "The test runner has no container, so this would be the user's Documents folder.")
    }

    // MARK: - Items offered again

    private func removeDatabase() throws {
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.lastPathComponent.contains(DatabaseSchema.fileExtension) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Another database than the last one of the domain: it went missing and the user chose "Rebuild".
    private func replaceDatabase() throws {
        try removeDatabase()
        _ = try FilesDatabaseManager.resolve(.rebuild, databaseDirectory: directory, fileProviderDomainIdentifier: .init(id), log: FileProviderLogMock())
    }

    /// The same through the extension which found it missing, without a restart.
    @Test func aMissingDatabaseIsRebuiltOnlyOnTheAnswerAndThenGetsAllItems() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try removeDatabase()
        let (requests, request) = AsyncStream<Void>.makeStream()
        let provider = makeProvider(itemImport: ItemImport(backingStore: Data("first".utf8), request: { request.yield() }, retryDelay: .milliseconds(1)))
        defer { provider.invalidate() }

        let fault = await withCheckedContinuation { continuation in
            provider.getDatabaseFault { continuation.resume(returning: $0) }
        }
        #expect(fault?.kind == .missing)
        #expect(provider.dbManager == nil)

        let losses = await withCheckedContinuation { continuation in
            provider.answerDatabaseFault(.missing, choice: .rebuild) { losses, _ in continuation.resume(returning: losses) }
        }
        #expect(losses != nil)
        #expect(try await nextTestValue(from: requests) != nil)
        _ = try await provider.awaitAccount()
        #expect(provider.dbManager?.remoteChanges == .replaced)
    }

    /// Ends the process as macOS does it, after `use`.
    private func run(backingStore: String, request: @escaping @Sendable () async throws -> Void = {}, use: (FileProviderExtension, FilesDatabaseManager) async throws -> Void) async throws {
        let provider = makeProvider(itemImport: ItemImport(backingStore: Data(backingStore.utf8), request: request, retryDelay: .milliseconds(1)))
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        try await use(provider, #require(provider.dbManager))
    }

    private func expectChanges(in database: FilesDatabaseManager, areRead: Bool, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let list = try database.openFailures()
        #expect(list.hasReadRemoteChanges == areRead, sourceLocation: sourceLocation)
    }

    private func expectImport(in database: FilesDatabaseManager, isAwaited: Bool, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let list = try database.openFailures()
        #expect(list.isAwaitingImport == isAwaited, sourceLocation: sourceLocation)
    }

    private func offerItemsAgain(by provider: FileProviderExtension) async throws {
        let error: (any Error)? = await withCheckedContinuation { done in provider.offerItemsAgain { done.resume(returning: $0) } }
        if let error { throw error }
    }

    private func finishImport(of provider: FileProviderExtension) async {
        await withCheckedContinuation { finished in provider.importDidFinish { finished.resume() } }
    }

    /// The extension can stop before macOS got the request, or while macOS offers the items.
    @Test func aReplacedDatabaseGetsAllItemsAgainOnce() async throws {
        saveSession()
        let (requests, request) = AsyncStream<Void>.makeStream()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let ask: @Sendable () async throws -> Void = {
            count.withLock { $0 += 1 }
            request.yield()
        }
        try await run(backingStore: "first", request: ask) { _, database in
            database.recordScan(isFinished: true, failure: nil)
            try expectChanges(in: database, areRead: true)
        }
        #expect(count.withLock { $0 } == 0, "The first database of a domain replaces none.")

        try replaceDatabase()
        // The process ends before macOS answers.
        try await run(backingStore: "first", request: {
            try await ask()
            try await Task.sleep(for: .seconds(3600))
        }) { _, _ in
            let asked: Void? = try await nextTestValue(from: requests)
            #expect(asked != nil)
        }
        try await run(backingStore: "first", request: ask) { provider, database in
            #expect(try await nextTestValue(from: requests) != nil)
            try await Task.sleep(for: .milliseconds(100))
            // The end of an earlier import.
            await finishImport(of: provider)
            database.recordScan(isFinished: true, failure: nil)
            try expectChanges(in: database, areRead: false)
        }
        // macOS accepted the request. A second one would make it drop what it knows again.
        try await run(backingStore: "first", request: ask) { _, _ in
            try await Task.sleep(for: .milliseconds(100))
        }
        for _ in 0 ..< 2 {
            try await run(backingStore: "second", request: ask) { _, database in
                database.recordScan(isFinished: true, failure: nil)
                try expectChanges(in: database, areRead: false)
            }
        }
        try await run(backingStore: "second", request: ask) { provider, database in
            await finishImport(of: provider)
            try expectChanges(in: database, areRead: false)
            database.recordScan(isFinished: true, failure: nil)
            try expectChanges(in: database, areRead: true)
        }
        try await run(backingStore: "second", request: ask) { _, database in
            try expectChanges(in: database, areRead: true)
        }
        #expect(count.withLock { $0 } == 2)
    }

    /// It can be the end of an earlier import, and nothing tells. Nothing is ended or released by it.
    @Test func theEndOfAnImportBeforeTheNewBackingStoreIsAnsweredAndEndsNothing() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        try await run(backingStore: "first") { provider, database in
            await finishImport(of: provider)
            try expectImport(in: database, isAwaited: true)
            // As another instance does.
            database.noteBackingStore(Data("second".utf8))
            try await Task.sleep(for: .milliseconds(50))
            try expectImport(in: database, isAwaited: true)
        }
    }

    /// The panel and the list each have a button, and macOS drops what it knows with every request.
    @Test func aSecondWishSendsNothingWhileTheFirstCanStillBeCarriedOut() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let (answers, answer) = AsyncStream<Void>.makeStream()
        let itemImport = ItemImport(backingStore: Data("second".utf8), request: {
            guard count.withLock({ $0 += 1; return $0 }) == 1 else { return }
            _ = try await nextTestValue(from: answers)
        }, retryDelay: .milliseconds(1), requests: ImportRequests())
        // With a new backing store the import runs, and nothing asks on its own.
        let provider = makeProvider(itemImport: itemImport)
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        let database = try #require(provider.dbManager)

        async let first: Void = offerItemsAgain(by: provider)
        let isSent = try await eventually { count.withLock { $0 } == 1 }
        #expect(isSent)
        try await offerItemsAgain(by: provider)
        answer.yield()
        try await first
        try await offerItemsAgain(by: provider)
        // The end of the earlier import does not count.
        await finishImport(of: provider)
        try await offerItemsAgain(by: provider)
        // macOS began to carry it out, which the same process must not interrupt.
        database.noteBackingStore(Data("third".utf8))
        try await offerItemsAgain(by: provider)
        #expect(count.withLock { $0 } == 1)

        await finishImport(of: provider)
        try expectImport(in: database, isAwaited: false)
        _ = try database.awaitImport()
        try await offerItemsAgain(by: provider)
        #expect(count.withLock { $0 } == 2)
    }

    /// The automatic request waits a while after a refusal, and the user does not have to.
    @Test func aWishRightAfterARefusedRequestIsSent() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let requests = ImportRequests()
        let provider = makeProvider(itemImport: ItemImport(backingStore: Data("first".utf8), request: {
            guard count.withLock({ $0 += 1; return $0 }) > 1 else { throw NSFileProviderError(.noSuchItem) }
        }, retryDelay: .seconds(3600), requests: requests))
        defer { provider.invalidate() }
        _ = try await provider.awaitAccount()
        let isRefused = try await eventually { count.withLock { $0 } == 1 }
        #expect(isRefused)
        let database = try #require(provider.dbManager)
        let isRecorded = try await eventually { !requests.isRunning(database.storeIdentity) }
        #expect(isRecorded)

        try await offerItemsAgain(by: provider)

        #expect(count.withLock { $0 } == 2)
    }

    /// macOS refuses while an earlier request is not carried out, and then the end of that import must still count.
    @Test func aRefusedWishLeavesThePendingImport() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        try await run(backingStore: "first") { _, _ in }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let ask: @Sendable () async throws -> Void = {
            count.withLock { $0 += 1 }
            throw NSFileProviderError(.noSuchItem)
        }
        try await run(backingStore: "second", request: ask) { provider, database in
            for expected in [1, 2] {
                await #expect(throws: (any Error).self) { try await offerItemsAgain(by: provider) }
                #expect(count.withLock { $0 } == expected, "After a refusal it can be asked again.")
            }
            #expect(database.remoteChanges == .importing)
            await finishImport(of: provider)
            try expectImport(in: database, isAwaited: false)
        }
    }

    /// The end of the pending import can arrive while the request runs.
    @Test(arguments: [true, false])
    func theEndOfAnImportDuringAWishCountsOnlyIfTheWishIsRefused(isRefused: Bool) async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        try await run(backingStore: "first") { _, _ in }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let (answers, answer) = AsyncStream<Void>.makeStream()
        try await run(backingStore: "second", request: {
            count.withLock { $0 += 1 }
            _ = try await nextTestValue(from: answers)
            if isRefused { throw NSFileProviderError(.noSuchItem) }
        }, use: { provider, database in
            let wish = Task { try? await offerItemsAgain(by: provider) }
            let isSent = try await eventually { count.withLock { $0 } == 1 }
            #expect(isSent)
            let answered = OSAllocatedUnfairLock(initialState: false)
            provider.importDidFinish { answered.withLock { $0 = true } }
            let isHeld = try await eventually { provider.itemImport.requests.questionsWhileRunning >= 2 }
            #expect(isHeld)
            #expect(!answered.withLock { $0 })

            answer.yield()
            _ = await wish.value

            let isAnswered = try await eventually { answered.withLock { $0 } }
            #expect(isAnswered)
            // Accepted, the end belongs to the import before the one asked for.
            try expectImport(in: database, isAwaited: !isRefused)
            database.noteBackingStore(Data("third".utf8))
            try expectImport(in: database, isAwaited: true)
        })
    }

    /// The request of the extension's own can find the items awaited only because of a wish, which is then refused.
    @Test func aWishRefusedBeforeTheOwnRequestIsClaimedLeavesNothingToAsk() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        try await run(backingStore: "first") { _, _ in }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let (answers, answer) = AsyncStream<Void>.makeStream()
        try await run(backingStore: "second", request: {
            guard count.withLock({ $0 += 1; return $0 }) == 1 else { return }
            _ = try await nextTestValue(from: answers)
            throw NSFileProviderError(.noSuchItem)
        }, use: { provider, database in
            let wish = Task { try? await offerItemsAgain(by: provider) }
            let isSent = try await eventually { count.withLock { $0 } == 1 }
            #expect(isSent)
            let isRefusedFirst = OSAllocatedUnfairLock(initialState: false)

            let own = provider.requestImportIfNeeded(beforeClaim: {
                answer.yield()
                _ = await wish.value
                isRefusedFirst.withLock { $0 = true }
            })
            await own?.value

            #expect(isRefusedFirst.withLock { $0 })
            #expect(count.withLock { $0 } == 1)
            await finishImport(of: provider)
            try expectImport(in: database, isAwaited: false)
        })
    }

    @Test func aWishForItemsWhoseImportJustEndedAsksNothing() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        try await run(backingStore: "first") { _, _ in }
        let count = OSAllocatedUnfairLock(initialState: 0)
        try await run(backingStore: "second", request: { count.withLock { $0 += 1 } }, use: { provider, database in
            let error: (any Error)? = await withCheckedContinuation { done in
                provider.offerItemsAgain(beforeClaim: { await self.finishImport(of: provider) }, completionHandler: { done.resume(returning: $0) })
            }

            #expect(error == nil)
            #expect(count.withLock { $0 } == 0)
            try expectImport(in: database, isAwaited: false)
        })
    }

    @Test func theOwnerHasMacOSAskedAgain() async throws {
        saveSession()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let ask: @Sendable () async throws -> Void = { count.withLock { $0 += 1 } }
        try await run(backingStore: "first", request: ask) { provider, _ in
            try await offerItemsAgain(by: provider)
        }
        #expect(count.withLock { $0 } == 0, "Nothing is awaited.")

        try replaceDatabase()
        try await run(backingStore: "first", request: ask) { _, _ in
            let isAsked = try await eventually { count.withLock { $0 } == 1 }
            #expect(isAsked)
        }
        // Left like this, nothing else asks: the request was accepted, or an import began which never ends.
        for (backingStore, expected) in [("first", 2), ("second", 3)] {
            try await run(backingStore: backingStore, request: ask) { provider, database in
                try await offerItemsAgain(by: provider)
                #expect(count.withLock { $0 } == expected)
                try expectImport(in: database, isAwaited: true)
            }
        }
        try await run(backingStore: "third", request: ask) { provider, database in
            await finishImport(of: provider)
            try expectImport(in: database, isAwaited: false)
        }
        #expect(count.withLock { $0 } == 3)
    }

    @Test func anotherInstanceAsksAfterAFailedRequest() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let requests = ImportRequests()
        let failing = makeProvider(itemImport: ItemImport(backingStore: Data("first".utf8), request: {
            count.withLock { $0 += 1 }
            throw NSFileProviderError(.noSuchItem)
        }, retryDelay: .milliseconds(1), requests: requests))
        _ = try await failing.awaitAccount()
        let hasFailed = try await eventually { count.withLock { $0 } > 0 }
        #expect(hasFailed)
        failing.invalidate()

        let succeeded = OSAllocatedUnfairLock(initialState: false)
        let second = makeProvider(itemImport: ItemImport(backingStore: Data("first".utf8), request: {
            succeeded.withLock { $0 = true }
        }, retryDelay: .milliseconds(1), requests: requests))
        defer { second.invalidate() }
        _ = try await second.awaitAccount()

        let hasSucceeded = try await eventually { succeeded.withLock { $0 } }
        #expect(hasSucceeded)
    }

    @Test func theLogSaysBothBackingStoresShortened() {
        let text = FilesDatabaseManager.comparison(of: Data([0xE9, 0x2F, 0x00, 0x01, 0x02]), with: Data([0xB9, 0x83]), state: .importing)
        #expect(text == "Backing store recorded e92f0001, current b983, items importing.")
    }

    @Test func aRefusedRequestToOfferTheItemsIsRepeated() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        let (requests, request) = AsyncStream<Void>.makeStream()
        let count = OSAllocatedUnfairLock(initialState: 0)

        try await run(backingStore: "first", request: {
            guard count.withLock({ $0 += 1; return $0 }) == 3 else { throw NSFileProviderError(.noSuchItem) }
            request.yield()
        }, use: { _, _ in
            let request: Void? = try await nextTestValue(from: requests)
            #expect(request != nil)
        })
    }

    /// macOS starts another instance while it still drops what it knew, which has the old backing store. A second request would drop it again.
    @Test func instancesOfOneProcessAskOnceForTheSameDatabase() async throws {
        saveSession()
        try await run(backingStore: "first") { _, _ in }
        try replaceDatabase()
        let (requests, request) = AsyncStream<Void>.makeStream()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let itemImport = ItemImport(backingStore: Data("first".utf8), request: {
            count.withLock { $0 += 1 }
            request.yield()
        }, retryDelay: .milliseconds(1), requests: ImportRequests())

        let first = makeProvider(itemImport: itemImport)
        defer { first.invalidate() }
        _ = try await first.awaitAccount()
        #expect(try await nextTestValue(from: requests) != nil)

        let second = makeProvider(itemImport: itemImport)
        defer { second.invalidate() }
        _ = try await second.awaitAccount()
        // An instance also sets up its account again.
        first.resumeRequestsAfterAccountSetup()
        try await Task.sleep(for: .milliseconds(100))

        #expect(count.withLock { $0 } == 1)
    }

    @Test func theListSaysUntilTheEndOfTheImportThatMacOSHasNotFinished() async throws {
        saveSession()
        try await run(backingStore: "first") { _, database in
            try expectImport(in: database, isAwaited: false)
        }
        try replaceDatabase()
        try await run(backingStore: "first") { _, database in
            try expectImport(in: database, isAwaited: true)
        }
        try await run(backingStore: "second") { provider, database in
            try expectImport(in: database, isAwaited: true)
            await finishImport(of: provider)
            try expectImport(in: database, isAwaited: false)
        }
    }

    @Test func aFailureOfAnItemInTheTrashHasTheNameMacOSShows() async throws {
        saveSession()
        try await run(backingStore: "first") { provider, database in
            // With the account of this database, or the row does not count as in its trash.
            var trashed = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "Gone.d1798741929", account: database.account)
            trashed.serverUrl = database.account.trashUrl
            trashed.trashbinFileName = "Gone"
            database.addItemMetadata(trashed)
            provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: .init(kind: .fetch, item: .init("gone")))
            let names = try database.openFailures().failures.map(\.name)
            #expect(names == ["Gone"])
        }
    }

    /// For example the download of an item whose deletion macOS never confirmed.
    @Test func failuresFromBeforeTheItemsWereOfferedAgainAreForgotten() async throws {
        saveSession()
        try await run(backingStore: "first") { provider, database in
            var gone = DatabaseTestSuites.makeFile(ocId: "gone", fileName: "gone.txt")
            gone.deleted = true
            database.addItemMetadata(gone)
            provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: .init(kind: .fetch, item: .init("gone")))
        }
        try await run(backingStore: "first") { _, database in
            let list = try database.openFailures()
            #expect(list.totalCount == 1)
        }

        try await run(backingStore: "second") { _, database in
            let list = try database.openFailures()
            #expect(list.totalCount == 0)
        }
    }
}
