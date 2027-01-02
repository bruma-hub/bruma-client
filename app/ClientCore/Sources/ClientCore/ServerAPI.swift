// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct ServerUser: Sendable, Equatable {
    public let id, displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

/// What a check of the account's top-level folder says.
public struct RootFolder: Sendable, Equatable {
    public let etag: String
    /// Nil if the server did not say.
    public let storage: Storage?

    public init(etag: String, storage: Storage? = nil) {
        self.etag = etag
        self.storage = storage
    }
}

public struct ServerAPI: Sendable {
    private let server: URL
    private let authorization: String
    private let token: String
    private let http: any HTTPClient

    public init(server: URL, loginName: String, password: String, http: any HTTPClient) {
        self.server = server
        authorization = "Basic " + Data("\(loginName):\(password)".utf8).base64EncodedString()
        token = password
        self.http = http
    }

    public func currentUser() async throws(ServerError) -> ServerUser {
        let url = server.appending(path: "ocs/v2.php/cloud/user")
            .appending(queryItems: [URLQueryItem(name: "format", value: "json")])
        let (body, status) = try await http.successfulResponse(to: request("GET", url))
        guard let user = try? JSONDecoder().decode(UserResponse.self, from: body).ocs.data else {
            throw .unexpectedResponse(status)
        }
        return ServerUser(id: user.id, displayName: user.displayName)
    }

    public func rootFolder(userID: String) async throws(ServerError) -> RootFolder {
        var propfind = request("PROPFIND", filesURL(userID: userID))
        propfind.setValue("0", forHTTPHeaderField: "Depth")
        propfind.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        propfind.httpBody = Data(#"<d:propfind xmlns:d="DAV:"><d:prop><d:getetag/><d:quota-used-bytes/><d:quota-available-bytes/></d:prop></d:propfind>"#.utf8)
        let (body, status) = try await http.successfulResponse(to: propfind)

        let document = try? XMLDocument(data: body, options: .nodeLoadExternalEntitiesNever)
        func value(of name: String) -> String? {
            (try? document?.nodes(forXPath: "//*[local-name()='\(name)']").first)?.stringValue
        }
        let etag = value(of: "getetag")?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) ?? ""
        guard !etag.isEmpty else { throw .unexpectedResponse(status) }
        return RootFolder(
            etag: etag, storage: Storage(used: value(of: "quota-used-bytes"), available: value(of: "quota-available-bytes"))
        )
    }

    public func revokePassword() async throws(ServerError) {
        let url = server.appending(path: "ocs/v2.php/core/apppassword")
        _ = try await http.successfulResponse(to: request("DELETE", url))
    }

    /// Whether the server orders this app password to be wiped. Only its own, complete answer over a connection that
    /// cannot be forged says so; whatever else comes back is no order. Throws if nothing came back.
    public func isWipeOrdered() async throws(ServerError) -> Bool {
        guard server.scheme == "https" || ServerAddress.isLoopback(server.host() ?? "") else { return false }
        let request = wipeRequest("check")
        let (body, response) = try await http.send(request)
        guard response.statusCode == 200, response.url == request.url else { return false }
        return (try? JSONDecoder().decode(WipeResponse.self, from: body))?.wipe == true
    }

    /// Tells the server that the wipe is done. A server that no longer knows of an order needs no report.
    public func reportWipe() async throws(ServerError) {
        let request = wipeRequest("success")
        let (_, response) = try await http.send(request)
        guard response.url == request.url, response.statusCode == 200 || response.statusCode == 404 else {
            throw ServerError(response: response)
        }
    }

    // The app password goes in the body: by now the server refuses it as a sign-in.
    private func wipeRequest(_ step: String) -> URLRequest {
        var request = URLRequest(url: server.appending(path: "index.php/core/wipe/\(step)"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data("token=\(token.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")".utf8)
        return request
    }

    private func request(_ method: String, _ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        return request
    }

    // A user ID may contain characters, "/" included, that must stay within one path segment.
    private func filesURL(userID: String) -> URL {
        let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let segment = userID.addingPercentEncoding(withAllowedCharacters: unreserved)!
        var components = URLComponents(url: server.appending(path: "remote.php/dav/files"), resolvingAgainstBaseURL: false)!
        components.percentEncodedPath += "/\(segment)/"
        return components.url!
    }

    private struct WipeResponse: Decodable {
        let wipe: Bool
    }

    private struct UserResponse: Decodable {
        struct OCS: Decodable {
            struct User: Decodable {
                enum CodingKeys: String, CodingKey {
                    case id
                    case displayName = "display-name"
                }

                let id, displayName: String
            }

            let data: User
        }

        let ocs: OCS
    }
}
