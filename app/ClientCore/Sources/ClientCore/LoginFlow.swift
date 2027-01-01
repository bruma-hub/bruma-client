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

    public init(http: any HTTPClient, pollInterval: Duration = .seconds(2)) {
        self.http = http
        self.pollInterval = pollInterval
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

    public func waitForSignIn(_ session: LoginSession) async throws -> LoginResult {
        var request = URLRequest(url: session.pollEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formField("token", session.token)

        while true {
            try Task.checkCancellation()
            do {
                let (body, response) = try await http.send(request)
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
                case let status:
                    throw ServerError(status: status)
                }
            } catch ServerError.cancelled {
                throw CancellationError()
            } catch ServerError.unreachable, ServerError.unavailable {
                // Transient: the user may still be signing in.
            } catch let ServerError.unexpectedResponse(status) where status == 429 || status >= 500 {
            }
            try await Task.sleep(for: pollInterval)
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
