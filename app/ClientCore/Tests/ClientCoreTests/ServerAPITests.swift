// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Synchronization
import Testing

struct ServerAPITests {
    func api(_ http: any HTTPClient, password: String = "secret") -> ServerAPI {
        ServerAPI(server: URL(string: "https://cloud.example.com/nextcloud")!, loginName: "ana", password: password, http: http)
    }

    static let user = #"{"ocs":{"meta":{"statuscode":200},"data":{"id":"ana","display-name":"Ana María"}}}"#

    static let properties = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:"><d:response><d:href>/x/</d:href><d:propstat>
        <d:prop><d:getetag>&quot;6571ab&quot;</d:getetag></d:prop>
        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
        """

    static func capabilities(_ endpoint: String, types: String = #"["files","activities"]"#) -> String {
        #"{"ocs":{"data":{"capabilities":{"notify_push":{"type":\#(types),"endpoints":{"websocket":"\#(endpoint)"}}}}}}"#
    }

    @Test func thePictureOfTheUserIsAskedForWithTheAccountsPassword() async throws {
        let http = StubHTTPClient([.status(201, "picture")])

        #expect(try await api(http).avatar(userID: "ana ruiz") == Data("picture".utf8))
        let request = try #require(await http.requests.first)
        #expect(request.url?.absoluteString == "https://cloud.example.com/nextcloud/index.php/avatar/ana%20ruiz/64")
        #expect(request.value(forHTTPHeaderField: "Authorization") != nil)
    }

    @Test func aPictureThatIsNotSmallIsNotKept() async throws {
        let http = StubHTTPClient([.status(200, String(repeating: "x", count: 500_001))])

        #expect(try await api(http).avatar(userID: "ana") == nil)
    }

    @Test func theEndpointIsTakenFromTheCapabilities() async throws {
        let http = StubHTTPClient([.status(200, Self.capabilities("wss://Cloud.example.com:443/push/ws"))])

        #expect(try await api(http).pushEndpoint()?.absoluteString == "wss://Cloud.example.com:443/push/ws")
        let request = try #require(await http.requests.first)
        #expect(request.url?.absoluteString == "https://cloud.example.com/nextcloud/ocs/v2.php/cloud/capabilities?format=json")
        #expect(request.value(forHTTPHeaderField: "Authorization") != nil)
    }

    @Test(arguments: [
        #"{"ocs":{"data":{"capabilities":{}}}}"#,
        #"{"ocs":{"data":{"capabilities":{"notify_push":{"type":["notifications"],"endpoints":{"websocket":"wss://cloud.example.com/push/ws"}}}}}}"#,
        #"{"ocs":{"data":{"capabilities":{"notify_push":{"type":"files"}}}}}"#,
    ])
    func aServerWithoutPushHasNoEndpoint(body: String) async throws {
        let http = StubHTTPClient([.status(200, body)])

        #expect(try await api(http).pushEndpoint() == nil)
        #expect(await http.requests.count == 1)
    }

    @Test(arguments: [
        ("https://cloud.example.com", "wss://cloud.example.com/push/ws", true),
        ("https://cloud.example.com:8443", "wss://cloud.example.com:8443/push/ws", true),
        ("https://cloud.example.com", "wss://push.example.com/push/ws", false),
        ("https://cloud.example.com", "wss://cloud.example.com:8443/push/ws", false),
        ("https://cloud.example.com", "ws://cloud.example.com/push/ws", false),
        ("https://cloud.example.com", "ws://cloud.example.com:443/push/ws", false),
        ("https://cloud.example.com", "https://cloud.example.com/push/ws", false),
        ("https://cloud.example.com", "wss://ana@cloud.example.com/push/ws", false),
        ("http://127.0.0.1:18080", "ws://127.0.0.1:18080/push/ws", true),
        ("http://127.0.0.1:18080", "ws://127.0.0.1:7867/ws", false),
        ("http://127.0.0.1:18080", "ws://cloud.example.com:18080/push/ws", false),
        ("https://localhost", "ws://localhost:443/push/ws", false),
    ])
    func anEndpointElsewhereOrInClearIsNotUsed(server: String, endpoint: String, isUsed: Bool) async throws {
        let http = StubHTTPClient([.status(200, Self.capabilities(endpoint))])
        let api = ServerAPI(server: URL(string: server)!, loginName: "ana", password: "secret", http: http)

        #expect(try await api.pushEndpoint() == (isUsed ? URL(string: endpoint) : nil))
    }

    static func shares(_ entries: [String]) -> String {
        #"{"ocs":{"meta":{"statuscode":200},"data":[\#(entries.joined(separator: ","))]}}"#
    }

    @Test func theSharesWithTheUserAreRead() async throws {
        let http = StubHTTPClient([.status(200, Self.shares([
            #"{"id":"12","uid_owner":"bo","displayname_owner":"Bo Li","file_target":"/Site plan.pdf","file_source":345}"#,
            #"{"id":13,"uid_owner":"cy","file_target":"/Team/Notes","file_source":"346"}"#,
        ]))])

        #expect(try await api(http).sharedWithMe(userID: "ana") == [
            SharedItem(id: "12", ownerID: "bo", ownerName: "Bo Li", path: "/Site plan.pdf", fileID: "345"),
            SharedItem(id: "13", ownerID: "cy", ownerName: "cy", path: "/Team/Notes", fileID: "346"),
        ])
        let request = try #require(await http.requests.first)
        #expect(request.url?.absoluteString
            == "https://cloud.example.com/nextcloud/ocs/v2.php/apps/files_sharing/api/v1/shares?shared_with_me=true&format=json")
        #expect(request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
    }

    @Test func theUsersOwnSharesAndUnusableOnesAreLeftOut() async throws {
        let http = StubHTTPClient([.status(200, Self.shares([
            #"{"id":"1","uid_owner":"ana","file_target":"/Mine"}"#,
            #"{"id":"2","uid_owner":"bo","file_target":"/a/../b"}"#,
            #"{"id":"3","uid_owner":"bo","file_target":""}"#,
            #"{"uid_owner":"bo","file_target":"/No identifier"}"#,
            #"{"id":"5","uid_owner":"bo","file_target":"/Kept..txt"}"#,
        ]))])

        #expect(try await api(http).sharedWithMe(userID: "ana").map(\.id) == ["5"])
    }

    @Test func anAnswerThatIsNoListIsNotTakenAsEmpty() async {
        let http = StubHTTPClient([.status(200, #"{"ocs":{"meta":{}}}"#)])

        await #expect(throws: ServerError.unexpectedResponse(200)) { try await api(http).sharedWithMe(userID: "ana") }
    }

    @Test func theSharesNotAcceptedYetAreRead() async throws {
        let http = StubHTTPClient([.status(200, Self.shares([#"{"id":"7"}"#, #"{"id":8}"#, #"{"uid_owner":"bo"}"#]))])

        #expect(try await api(http).pendingShares() == ["7", "8"])
        #expect(await http.requests.first?.url?.absoluteString
            == "https://cloud.example.com/nextcloud/ocs/v2.php/apps/files_sharing/api/v1/shares/pending?format=json")
    }

    @Test func aServerWithoutAListOfPendingSharesHasNone() async throws {
        let http = StubHTTPClient([.status(404, #"{"ocs":{"meta":{"statuscode":998}}}"#)])

        #expect(try await api(http).pendingShares() == [])
        #expect(await http.requests.count == 1)
    }

    @Test func readsTheCurrentUser() async throws {
        let http = StubHTTPClient([.status(200, Self.user)])

        #expect(try await api(http).currentUser() == ServerUser(id: "ana", displayName: "Ana María"))
        let request = try #require(await http.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://cloud.example.com/nextcloud/ocs/v2.php/cloud/user?format=json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("ana:secret".utf8).base64EncodedString())
        #expect(request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
    }

    @Test func encodesANonASCIIPasswordAsUTF8() async throws {
        let http = StubHTTPClient([.status(200, Self.user)])
        _ = try await api(http, password: "contraseña€").currentUser()

        let header = await http.requests[0].value(forHTTPHeaderField: "Authorization")
        #expect(header == "Basic YW5hOmNvbnRyYXNlw7Fh4oKs")
    }

    @Test func readsTheStorageWithTheRootETag() async throws {
        let quota = "<d:quota-used-bytes>250</d:quota-used-bytes><d:quota-available-bytes>750</d:quota-available-bytes></d:prop>"
        let http = StubHTTPClient([.status(207, Self.properties.replacingOccurrences(of: "</d:prop>", with: quota))])

        let root = try await api(http).rootFolder(userID: "ana")

        #expect(root == RootFolder(etag: "6571ab", storage: Storage(used: 250, total: 1000)))
        let body = await String(decoding: http.requests[0].httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("<d:quota-used-bytes/>") && body.contains("<d:quota-available-bytes/>"))
        #expect(await http.requests.count == 1)
    }

    @Test(arguments: [
        (#"{"ocs":{"data":{"quota":{"quota":2000,"used":3000,"free":0}}}}"#, Storage(used: 3000, total: 2000)),
        (#"{"ocs":{"data":{"quota":{"quota":-3}}}}"#, Storage(used: 3000, total: nil)),
        (#"{"ocs":{"data":{}}}"#, nil),
    ] as [(String, Storage?)])
    func asksForTheQuotaWhenNothingIsLeft(answer: String, storage: Storage?) async throws {
        let quota = "<d:quota-used-bytes>3000</d:quota-used-bytes><d:quota-available-bytes>0</d:quota-available-bytes></d:prop>"
        let http = StubHTTPClient([.status(207, Self.properties.replacingOccurrences(of: "</d:prop>", with: quota)), .status(200, answer)])

        let root = try await api(http).rootFolder(userID: "ana")

        #expect(root.storage == storage)
        #expect(await http.requests.last?.url?.path == "/nextcloud/ocs/v2.php/cloud/user")
    }

    @Test func readsTheRootETag() async throws {
        let http = StubHTTPClient([.status(207, Self.properties)])

        #expect(try await api(http).rootFolder(userID: "ana") == RootFolder(etag: "6571ab"))
        let request = try #require(await http.requests.first)
        #expect(request.httpMethod == "PROPFIND")
        #expect(request.value(forHTTPHeaderField: "Depth") == "0")
        #expect(request.value(forHTTPHeaderField: "Authorization") != nil)
        #expect(request.url?.absoluteString == "https://cloud.example.com/nextcloud/remote.php/dav/files/ana/")
    }

    @Test(arguments: [("ana maria", "ana%20maria"), ("a@b/c", "a%40b%2Fc")])
    func encodesTheUserIDAsOnePathSegment(userID: String, segment: String) async throws {
        let http = StubHTTPClient([.status(207, Self.properties)])
        _ = try await api(http).rootFolder(userID: userID)

        let url = await http.requests[0].url?.absoluteString
        #expect(url == "https://cloud.example.com/nextcloud/remote.php/dav/files/\(segment)/")
    }

    @Test func aWipeIsOrderedOnlyByTheCompleteAnswerOfTheServer() async throws {
        let http = StubHTTPClient([.status(200, #"{"wipe":true}"#)])

        #expect(try await api(http, password: "a+b &c").isWipeOrdered())
        let request = try #require(await http.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://cloud.example.com/nextcloud/index.php/core/wipe/check")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpBody == Data("token=a%2Bb%20%26c".utf8))
    }

    @Test(arguments: [
        (200, ""), (200, "<html>Sign in to this network</html>"), (200, "true"), (200, "[]"), (200, "{}"),
        (200, #"{"wipe":false}"#), (200, #"{"wipe":1}"#), (200, #"{"wipe":"true"}"#), (200, #"{"data":{"wipe":true}}"#),
        (200, #"{"wipe":true"#), (201, #"{"wipe":true}"#), (302, ""), (401, ""), (403, #"{"wipe":true}"#),
        (404, "[]"), (500, #"{"wipe":true}"#), (503, ""),
    ])
    func anythingElseOrdersNoWipe(status: Int, body: String) async throws {
        #expect(try await !api(StubHTTPClient([.status(status, body)])).isWipeOrdered())
    }

    @Test(arguments: [ServerError.unreachable, .insecureRedirect, .cancelled])
    func noAnswerOrdersNoWipe(failure: ServerError) async {
        await #expect(throws: failure) { try await api(StubHTTPClient([.failure(failure)])).isWipeOrdered() }
    }

    @Test func aConnectionThatCanBeForgedIsNotAsked() async throws {
        let http = StubHTTPClient([.status(200, #"{"wipe":true}"#)])
        let api = ServerAPI(server: URL(string: "http://cloud.example.com")!, loginName: "ana", password: "secret", http: http)

        #expect(try await !api.isWipeOrdered())
        #expect(await http.requests.isEmpty)
    }

    @Test func aWipeRequestFollowsNoRedirect() throws {
        var original = URLRequest(url: URL(string: "https://cloud.example.com/index.php/core/wipe/check")!)
        original.httpMethod = "POST"
        let target = URLRequest(url: URL(string: "https://portal.example.net/check")!)

        #expect(URLSessionHTTPClient.redirect(target, from: original) == nil)
    }

    @Test(arguments: [200, 404])
    func reportsAWipe(status: Int) async throws {
        let http = StubHTTPClient([.status(status, "[]")])

        try await api(http).reportWipe()
        let request = try #require(await http.requests.first)
        #expect(request.url?.absoluteString == "https://cloud.example.com/nextcloud/index.php/core/wipe/success")
        #expect(request.httpBody == Data("token=secret".utf8))
    }

    @Test func aReportTheServerDidNotTakeFails() async {
        await #expect(throws: ServerError.unavailable) { try await api(StubHTTPClient([.status(503)])).reportWipe() }
    }

    @Test func revokesTheAppPassword() async throws {
        let http = StubHTTPClient([.status(200)])
        try await api(http).revokePassword()

        let request = try #require(await http.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.absoluteString == "https://cloud.example.com/nextcloud/ocs/v2.php/core/apppassword")
        #expect(request.value(forHTTPHeaderField: "Authorization") != nil)
        #expect(request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
    }

    @Test(arguments: [
        (401, ServerError.unauthorized),
        (502, .unavailable),
        (503, .unavailable),
        (504, .unavailable),
        (404, .unexpectedResponse(404)),
        (500, .unexpectedResponse(500)),
        (429, .throttled(retryAfter: nil)),
    ])
    func mapsFailureStatuses(status: Int, error: ServerError) async {
        let api = api(StubHTTPClient([.status(status)]))

        await #expect(throws: error) { try await api.currentUser() }
        await #expect(throws: error) { try await api.rootFolder(userID: "ana") }
        await #expect(throws: error) { try await api.revokePassword() }
    }

    static let throttled: [([String: String], Duration?, Duration)] = [
        (["Retry-After": "120"], .seconds(120), .seconds(120)),
        (["Retry-After": "1"], .seconds(1), .seconds(30)),
        (["Retry-After": "86400"], .seconds(86400), .seconds(3600)),
        ([:], nil, .seconds(300)),
    ]

    @Test(arguments: throttled)
    func waitsAsLongAsAThrottlingServerAsks(headers: [String: String], asked: Duration?, pause: Duration) throws {
        let url = try #require(URL(string: "https://cloud.example.com"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: headers))

        let error = ServerError(response: response)

        #expect(error == .throttled(retryAfter: asked))
        #expect(error.throttlePause == pause)
    }

    @Test(arguments: [
        ("<html><body>Sign in to the network</body></html>", ServerError.unavailable),
        (#"<d:error xmlns:d="DAV:"/>"#, .unauthorized),
        ("<?xml version=\"1.0\"?><ocs><meta><statuscode>997</statuscode></meta></ocs>", .unauthorized),
        (#"{"message":"Current user is not logged in"}"#, .unauthorized),
    ])
    func refusesThePasswordOnlyWhereTheServerCanHaveAnswered(body: String, error: ServerError) async {
        let api = api(StubHTTPClient([.status(401, body)]))

        await #expect(throws: error) { try await api.currentUser() }
    }

    @Test func refusesAnUnreadableAnswer() async {
        let api = api(StubHTTPClient([.status(200, "<html>")]))

        await #expect(throws: ServerError.unexpectedResponse(200)) { try await api.currentUser() }
        await #expect(throws: ServerError.unexpectedResponse(200)) { try await api.rootFolder(userID: "ana") }
    }

    @Test func reportsAServerThatDoesNotAnswer() async {
        let request = URLRequest(url: URL(string: "http://127.0.0.1:1/")!)

        await #expect(throws: ServerError.unreachable) {
            try await URLSessionHTTPClient(userAgent: "Test").send(request)
        }
    }

    @Test func refusesARedirectToPlainHTTP() async {
        let url = URL(string: "https://downgrade.example/")!
        let target = URL(string: "http://downgrade.example/target")!
        RedirectingProtocol.route(url, to: target)

        await #expect(throws: ServerError.insecureRedirect) {
            try await redirectingClient().send(URLRequest(url: url))
        }
        #expect(RedirectingProtocol.requests(to: target).isEmpty)
    }

    @Test(arguments: [
        ("https://same.example/a", "https://same.example/b"),
        ("https://port.example/a", "https://port.example:443/b"),
    ])
    func keepsAuthorizationOnTheSameOrigin(from: String, to: String) async throws {
        let target = URL(string: to)!
        RedirectingProtocol.route(URL(string: from)!, to: target)

        let (_, response) = try await redirectingClient().send(authorized(from))

        #expect(response.statusCode == 200)
        #expect(RedirectingProtocol.requests(to: target).map { $0.value(forHTTPHeaderField: "Authorization") } == ["Basic x"])
    }

    @Test(arguments: [
        ("https://host.example/", "https://elsewhere.example/", ServerError.unexpectedResponse(302)),
        ("https://other-port.example/", "https://other-port.example:8443/", .unexpectedResponse(302)),
        ("http://localhost/upgrade", "https://localhost/upgrade", .unexpectedResponse(302)),
        ("https://plain.example/", "http://plain.example/target", .insecureRedirect),
    ])
    func neverSendsAuthorizationToAnotherOrigin(from: String, to: String, error: ServerError) async {
        let target = URL(string: to)!
        RedirectingProtocol.route(URL(string: from)!, to: target)

        await #expect(throws: error) {
            try await redirectingClient().successfulResponse(to: authorized(from))
        }
        #expect(RedirectingProtocol.requests(to: target).isEmpty)
    }

    @Test func followsAnAnonymousRedirectToAnotherOrigin() async throws {
        let target = URL(string: "https://anonymous-target.example/")!
        let url = URL(string: "https://anonymous.example/")!
        RedirectingProtocol.route(url, to: target)

        let (_, response) = try await redirectingClient().send(URLRequest(url: url))

        #expect(response.statusCode == 200)
        #expect(RedirectingProtocol.requests(to: target).count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func reportsACancelledRequest() async {
        let url = URL(string: "https://silent.example/")!
        let sending = Task { try await redirectingClient().send(URLRequest(url: url)) }
        while RedirectingProtocol.requests(to: url).isEmpty { await Task.yield() }
        sending.cancel()

        await #expect(throws: ServerError.cancelled) { try await sending.value }
    }

    @Test func tellsCancellationFromAnUnreachableServer() {
        #expect(ServerError(transport: CancellationError()) == .cancelled)
        #expect(ServerError(transport: URLError(.cancelled)) == .cancelled)
        #expect(ServerError(transport: URLError(.timedOut)) == .unreachable)
    }

    private func redirectingClient() -> URLSessionHTTPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectingProtocol.self]
        return URLSessionHTTPClient(userAgent: "Test", configuration: configuration)
    }

    private func authorized(_ url: String) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("Basic x", forHTTPHeaderField: "Authorization")
        return request
    }
}

// Redirects the routed URLs, never answers the host "silent.example" and accepts everything else.
private final class RedirectingProtocol: URLProtocol {
    private static let state = Mutex((routes: [URL: URL](), requests: [URLRequest]()))

    static func route(_ url: URL, to target: URL) {
        state.withLock { $0.routes[url] = target }
    }

    static func requests(to url: URL) -> [URLRequest] {
        state.withLock { $0.requests.filter { $0.url == url } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let target = Self.state.withLock { state in
            state.requests.append(request)
            return state.routes[url]
        }
        guard url.host() != "silent.example" else { return }
        let response = HTTPURLResponse(
            url: url, statusCode: target == nil ? 200 : 302, httpVersion: nil,
            headerFields: target.map { ["Location": $0.absoluteString] })!
        if let target {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
        // Reached by the task only when the redirect is refused.
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
