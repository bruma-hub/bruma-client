//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import NextcloudShareWire
import os
import Testing
@testable import TestInterface

private let marker = "marker-4417 &+=ß"

private let listedLink = """
{"id":"7","share_type":3,"uid_owner":"user","permissions":17,"expiration":"2027-02-01 00:00:00",
"password":"hash-of-it","share_with":"hash-of-it","share_with_displayname":"(Shared link)","url":"https://example.invalid/s/abc"}
"""

private let listedByAnother = """
{"id":8,"share_type":0,"uid_owner":"ana","permissions":19,"expiration":null,"share_with":"bo","share_with_displayname":"Bo"}
"""

private func ocs(_ data: String, status: Int = 200, message: String = "OK") -> Data {
    Data(#"{"ocs":{"meta":{"status":"\#(status == 200 ? "ok" : "failure")","statuscode":\#(status),"message":"\#(message)"},"data":\#(data)}}"#.utf8)
}

/// The capabilities of a server which allows sharing, with passwords and expiry enforced.
private let sharingServer: DAVServerMock.Reply = {
    let sharing = #"{"api_enabled":true,"default_permissions":31,"public":{"enabled":true,"password":{"enforced":true},"expire_date":{"enabled":true,"enforced":true,"days":7}},"sharee":{"minSearchStringLength":2}}"#
    let body = #"{"ocs":{"meta":{"status":"ok","statuscode":200,"message":"OK"},"data":{"version":{"major":32,"minor":0,"micro":0},"capabilities":{"files_sharing":\#(sharing)}}}}"#
    return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
}()

private actor RecordingLog: FileProviderLogging {
    let debugLoggingEnabled = true
    let performanceLoggingEnabled = true
    private(set) var entries: [String] = []

    func write(category _: String, level _: OSLogType, message: String, details: [FileProviderLogDetailKey: (any Sendable)?], file _: StaticString, function _: StaticString, line _: UInt) {
        entries.append("\(message) \(details)")
    }
}

///
/// What the engine sends for shares, and what it makes of the answers.
///
@Suite("Share requests", .timeLimit(.minutes(10)))
struct ShareRequestTests {
    private let account = DatabaseTestSuites.account

    private func requests(
        _ remote: MockRemoteInterface, log: any FileProviderLogging = FileProviderLogMock()
    ) -> ShareRequests {
        ShareRequests(remote: remote, account: account, log: log)
    }

    private func answering(_ body: Data, status: Int = 200) -> MockRemoteInterface {
        let remote = MockRemoteInterface(account: account)
        remote.ocsHandler = { _ in OCSResponse(status: status, body: body) }
        return remote
    }

    private func form(_ request: OCSRequest?) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (request?.form ?? []).map { ($0.name, $0.value ?? "") })
    }

    @Test func aNewLinkCarriesWhatWasChosen() async throws {
        let remote = answering(ocs(listedLink))
        let log = RecordingLog()
        let draft = ShareDraft(kind: .link, allowsEditing: false, password: Secret(marker), expiry: "2027-02-01")

        let share = try await requests(remote, log: log).create(draft, of: "/Report.txt", permissions: 1)

        let request = try #require(remote.sentOCSRequests.first)
        #expect(request.method == "POST")
        #expect(request.path == "ocs/v2.php/apps/files_sharing/api/v1/shares")
        #expect(form(request) == ["path": "/Report.txt", "shareType": "3", "permissions": "1", "password": marker, "expireDate": "2027-02-01"])
        #expect(!request.query.contains { $0.value?.contains(marker) == true })
        #expect(share.id == "7")
        #expect(share.hasPassword)
        let entries = await log.entries
        #expect(!entries.contains { $0.contains(marker) })
    }

    @Test func aShareWithAPersonNamesThePerson() async throws {
        let remote = answering(ocs(listedByAnother))

        _ = try await requests(remote).create(ShareDraft(kind: .user, recipient: "bo", allowsEditing: true), of: "/a", permissions: 19)

        #expect(form(remote.sentOCSRequests.first) == ["path": "/a", "shareType": "0", "shareWith": "bo", "permissions": "19"])
    }

    @Test func anUpdateSendsOnlyWhatChanged() async throws {
        let remote = answering(ocs("[]"))
        let requests = requests(remote)

        try await requests.update("7", permissions: 1, password: .keep, expiry: .keep)
        try await requests.update("7", permissions: nil, password: .remove, expiry: .remove)
        try await requests.update("7", permissions: nil, password: .set(Secret(marker)), expiry: .set("2027-03-01"))

        #expect(remote.sentOCSRequests.map(\.method) == ["PUT", "PUT", "PUT"])
        #expect(remote.sentOCSRequests.map(\.path) == Array(repeating: "ocs/v2.php/apps/files_sharing/api/v1/shares/7", count: 3))
        #expect(remote.sentOCSRequests.map(form) == [
            ["permissions": "1"], ["password": "", "expireDate": ""], ["password": marker, "expireDate": "2027-03-01"]
        ])
    }

    @Test func theListHasNoPasswordAndNoRecipientOfALink() async throws {
        let remote = answering(ocs("[\(listedLink),\(listedByAnother)]"))

        let shares = try await requests(remote).shares(of: "/Report.txt").managed

        #expect(remote.sentOCSRequests.first?.query.contains(URLQueryItem(name: "path", value: "/Report.txt")) == true)
        #expect(remote.sentOCSRequests.first?.query.contains(URLQueryItem(name: "reshares", value: "true")) == true)
        #expect(shares.map(\.summary) == [
            ShareSummary(id: "7", kind: .link, recipientName: "", canEdit: false, hasPassword: true, expiry: "2027-02-01", link: "https://example.invalid/s/abc", isMine: false),
            ShareSummary(id: "8", kind: .user, recipientName: "Bo", canEdit: true, hasPassword: false, expiry: nil, link: nil, isMine: false)
        ])
        let sent = try String(decoding: JSONEncoder().encode(shares.map(\.summary)), as: UTF8.self)
        #expect(!sent.contains("hash-of-it"))
    }

    @Test func sharesOfOtherKindsAreCounted() async throws {
        let others = [4, 6, 7, 10, 99].map { #"{"id":"\#($0)","share_type":\#($0),"uid_owner":"user","permissions":1,"share_with":"someone@example.com"}"# }
        let remote = answering(ocs("[\((others + [listedLink]).joined(separator: ","))]"))

        let listed = try await requests(remote).shares(of: "/Report.txt")

        #expect(listed.managed.map(\.summary.id) == ["7"])
        #expect(listed.others == 5)
    }

    @Test func aListWhichIsNoneIsNoEmptyList() async throws {
        let remote = answering(ocs("{}"))

        await #expect(throws: NSError.self) { try await requests(remote).shares(of: "/Report.txt") }
    }

    @Test func peopleAndGroupsAreFoundOnce() async throws {
        let person = #"{"label":"Bo","value":{"shareType":0,"shareWith":"bo"}}"#
        let group = #"{"label":"Site","value":{"shareType":1,"shareWith":"site"}}"#
        let remote = answering(ocs(#"{"exact":{"users":[\#(person)],"groups":[]},"users":[\#(person)],"groups":[\#(group)]}"#))

        let found = try await requests(remote).sharees(matching: "s", isFolder: true)

        #expect(found == [Sharee(kind: .user, id: "bo", name: "Bo"), Sharee(kind: .group, id: "site", name: "Site")])
        #expect(remote.sentOCSRequests.first?.query.contains(URLQueryItem(name: "itemType", value: "folder")) == true)
    }

    @Test func aRefusalShowsTheMessageOfTheServer() async throws {
        let remote = answering(ocs("[]", status: 403, message: "Password needs to be longer"), status: 403)

        let error = await #expect(throws: NSError.self) {
            try await requests(remote).update("7", permissions: nil, password: .set(Secret("a")), expiry: .keep)
        }

        #expect(error?.localizedDescription == "Password needs to be longer")
    }

    @Test(arguments: [nil, 429, 302])
    func anAnswerWithoutAMessageSaysThatTheServerWasNotReached(status: Int?) async throws {
        let remote = MockRemoteInterface(account: account)
        remote.ocsHandler = { _ in OCSResponse(status: status) }

        let error = await #expect(throws: NSError.self) { try await requests(remote).delete("7") }

        #expect(error?.localizedDescription == "Bruma could not reach your server.")
        #expect(error?.domain != NSFileProviderErrorDomain)
    }

    @Test func aPasswordTheServerRepeatsStaysOutOfTheErrorAndTheLog() async throws {
        let log = RecordingLog()
        let remote = answering(ocs("[]", status: 400, message: "Bad password marker-4417"), status: 400)
        let draft = ShareDraft(kind: .link, allowsEditing: false, password: Secret("marker-4417"))

        let error = await #expect(throws: NSError.self) { try await requests(remote, log: log).create(draft, of: "/Secret name.txt", permissions: 1) }

        #expect(error?.localizedDescription == "Your server refused the request. Check that you are allowed to do this on the server, then try again.")
        let deadline = ContinuousClock.now + asyncTestTimeout
        while await log.entries.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let entries = await log.entries
        #expect(!entries.isEmpty)
        #expect(!entries.contains { $0.contains("marker-4417") || $0.contains("Secret name") })
    }

    @Test func aShortPasswordTheServerRepeatsStaysOutOfTheError() async throws {
        let remote = answering(ocs("[]", status: 400, message: "Password 'k7+x' is too short"), status: 400)

        let error = await #expect(throws: NSError.self) {
            try await requests(remote).update("7", permissions: nil, password: .set(Secret("k7+x")), expiry: .keep)
        }

        #expect(error?.localizedDescription == "Your server refused the request. Check that you are allowed to do this on the server, then try again.")
    }

    // MARK: - On the wire

    @Test func aRequestCarriesTheCredentialsAndHidesThePasswordFromTheAddress() async throws {
        let server = DAVServerMock()
        defer { server.stop() }
        let received = OSAllocatedUnfairLock(uncheckedState: [URLRequest]())
        let host = try #require(URL(string: server.account.serverUrl)?.host)
        MockHTTPURLProtocol.setHandlers(forHost: host, start: { http in
            var request = http.request
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var body = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                    body.append(contentsOf: buffer.prefix(count))
                }
                request.httpBody = body
            }
            let sent = request
            received.withLockUnchecked { $0.append(sent) }
            http.respond(status: 429, headers: ["Retry-After": "30"])
        }, stop: { _ in })

        let response = await server.kit.sendOCS(
            OCSRequest(method: "POST", path: "ocs/v2.php/shares", query: [.init(name: "search", value: "a+b & c")], form: [.init(name: "password", value: marker)]),
            account: server.account
        )

        #expect(response.status == 429)
        #expect(response.retryAfter == "30")
        let request = try #require(received.withLockUnchecked { $0.first })
        #expect(request.url?.absoluteString == server.account.serverUrl + "/ocs/v2.php/shares?search=a%2Bb%20%26%20c")
        #expect(request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("login:test".utf8).base64EncodedString())
        #expect(request.httpBody.map { String(decoding: $0, as: UTF8.self) } == "password=marker-4417%20%26%2B%3D%C3%9F")
    }

    @Test func aRedirectedRequestIsNotSentOn() async throws {
        let server = DAVServerMock()
        let elsewhere = "\(UUID().uuidString.lowercased()).invalid"
        defer {
            server.stop()
            MockHTTPURLProtocol.removeHandlers(forHost: elsewhere)
        }
        let followed = OSAllocatedUnfairLock(initialState: 0)
        MockHTTPURLProtocol.setHandlers(forHost: elsewhere, start: { http in
            followed.withLock { $0 += 1 }
            http.respond(status: 200)
        }, stop: { _ in })
        let target = try #require(URL(string: "https://\(elsewhere)/ocs"))
        let host = try #require(URL(string: server.account.serverUrl)?.host)
        MockHTTPURLProtocol.setHandlers(forHost: host, start: { http in
            guard let url = http.request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])
            else { return }

            var next = http.request
            next.url = target
            http.client?.urlProtocol(http, wasRedirectedTo: next, redirectResponse: response)
            http.respond(status: 307, headers: ["Location": target.absoluteString])
        }, stop: { _ in })

        _ = await server.kit.sendOCS(OCSRequest(method: "POST", path: "ocs", form: [.init(name: "password", value: marker)]), account: server.account)

        #expect(followed.withLock { $0 } == 0)
    }

    @Test func theDelegateRefusesEveryRedirect() async throws {
        let url = try #require(URL(string: "https://example.invalid/ocs"))
        let answer = try #require(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: ["Location": "https://elsewhere.invalid"]))
        let task = URLSession.shared.dataTask(with: url)

        let followed = await withCheckedContinuation { continuation in
            RefusedRedirects().urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: answer, newRequest: URLRequest(url: url)) {
                continuation.resume(returning: $0)
            }
        }

        #expect(followed == nil)
    }

    @Test func aServerWhichLimitsRequestsIsNotAskedAgain() async throws {
        let remote = answering(Data(), status: 429)
        let limited = RateLimitedRemote(remote, limit: RateLimit(now: { .init(timeIntervalSince1970: 0) }))
        let request = OCSRequest(method: "GET", path: "ocs")

        _ = await limited.sendOCS(request, account: account)
        let second = await limited.sendOCS(request, account: account)

        #expect(second.status == 429)
        #expect(remote.sentOCSRequests.count == 1)
    }
}

