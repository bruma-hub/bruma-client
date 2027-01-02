//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import FileProvider
import Foundation
@testable import NextcloudKit
import os
@testable import NextcloudFileProviderKit
import XCTest

final class ForgetSessionTests: XCTestCase {
    func testAnswersOnlyOnceADownloadUnderWayHasEnded() async throws {
        let id = UUID().uuidString.lowercased()
        let host = id + ".invalid"
        let account = Account(user: id, id: id, serverUrl: "https://" + host, password: "password")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        let session = Alamofire.Session(configuration: configuration)
        let kit = NextcloudKit()
        kit.nkCommonInstance.nksessions.append(NKSession(
            nkCommonInstance: kit.nkCommonInstance, urlBase: account.serverUrl, user: account.username, userId: account.id, password: account.password,
            account: account.ncKitAccount, userAgent: "FileProvider-test", groupIdentifier: "", httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1, httpMaximumConnectionsPerHostInUpload: 1, sessionDataOverride: session
        ))

        // A server which never answers.
        let asked = expectation(description: "asked")
        MockHTTPURLProtocol.setHandlers(forHost: host, start: { _ in asked.fulfill() }, stop: { _ in })
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(id), displayName: LoginKeychainFixture.label)
        let provider = FileProviderExtension(domain: domain, ncKit: kit, databaseDirectory: directory)
        provider.ncAccount = account
        defer {
            session.cancelAllRequests()
            MockHTTPURLProtocol.removeHandlers(forHost: host)
            LoginKeychainFixture.removeAll(service: id)
            UserDefaults.standard.removeObject(forKey: id)
            try? FileManager.default.removeItem(at: directory)
        }

        let ended = expectation(description: "ended")
        let remote = provider.remote
        let destination = directory.appendingPathComponent("file").path
        Task {
            _ = await remote.downloadAsync(
                serverUrlFileName: account.serverUrl + "/file", fileNameLocalPath: destination, account: account.ncKitAccount, options: NKRequestOptions(),
                requestHandler: { _ in }, taskHandler: { _ in }, progressHandler: { _ in }
            )
            ended.fulfill()
        }
        await fulfillment(of: [asked], timeout: 10)

        _ = await withCheckedContinuation { continuation in provider.forgetSession { continuation.resume(returning: $0) } }

        await fulfillment(of: [ended], timeout: 5)
    }
}

final class RunningRequestsTests: XCTestCase {
    func testEndsOnlyAfterEveryRequestAndTakesNoneWhileClosed() async {
        let requests = RunningRequests()
        XCTAssertTrue(requests.begin())
        requests.close()
        XCTAssertFalse(requests.begin())

        let ended = expectation(description: "ended")
        let hasAnswered = OSAllocatedUnfairLock(initialState: false)
        requests.whenEnded {
            hasAnswered.withLock { $0 = true }
            ended.fulfill()
        }
        XCTAssertFalse(hasAnswered.withLock { $0 })
        requests.end()
        await fulfillment(of: [ended], timeout: 5)

        requests.open()
        XCTAssertTrue(requests.begin())
        requests.end()
    }
}
