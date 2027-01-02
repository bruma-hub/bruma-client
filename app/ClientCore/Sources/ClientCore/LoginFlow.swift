// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct LoginSession: Sendable {
    public let loginURL: URL
    let server: URL
    let token: String
    let pollEndpoint: URL
}

public struct LoginResult: Sendable, Equatable {
    public let server: URL
    public let loginName, appPassword: String

    public init(server: URL, loginName: String, appPassword: String) {
        self.server = server
        self.loginName = loginName
        self.appPassword = appPassword
    }
}

public struct LoginFlow: Sendable {
    private let http: any HTTPClient
    private let pollInterval: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(
        http: any HTTPClient, pollInterval: Duration = .seconds(2),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.http = http
        self.pollInterval = pollInterval
        self.sleep = sleep
    }

    func requireSupportedVersion(of server: URL) async throws(ServerError) {
        try await http.requireSupportedVersion(of: server)
    }

    public func start(server: URL) async throws(ServerError) -> LoginSession {
        var request = URLRequest(url: server.appending(path: "index.php/login/v2"))
        request.httpMethod = "POST"
        let (body, status) = try await http.successfulResponse(to: request)
        guard let started = try? JSONDecoder().decode(Started.self, from: body) else {
            throw .unexpectedResponse(status)
        }
        try Self.validate(started.login, from: server, status: status)
        try Self.validate(started.poll.endpoint, from: server, status: status)
        return LoginSession(
            loginURL: started.login, server: server,
            token: started.poll.token, pollEndpoint: started.poll.endpoint)
    }

    /// - Parameter throttled: Told after each answer whether the server limits attempts.
    public func waitForSignIn(
        _ session: LoginSession, throttled: @Sendable (Bool) async -> Void = { _ in }
    ) async throws -> LoginResult {
        var request = URLRequest(url: session.pollEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formField("token", session.token)

        while true {
            try Task.checkCancellation()
            var pause = pollInterval
            do {
                let (body, response) = try await http.send(request)
                if response.statusCode != 429 { await throttled(false) }
                switch response.statusCode {
                case 200:
                    guard let signedIn = try? JSONDecoder().decode(SignedIn.self, from: body) else {
                        throw ServerError.unexpectedResponse(200)
                    }
                    try Self.validate(signedIn.server, from: session.server, status: 200)
                    guard let server = URLComponents(url: signedIn.server, resolvingAgainstBaseURL: true)
                        .flatMap(ServerAddress.baseAddress)
                    else { throw ServerError.unexpectedResponse(200) }
                    return LoginResult(server: server, loginName: signedIn.loginName, appPassword: signedIn.appPassword)
                case 404:
                    break
                case 429:
                    throw ServerError(response: response)
                case let status:
                    throw ServerError(status: status)
                }
            } catch ServerError.cancelled {
                throw CancellationError()
            } catch ServerError.unreachable, ServerError.unavailable {
                // Transient: the user may still be signing in.
            } catch let ServerError.unexpectedResponse(status) where status >= 500 {
            } catch let ServerError.throttled(retryAfter) {
                await throttled(true)
                // Shorter than after other requests, because the user waits in front of the window.
                pause = max(pollInterval, min(retryAfter ?? .seconds(30), .seconds(3600)))
            }
            try await sleep(pause)
        }
    }

    // Plain HTTP is accepted only between a loopback test server and this machine.
    private static func validate(_ url: URL, from server: URL, status: Int) throws(ServerError) {
        let isLocal = server.scheme == "http" && url.scheme == "http" && ServerAddress.isLoopback(url.host() ?? "")
        guard url.scheme == "https" || isLocal else { throw .insecureRedirect }
        guard url.host()?.isEmpty == false, url.user() == nil, url.password() == nil else {
            throw .unexpectedResponse(status)
        }
    }

    private static func formField(_ name: String, _ value: String) -> Data {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return Data("\(name)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved)!)".utf8)
    }

    private struct Started: Decodable {
        struct Poll: Decodable {
            let token: String
            let endpoint: URL
        }

        let poll: Poll
        let login: URL
    }

    private struct SignedIn: Decodable {
        let server: URL
        let loginName, appPassword: String
    }
}