///
/// What the Share sheet can ask the engine for.
///
@Suite("Share service", .timeLimit(.minutes(10)))
struct ShareServiceTests {
    private let server = DAVServerMock()
    private let manager: FilesDatabaseManager
    private let provider: FileProviderExtension
    private let sent = OSAllocatedUnfairLock(initialState: [String]())

    init() {
        manager = DatabaseTestSuites.makeManager(account: server.account)
        provider = FileProviderExtension(domain: .init(identifier: .init(UUID().uuidString), displayName: "Test"), ncKit: server.kit)
        provider.ncAccount = server.account
        provider.dbManager = manager
        let sent = sent
        server.answer { request in
            if request.path.hasSuffix("/cloud/capabilities") {
                return sharingServer
            }
            guard request.path.contains("/files_sharing/") else { return nil }
            sent.withLock { $0.append("\(request.method) \(String(decoding: request.body, as: UTF8.self))") }
            return .init(status: 200, body: ocs(request.method == "GET" ? "[\(listedLink),\(listedByAnother)]" : listedLink))
        }
    }

    private func add(_ ocId: String, change: (inout SendableItemMetadata) -> Void = { _ in }) -> NSFileProviderItemIdentifier {
        var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: "\(ocId).txt", account: server.account)
        metadata.fileId = "42"
        metadata.permissions = "RGDNVW"
        metadata.uploaded = true
        change(&metadata)
        manager.addItemMetadata(metadata)
        return .init(ocId)
    }

    private var service: FPUIExtensionServiceSource {
        FPUIExtensionServiceSource(fpExtension: provider)
    }

    private func finish() {
        provider.invalidate()
        server.stop()
    }

    @Test func theSheetLearnsWhatTheServerAllows() async throws {
        defer { finish() }

        let info = try await JSONDecoder().decode(ShareSheetInfo.self, from: service.sheetInfo(identifier: add("report")))

        #expect(info == ShareSheetInfo(
            name: "report.txt", isFolder: false, canShare: true, linkAllowed: true, editingAllowed: true,
            passwordEnforced: true, expiryEnforced: true, expiryDays: 7, minimumSearchLength: 2,
            browserLink: server.account.serverUrl + "/index.php/f/42"
        ))
    }

    @Test func aSheetOpenedBeforeTheAccountIsSetUpIsAnsweredOnceItIs() async throws {
        defer { finish() }
        let item = add("report")
        provider.ncAccount = nil
        let source = service
        let (waits, wait) = AsyncStream<Void>.makeStream()
        source.onWaitingForAccount = { wait.yield() }
        async let answer = source.sheetInfo(identifier: item)
        try #require(try await nextTestValue(from: waits, timeout: asyncTestTimeout) != nil)

        provider.ncAccount = server.account
        provider.signalAccountReady()

        #expect(try await JSONDecoder().decode(ShareSheetInfo.self, from: answer).canShare)
    }

    @Test func aRevokedSignInIsNotReportedAsAnUnreachableServer() async throws {
        defer { finish() }
        let item = add("report")
        server.answer { request in
            request.path.hasSuffix("/cloud/capabilities") ? .init(status: 401) : nil
        }

        let error = await #expect(throws: NSError.self) { try await service.sheetInfo(identifier: item) }

        #expect(error?.domain == NSFileProviderErrorDomain)
        #expect(error?.code == NSFileProviderError.Code.notAuthenticated.rawValue)
    }

    @Test func aSearchAnswerWhichCannotBeReadIsAnError() async throws {
        defer { finish() }
        let item = add("report")
        server.answer { request in
            if request.path.hasSuffix("/cloud/capabilities") { return sharingServer }
            guard request.path.contains("/files_sharing/") else { return nil }
            return .init(status: 200, body: ocs(#""unreadable""#))
        }

        await #expect(throws: NSError.self) { try await service.searchSharees(identifier: item, text: "bo") }
    }

    @Test func anItemWhichIsNotKnownIsNotBlamedOnTheServer() async throws {
        defer { finish() }

        let error = await #expect(throws: NSError.self) {
            try await service.sheetInfo(identifier: .init("__fp/fs/docID(12)"))
        }

        #expect(error?.localizedDescription == "Bruma does not know this item as synced. Try again when it is.")
        #expect(sent.withLock { $0 }.isEmpty)
    }

    @Test func theSheetLearnsOfSharesItDoesNotManageWithoutTheirNames() async throws {
        defer { finish() }
        let mailed = #"{"id":"9","share_type":4,"uid_owner":"user","permissions":1,"share_with":"someone@example.com"}"#
        server.answer { request in
            if request.path.hasSuffix("/cloud/capabilities") {
                return sharingServer
            }
            return request.path.contains("/files_sharing/") ? .init(status: 200, body: ocs("[\(mailed),\(listedByAnother)]")) : nil
        }

        let data = try await service.sheetInfo(identifier: add("report"))

        #expect(try JSONDecoder().decode(ShareSheetInfo.self, from: data).otherShares == 1)
        #expect(!String(decoding: data, as: UTF8.self).contains("someone"))
    }

    @Test func aServerWithoutSharingSaysThatNothingCanBeShared() async throws {
        defer { finish() }
        server.answer { request in
            guard request.path.hasSuffix("/cloud/capabilities") else { return nil }
            let body = #"{"ocs":{"meta":{"status":"ok","statuscode":200,"message":"OK"},"data":{"version":{"major":32,"minor":0,"micro":0},"capabilities":{}}}}"#
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        }

        let info = try await JSONDecoder().decode(ShareSheetInfo.self, from: service.sheetInfo(identifier: add("report")))

        #expect(!info.canShare)
        #expect(!info.linkAllowed)
    }

    @Test func anItemWhichMayNotBeSharedIsRefused() async throws {
        defer { finish() }
        let items = [
            add("unshareable") { $0.permissions = "GDNVW" },
            add("copy") { $0.status = Status.uploadConflictCopy.rawValue },
            add("local") { $0.uploaded = false },
            .init("unknown"), .rootContainer
        ]
        let draft = try JSONEncoder().encode(ShareDraft(kind: .link, allowsEditing: false))
        let change = try JSONEncoder().encode(ShareChange(id: "7", allowsEditing: true))

        for item in items {
            await #expect(throws: NSError.self) { try await service.sheetInfo(identifier: item) }
            await #expect(throws: NSError.self) { try await service.shares(identifier: item) }
            await #expect(throws: NSError.self) { try await service.searchSharees(identifier: item, text: "bo") }
            await #expect(throws: NSError.self) { try await service.create(identifier: item, draft: draft) }
            await #expect(throws: NSError.self) { try await service.update(identifier: item, change: change) }
            await #expect(throws: NSError.self) { try await service.delete(identifier: item, shareID: "7") }
        }

        #expect(sent.withLock { $0 }.isEmpty)
    }

    @Test func aDefaultOfReadingOnlyStartsNewSharesWithoutEditing() {
        #expect(ShareRules.newSharesAllowEditing(defaults: 0))
        #expect(ShareRules.newSharesAllowEditing(defaults: 31))
        #expect(!ShareRules.newSharesAllowEditing(defaults: 17))
    }

    @Test func aChangeOfTheRightsLeavesPasswordAndDate() async throws {
        defer { finish() }
        let item = add("report")

        try await service.update(identifier: item, change: JSONEncoder().encode(ShareChange(id: "7", allowsEditing: true)))

        #expect(sent.withLock { $0 } == ["GET ", "PUT permissions=19"])
    }

    @Test func editingOfALinkForUploadsOnlyIsNotChanged() async throws {
        defer { finish() }
        let dropLink = #"{"id":"9","share_type":3,"uid_owner":"user","permissions":4}"#
        server.answer { request in
            guard request.path.contains("/files_sharing/") else { return nil }
            sent.withLock { $0.append(request.method) }
            return .init(status: 200, body: ocs("[\(dropLink)]"))
        }
        let item = add("report")

        for allowsEditing in [false, true] {
            await #expect(throws: NSError.self) {
                try await service.update(identifier: item, change: JSONEncoder().encode(ShareChange(id: "9", allowsEditing: allowsEditing)))
            }
        }

        #expect(sent.withLock { $0 } == ["GET", "GET"])
    }

    @Test func aShareOfSomebodyElseIsNeitherChangedNorDeleted() async throws {
        defer { finish() }
        let item = add("report")
        let change = try JSONEncoder().encode(ShareChange(id: "8", allowsEditing: false))

        await #expect(throws: NSError.self) { try await service.update(identifier: item, change: change) }
        await #expect(throws: NSError.self) { try await service.delete(identifier: item, shareID: "8") }

        #expect(sent.withLock { $0 } == ["GET ", "GET "])
    }

    @Test func aPasswordIsStoredNowhere() async throws {
        defer { finish() }
        let item = add("report")
        let draft = ShareDraft(kind: .link, allowsEditing: false, password: Secret("marker-4417"), expiry: "2027-02-01")

        _ = try await service.create(identifier: item, draft: JSONEncoder().encode(draft))

        #expect(sent.withLock { $0 } == ["POST path=%2Freport.txt&shareType=3&permissions=1&password=marker-4417&expireDate=2027-02-01"])
        let settings = "\(provider.config.domainDefaults.dictionary(forKey: provider.domain.identifier.rawValue) ?? [:])"
        #expect(!settings.contains("marker-4417"))
        let database = try #require(manager.databaseURL).deletingLastPathComponent()
        for file in try FileManager.default.contentsOfDirectory(at: database, includingPropertiesForKeys: nil) {
            #expect(try Data(contentsOf: file).range(of: Data("marker-4417".utf8)) == nil)
        }
    }
}
