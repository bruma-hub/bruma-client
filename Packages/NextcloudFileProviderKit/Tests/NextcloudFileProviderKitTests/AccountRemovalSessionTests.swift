//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import FileProvider
import Foundation
@testable import NextcloudKit
@testable import NextcloudFileProviderKit
import XCTest

final class AccountRemovalSessionTests: XCTestCase {
    private let id = UUID().uuidString.lowercased()
    private lazy var host = id + ".invalid"
    private lazy var account = Account(user: "first", id: "first", serverUrl: "https://" + host, password: "password")
    private lazy var neighbour = Account(user: "second", id: "second", serverUrl: "https://" + host, password: "password")
    private lazy var directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
    private let kit = NextcloudKit()

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDown() {
        for account in [account, neighbour] {
            jar(of: account).cookies?.forEach(jar(of: account).deleteCookie)
        }
        MockHTTPURLProtocol.removeHandlers(forHost: host)
        LoginKeychainFixture.removeAll(service: id)
        UserDefaults.standard.removeObject(forKey: id)
        try? FileManager.default.removeItem(at: directory)
    }

    func testRemovingTheAccountDropsItsSessionAndCookiesOnly() async throws {
        try await assertDropsTheSession { $0.removeAccountConfig() }
    }

    func testDeletingThePasswordDropsItsSessionAndCookiesOnly() async throws {
        try await assertDropsTheSession { _ = $0.removeAccount(erasingSession: true) }
    }

    func testForgettingTheSessionDropsItAndItsCookiesOnly() async throws {
        try await assertDropsTheSession { provider in
            _ = await withCheckedContinuation { continuation in provider.forgetSession { continuation.resume(returning: $0) } }
        }
    }

    func testRemovalAlsoDeletesTheCookiesAnEarlierProcessLeft() throws {
        let provider = makeProvider()
        provider.config.saveAccount(account)
        setCookie(for: account)

        provider.removeAccount(erasingSession: true)

        XCTAssertEqual(jar(of: account).cookies ?? [], [])
    }

    func testCookiesFromBeforeASignInAreNotSentAfterIt() {
        setCookie(for: account)
        kit.appendSession(account: account, userAgent: "test")
        XCTAssertEqual(jar(of: account).cookies ?? [], [], "left by an earlier process")

        setCookie(for: account)
        kit.appendSession(account: account, userAgent: "test")
        XCTAssertEqual(jar(of: account).cookies?.count, 1, "the same login keeps its cookies")

        kit.appendSession(account: Account(user: account.username, id: account.id, serverUrl: account.serverUrl, password: "new"), userAgent: "test")
        XCTAssertEqual(jar(of: account).cookies ?? [], [], "another password")
    }

    func testCookiesStoredByARequestStillEndingAreGoneWithTheAnswer() async {
        kit.appendSession(account: account, userAgent: "test")
        let provider = makeProvider()
        provider.ncAccount = account
        XCTAssertTrue(provider.runningRequests.begin())

        let answered = expectation(description: "answered")
        provider.forgetSession { _ in answered.fulfill() }
        setCookie(for: account)
        provider.runningRequests.end()
        await fulfillment(of: [answered], timeout: 10)

        XCTAssertEqual(jar(of: account).cookies ?? [], [])
    }

    func testRemovingTheAccountEndsARequestUnderWayAndSendsNoMore() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        let session = Alamofire.Session(configuration: configuration)
        defer { session.cancelAllRequests() }
        kit.nkCommonInstance.nksessions.append(NKSession(
            nkCommonInstance: kit.nkCommonInstance, urlBase: account.serverUrl, user: account.username, userId: account.id, password: account.password,
            account: account.ncKitAccount, userAgent: "FileProvider-test", groupIdentifier: "", httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1, httpMaximumConnectionsPerHostInUpload: 1, sessionDataOverride: session
        ))
        // A server which never answers.
        let asked = expectation(description: "asked once")
        MockHTTPURLProtocol.setHandlers(forHost: host, start: { _ in asked.fulfill() }, stop: { _ in })
        let provider = makeProvider()
        provider.ncAccount = account
        let remote = provider.remote
        let account = account
        let destination = directory.appendingPathComponent("file").path
        @Sendable func download() async -> NKError {
            await remote.downloadAsync(
                serverUrlFileName: account.serverUrl + "/file", fileNameLocalPath: destination, account: account.ncKitAccount, options: NKRequestOptions(),
                requestHandler: { _ in }, taskHandler: { _ in }, progressHandler: { _ in }
            ).nkError
        }
        let ended = expectation(description: "ended")
        Task {
            let cutOff = await download()
            XCTAssertTrue(cutOff.isRefusedLogin && cutOff.isAmbiguousCreateResponse, "waits for the sign-in, and may have arrived")
            ended.fulfill()
        }
        await fulfillment(of: [asked], timeout: 10)

        provider.removeAccountConfig()
        await fulfillment(of: [ended], timeout: 10)
        let refused = await download()
        XCTAssertTrue(refused.isRefusedLogin && !refused.isAmbiguousCreateResponse, "waits for the sign-in, and was never sent")
    }

    private func assertDropsTheSession(_ remove: (FileProviderExtension) async -> Void) async throws {
        kit.appendSession(account: account, userAgent: "test")
        kit.appendSession(account: neighbour, userAgent: "test")
        setCookie(for: account)
        setCookie(for: neighbour)
        weak var session = kit.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount)?.sessionData
        weak var uncached = kit.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount)?.sessionDataNoCache
        let provider = makeProvider()
        provider.ncAccount = account

        await remove(provider)

        XCTAssertNil(kit.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount))
        XCTAssertEqual(jar(of: account).cookies ?? [], [])
        XCTAssertNotNil(kit.nkCommonInstance.nksessions.session(forAccount: neighbour.ncKitAccount))
        XCTAssertEqual(jar(of: neighbour).cookies?.count, 1)
        // Alamofire invalidates its URL session when the last holder lets go.
        for _ in 0 ..< 100 where session != nil || uncached != nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(session)
        XCTAssertNil(uncached)
    }

    private func makeProvider() -> FileProviderExtension {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(id), displayName: LoginKeychainFixture.label)
        return FileProviderExtension(domain: domain, ncKit: kit, databaseDirectory: directory)
    }

    /// The jar NextcloudKit gives the sessions of a login.
    private func jar(of account: Account) -> HTTPCookieStorage {
        HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: account.username + "@" + account.serverUrl)
    }

    private func setCookie(for account: Account) {
        jar(of: account).setCookie(HTTPCookie(properties: [
            .name: "kept", .value: "value", .domain: host, .path: "/", .expires: Date().addingTimeInterval(3600)
        ])!)
        XCTAssertEqual(jar(of: account).cookies?.count, 1)
    }
}
