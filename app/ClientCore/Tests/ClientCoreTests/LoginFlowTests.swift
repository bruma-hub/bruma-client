// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Synchronization
import Testing

actor StubHTTPClient: HTTPClient {
    enum Response {
        case status(Int, String = "")
        case failure(ServerError)
    }

    private var responses: [Response]
    private(set) var requests: [URLRequest] = []
    /// What status.php answers, apart from the queue and not listed among `requests`.
    private let status: Response

    init(_ responses: [Response], status: Response = .status(404)) {
        self.responses = responses
        self.status = status
    }

    // The last response repeats, so that a poll can stay pending.
    func send(_ request: URLRequest) async throws(ServerError) -> (Data, HTTPURLResponse) {
        let isStatus = request.url?.lastPathComponent == "status.php"
        if !isStatus { requests.append(request) }
        let response = isStatus ? status : responses.count > 1 ? responses.removeFirst() : responses[0]
        switch response {
        case let .status(code, body):
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        case let .failure(error):
            throw error
        }
    }
}

struct LoginFlowTests {
    let server = URL(string: "https://cloud.example.com/nextcloud")!

    static func started(
        token: String = "t0ken",
        endpoint: String = "https://cloud.example.com/nextcloud/index.php/login/v2/poll",
        login: String = "https://cloud.example.com/nextcloud/index.php/login/v2/flow/abc"
    ) -> StubHTTPClient.Response {
        .status(200, #"{"poll":{"token":"\#(token)","endpoint":"\#(endpoint)"},"login":"\#(login)"}"#)
    }

    static func signedIn(server: String = "https://cloud.example.com/nextcloud") -> StubHTTPClient.Response {
        .status(200, #"{"server":"\#(server)","loginName":"ana","appPassword":"app-secret"}"#)
    }

    func signIn(_ http: StubHTTPClient, server: URL? = nil) async throws -> LoginResult {
        let flow = LoginFlow(http: http, pollInterval: .zero, sleep: { _ in })
        return try await flow.waitForSignIn(flow.start(server: server ?? self.server))
    }

    @Test func startsTheFlow() async throws {
        let http = StubHTTPClient([Self.started()])
        let session = try await LoginFlow(http: http).start(server: server)

        #expect(session.loginURL.absoluteString == "https://cloud.example.com/nextcloud/index.php/login/v2/flow/abc")
        let request = try #require(await http.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://cloud.example.com/nextcloud/index.php/login/v2")
    }

    @Test func pollsUntilSignedIn() async throws {
        let http = StubHTTPClient([Self.started(), .status(404), .status(404), Self.signedIn()])
        let result = try await signIn(http)

        #expect(result == LoginResult(server: server, loginName: "ana", appPassword: "app-secret"))
        let requests = await http.requests
        #expect(requests.count == 4)
        #expect(requests[1].httpMethod == "POST")
        #expect(requests[1].url?.absoluteString == "https://cloud.example.com/nextcloud/index.php/login/v2/poll")
        #expect(requests[1].value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(requests[1].httpBody == Data("token=t0ken".utf8))
    }

    @Test func percentEncodesTheToken() async throws {
        let http = StubHTTPClient([Self.started(token: "a+b&c=d e/é"), Self.signedIn()])
        _ = try await signIn(http)

        #expect(await http.requests[1].httpBody == Data("token=a%2Bb%26c%3Dd%20e%2F%C3%A9".utf8))
    }

    @Test(arguments: [
        ("http://cloud.example.com/poll", "https://cloud.example.com/flow"),
        ("https://cloud.example.com/poll", "http://cloud.example.com/flow"),
    ])
    func refusesAnInsecureStart(endpoint: String, login: String) async {
        let http = StubHTTPClient([Self.started(endpoint: endpoint, login: login)])

        await #expect(throws: ServerError.insecureRedirect) { try await signIn(http) }
        #expect(await http.requests.count == 1)
    }

    @Test func refusesAnInsecureReturnedServer() async {
        let http = StubHTTPClient([Self.started(), Self.signedIn(server: "http://cloud.example.com")])

        await #expect(throws: ServerError.insecureRedirect) { try await signIn(http) }
        #expect(await http.requests.count == 2)
    }

    @Test func refusesPlainHTTPToAnotherMachineFromALoopbackServer() async {
        let http = StubHTTPClient([Self.started(endpoint: "http://cloud.example.com/poll", login: "http://localhost/flow")])

        await #expect(throws: ServerError.insecureRedirect) {
            try await signIn(http, server: URL(string: "http://localhost:18080")!)
        }
        #expect(await http.requests.count == 1)
    }

    @Test(arguments: [
        ("https:///poll", "https://cloud.example.com/flow"),
        ("https://cloud.example.com/poll", "https://ana@cloud.example.com/flow"),
        ("https://ana:pw@cloud.example.com/poll", "https://cloud.example.com/flow"),
    ])
    func refusesAMalformedStart(endpoint: String, login: String) async {
        let http = StubHTTPClient([Self.started(endpoint: endpoint, login: login)])

        await #expect(throws: ServerError.unexpectedResponse(200)) { try await signIn(http) }
        #expect(await http.requests.count == 1)
    }

    @Test(arguments: ["https:///nextcloud", "https://ana@cloud.example.com", "https://:pw@cloud.example.com"])
    func refusesAMalformedReturnedServer(returned: String) async {
        let http = StubHTTPClient([Self.started(), Self.signedIn(server: returned)])

        await #expect(throws: ServerError.unexpectedResponse(200)) { try await signIn(http) }
    }

    @Test func normalizesTheReturnedServer() async throws {
        let http = StubHTTPClient([Self.started(), Self.signedIn(server: "https://Cloud.Example.com:443/nextcloud/")])

        #expect(try await signIn(http).server == server)
    }

    @Test func keepsThePathOfTheReturnedServer() async throws {
        let http = StubHTTPClient([Self.started(), Self.signedIn(server: "https://example.com/apps/nextcloud/?a=1#b")])

        #expect(try await signIn(http).server.absoluteString == "https://example.com/apps/nextcloud")
    }

    @Test func aCancelledRequestEndsTheWait() async {
        let http = StubHTTPClient([Self.started(), .failure(.cancelled)])

        await #expect(throws: CancellationError.self) { try await signIn(http) }
        #expect(await http.requests.count == 2)
    }

    @Test(arguments: [
        StubHTTPClient.Response.failure(.unreachable),
        .failure(.unavailable),
        .status(503),
        .status(429),
        .status(500),
        .status(524),
    ])
    func keepsPollingThroughATransientFailure(failure: StubHTTPClient.Response) async throws {
        let http = StubHTTPClient([Self.started(), failure, Self.signedIn()])

        #expect(try await signIn(http).loginName == "ana")
    }

    @Test func waitsLongerAndSaysSoWhileTheServerLimitsAttempts() async throws {
        let pauses = Mutex<[Duration]>([])
        let told = Mutex<[Bool]>([])
        let http = StubHTTPClient([Self.started(), .status(429), Self.signedIn()])
        let flow = LoginFlow(http: http, pollInterval: .zero, sleep: { pause in pauses.withLock { $0.append(pause) } })

        _ = try await flow.waitForSignIn(flow.start(server: server), throttled: { value in told.withLock { $0.append(value) } })

        #expect(pauses.withLock { $0 } == [.seconds(30)])
        #expect(told.withLock { $0 } == [true, false])
    }

    @Test func stopsOnOtherFailures() async {
        let http = StubHTTPClient([Self.started(), .status(403)])

        await #expect(throws: ServerError.unexpectedResponse(403)) { try await signIn(http) }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingEndsTheWait() async throws {
        let http = StubHTTPClient([Self.started(), .status(404)])
        let waiting = Task { try await signIn(http) }
        while await http.requests.count < 3 { await Task.yield() }
        waiting.cancel()

        await #expect(throws: CancellationError.self) { try await waiting.value }
    }
}
