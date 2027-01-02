//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
@testable import NextcloudKit
@testable import NextcloudFileProviderKit
import os
import TestInterface
import XCTest

/// What the requests to the server ask for.
final class ServerRequestTests: XCTestCase, @unchecked Sendable {
    private static var read: [NKProperties] { [
        .getlastmodified, .getetag, .getcontenttype, .resourcetype, .quotaavailablebytes, .getcontentlength, .permissions, .id, .fileid, .size,
        .sharetypes, .ownerid, .ownerdisplayname, .checksums, .creationtime, .uploadtime, .isencrypted, .haspreview, .mounttype,
        .lock, .lockowner, .lockownereditor, .lockownerdisplayname, .lockownertype, .locktime, .locktimeout
    ] }

    private let host = UUID().uuidString.lowercased() + ".invalid"
    private lazy var account = Account(user: "user", id: "user", serverUrl: "https://" + host, password: "password")
    private let bodies = OSAllocatedUnfairLock(initialState: [String]())
    private let kit = NextcloudKit()
    private lazy var remote = RateLimitedRemote(kit)

    override func setUp() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        kit.nkCommonInstance.nksessions.append(NKSession(
            nkCommonInstance: kit.nkCommonInstance, urlBase: account.serverUrl, user: account.username, userId: account.id, password: account.password,
            account: account.ncKitAccount, userAgent: "FileProvider-test", groupIdentifier: "", httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1, httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: Alamofire.Session(configuration: configuration)
        ))
        let root = "<d:multistatus xmlns:d=\"DAV:\"><d:response><d:href>/remote.php/dav/files/user/</d:href><d:propstat>"
            + "<d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"
        MockHTTPURLProtocol.setHandlers(forHost: host, start: { [bodies] mock in
            let body = Self.body(of: mock.request)
            bodies.withLock { $0.append(body) }
            mock.respond(status: 207, headers: ["Content-Type": "application/xml"], body: Data(root.utf8))
        }, stop: { _ in })
    }

    override func tearDown() {
        MockHTTPURLProtocol.removeHandlers(forHost: host)
    }

    func testAListingAsksForThePropertiesWhichAreReadAndNoOthers() async {
        _ = await list(options: .init())
        assertAsked(Self.read)
    }

    func testAPageOfAListingAsksForTheSame() async {
        _ = await list(options: .init(page: nil, count: 10))
        assertAsked(Self.read)
    }

    func testASearchAsksForTheSame() async {
        _ = await remote.getFileFromFileIdAsync(fileId: "1", link: nil, account: account.ncKitAccount, options: .init(), taskHandler: { _ in })
        assertAsked(Self.read)
    }

    func testAListingForIdentifiersAsksForThemOnly() async {
        _ = await Enumerator.listedIdentifiers(at: account.davFilesUrl, depth: .target, account: account, remoteInterface: remote)
        assertAsked([.id, .resourcetype])
    }

    func testTheCheckOfALoginAsksOnlyForTheKindOfTheFolder() async {
        let result = await kit.tryAuthenticationAttempt(account: account, sessionKey: account.ncKitAccount)
        XCTAssertEqual(result, .success)
        assertAsked([.resourcetype])
    }

    func testWhatIsNoLongerAskedForIsNoChangeOfAStoredItem() {
        var stored = SendableItemMetadata(ocId: "id", fileName: "file", account: account)
        let listed = stored
        stored.favorite = true
        stored.note = "note"
        stored.sharePermissionsCollaborationServices = 31

        XCTAssertTrue(stored.isInSameDatabaseStoreableRemoteState(listed))
    }

    private func list(options: NKRequestOptions) async -> NKError {
        await remote.enumerate(
            remotePath: account.davFilesUrl, depth: .targetAndDirectChildren, showHiddenFiles: true, includeHiddenFiles: [],
            requestBody: nil, account: account, options: options, taskHandler: { _ in }
        ).error
    }

    private func assertAsked(_ properties: [NKProperties], line: UInt = #line) {
        let sent = bodies.withLock { $0 }
        XCTAssertEqual(sent.count, 1, line: line)
        let asked = NKProperties.allCases.filter { sent.first?.contains($0.rawValue) == true }
        XCTAssertEqual(Set(asked.map(\.rawValue)), Set(properties.map(\.rawValue)), line: line)
    }

    private static func body(of request: URLRequest) -> String {
        if let body = request.httpBody { return String(decoding: body, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(buffer, count: count)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
