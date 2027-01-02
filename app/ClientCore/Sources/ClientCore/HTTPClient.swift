// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public protocol HTTPClient: Sendable {
    func send(_ request: URLRequest) async throws(ServerError) -> (Data, HTTPURLResponse)
}

public enum ServerError: Error, Equatable {
    case unreachable, unavailable, unauthorized
    case unexpectedResponse(Int)
    /// The server limits attempts, with the wait it asked for if it named one in seconds.
    case throttled(retryAfter: Duration?)
    case insecureRedirect
    case cancelled
    /// New terms of service wait to be accepted in the browser.
    case termsRequired
    /// With the major version of the server, which is older than Bruma syncs with.
    case unsupportedVersion(Int)

    init(transport error: any Error) {
        let isCancellation = error is CancellationError || (error as? URLError)?.code == .cancelled
        self = isCancellation ? .cancelled : .unreachable
    }

    init(status: Int) {
        self = switch status {
        case 401: .unauthorized
        case 429: .throttled(retryAfter: nil)
        case 502, 503, 504: .unavailable
        default: .unexpectedResponse(status)
        }
    }

    public init(response: HTTPURLResponse) {
        self.init(status: response.statusCode)
        if case .throttled = self, let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap({ Int($0) }) {
            self = .throttled(retryAfter: .seconds(seconds))
        }
    }

    /// What the engine is told while nothing is to be sent to the server; nil for any other error.
    public var holdReason: String? {
        switch self {
            case .termsRequired: "terms"
            case .unsupportedVersion: "unsupportedVersion"
            default: nil
        }
    }

    /// How long until the next check of a server that cannot be synced with; nil after any other error.
    var holdPause: Duration? {
        switch self {
            case .termsRequired: .seconds(60)
            case .unsupportedVersion: .seconds(300)
            default: nil
        }
    }

    /// How long to leave alone a server that limits attempts; nil after any other error.
    public var throttlePause: Duration? {
        guard case let .throttled(retryAfter) = self else { return nil }
        return min(max(retryAfter ?? .seconds(300), .seconds(30)), .seconds(3600))
    }
}

// Otherwise the app's log, which a problem report holds, says "ServerError error 1".
extension ServerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
            case .unreachable: "server unreachable"
            case .unavailable: "server unavailable"
            case .unauthorized: "sign-in refused"
            case let .unexpectedResponse(status): "unexpected response \(status)"
            case .throttled: "server is limiting attempts"
            case .insecureRedirect: "insecure redirect"
            case .cancelled: "check cancelled"
            case .termsRequired: "terms of service not accepted"
            case let .unsupportedVersion(version): "unsupported server version \(version)"
        }
    }
}

extension HTTPClient {
    func successfulResponse(to request: URLRequest) async throws(ServerError) -> (body: Data, status: Int) {
        let (body, response) = try await send(request)
        // A proxy or portal can answer 401 itself, which says nothing about the password.
        if response.statusCode == 401, Self.isForeign(body) { throw .unavailable }
        // The exception the server names, which tells it from a missing permission.
        if response.statusCode == 403, body.range(of: Data("TermsNotSignedException".utf8)) != nil { throw .termsRequired }
        guard 200 ..< 300 ~= response.statusCode else { throw ServerError(response: response) }
        return (body, response.statusCode)
    }

    /// Neither a WebDAV or OCS error nor JSON, as Nextcloud writes them.
    private static func isForeign(_ body: Data) -> Bool {
        guard !body.isEmpty, (try? JSONSerialization.jsonObject(with: body)) == nil else { return false }
        guard let text = String(data: body, encoding: .utf8) else { return true }
        return !text.contains("DAV:") && !text.contains("<ocs>")
    }
}

public struct URLSessionHTTPClient: HTTPClient {
    private let session: URLSession

    public init(userAgent: String) {
        self.init(userAgent: userAgent, configuration: .ephemeral)
    }

    init(userAgent: String, configuration: URLSessionConfiguration) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws(ServerError) -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RedirectGuard())
        } catch {
            throw ServerError(transport: error)
        }
        guard let response = response as? HTTPURLResponse else { throw .unreachable }
        // A refused redirect comes back as the redirect response itself.
        if 300 ..< 400 ~= response.statusCode,
           let url = request.url,
           let location = response.value(forHTTPHeaderField: "Location"),
           let target = URL(string: location, relativeTo: response.url),
           Self.isDowngrade(from: url, to: target.absoluteURL) {
            throw .insecureRedirect
        }
        return (data, response)
    }

    static func redirect(_ request: URLRequest, from original: URLRequest) -> URLRequest? {
        guard let source = original.url, let target = request.url, !isDowngrade(from: source, to: target) else {
            return nil
        }
        // A wipe request carries the app password in its body, and only its own address may answer it.
        if source.path().contains("/index.php/core/wipe/") { return nil }
        let authorization = original.value(forHTTPHeaderField: "Authorization")
        if authorization != nil, origin(of: source) != origin(of: target) { return nil }
        var request = request
        // URLSession removes the header from every redirect.
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    private static func isDowngrade(from source: URL, to target: URL) -> Bool {
        source.scheme?.lowercased() == "https" && target.scheme?.lowercased() != "https"
    }

    private static func origin(of url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(url.host()?.lowercased() ?? ""):\(port)"
    }
}

private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        task.originalRequest.flatMap { URLSessionHTTPClient.redirect(request, from: $0) }
    }
}
