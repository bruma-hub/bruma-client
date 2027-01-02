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

/// What the server says about its terms of service; `signed` also without the app for them.
public enum TermsState: Sendable {
    case open, signed, unknown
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

    @discardableResult
    public func requireSupportedVersion() async throws(ServerError) -> Bool {
        try await http.requireSupportedVersion(of: server)
    }

    /// Asked apart from the listing of the files, which may succeed while new terms wait.
    public func termsState() async throws(ServerError) -> TermsState {
        struct Response: Decodable {
            struct OCS: Decodable { let data: Terms }
            struct Terms: Decodable { let hasSigned: Bool }
            let ocs: OCS
        }
        let url = server.appending(path: "ocs/v2.php/apps/terms_of_service/terms")
            .appending(queryItems: [URLQueryItem(name: "format", value: "json")])
        let (body, response) = try await http.send(request("GET", url))
        switch response.statusCode {
            case 200:
                let hasSigned = (try? JSONDecoder().decode(Response.self, from: body))?.ocs.data.hasSigned
                return hasSigned.map { $0 ? .signed : .open } ?? .unknown
            case 404: return .signed
            case 429: throw ServerError(response: response)
            default: return .unknown
        }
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
        let available = value(of: "quota-available-bytes")
        var storage = Storage(used: value(of: "quota-used-bytes"), available: available)
        if let full = storage, Storage.needsQuota(available: available) {
            // Without an answer there is no news, and what was shown stays.
            storage = await quota().map { Storage(used: full.used, total: $0 > 0 ? $0 : nil) }
        }
        return RootFolder(etag: etag, storage: storage)
    }

    /// The account's limit, not positive without one; nil if the server does not say.
    private func quota() async -> Int64? {
        struct Response: Decodable {
            struct OCS: Decodable { let data: User }
            struct User: Decodable { let quota: Quota }
            struct Quota: Decodable { let quota: Int64 }
            let ocs: OCS
        }
        let url = server.appending(path: "ocs/v2.php/cloud/user")
            .appending(queryItems: [URLQueryItem(name: "format", value: "json")])
        guard let (body, _) = try? await http.successfulResponse(to: request("GET", url)),
              let quota = try? JSONDecoder().decode(Response.self, from: body).ocs.data.quota.quota
        else { return nil }
        return quota
    }

    /// The picture of the account's user, nil if it is too large for one.
    public func avatar(userID: String) async throws(ServerError) -> Data? {
        let url = server.appending(path: "index.php/avatar").appending(path: userID).appending(path: "64")
        let (body, _) = try await http.successfulResponse(to: request("GET", url))
        return body.count <= 500_000 ? body : nil
    }

    /// Where the server's push messages for files are, `nil` if it has none that may be used.
    public func pushEndpoint() async throws(ServerError) -> URL? {
        let url = server.appending(path: "ocs/v2.php/cloud/capabilities")
            .appending(queryItems: [URLQueryItem(name: "format", value: "json")])
        let (body, status) = try await http.successfulResponse(to: request("GET", url))
        guard let answer = try? JSONDecoder().decode(CapabilitiesResponse.self, from: body) else {
            throw .unexpectedResponse(status)
        }
        guard let push = answer.ocs.data.capabilities.push, push.type.contains("files"),
              let endpoint = URL(string: push.endpoints.websocket), mayReceivePassword(endpoint)
        else { return nil }
        return endpoint
    }

    // The app password goes there: only to the account's own host and port, and encrypted unless it stays on this Mac.
    private func mayReceivePassword(_ endpoint: URL) -> Bool {
        let scheme = endpoint.scheme?.lowercased()
        let isLocal = scheme == "ws" && server.scheme == "http" && ServerAddress.isLoopback(endpoint.host() ?? "")
        guard scheme == "wss" || isLocal, endpoint.user() == nil, endpoint.password() == nil,
              let host = endpoint.host()?.lowercased(), host == server.host()?.lowercased()
        else { return false }
        let port = endpoint.port ?? (scheme == "wss" ? 443 : 80)
        return port == server.port ?? (server.scheme == "https" ? 443 : 80)
    }

    /// What others shared with the user. Entries that cannot be shown are left out.
    public func sharedWithMe(userID: String) async throws(ServerError) -> [SharedItem] {
        let url = server.appending(path: "ocs/v2.php/apps/files_sharing/api/v1/shares")
            .appending(queryItems: [URLQueryItem(name: "shared_with_me", value: "true"), URLQueryItem(name: "format", value: "json")])
        let (body, status) = try await http.successfulResponse(to: request("GET", url))
        guard let answer = try? JSONDecoder().decode(SharesResponse.self, from: body) else {
            throw .unexpectedResponse(status)
        }
        return answer.ocs.data.compactMap(\.item).filter { $0.ownerID != userID }
    }

    /// The identifiers of the shares the user has not accepted yet.
    public func pendingShares() async throws(ServerError) -> Set<String> {
        let url = server.appending(path: "ocs/v2.php/apps/files_sharing/api/v1/shares/pending")
            .appending(queryItems: [URLQueryItem(name: "format", value: "json")])
        let body: Data, status: Int
        do {
            (body, status) = try await http.successfulResponse(to: request("GET", url))
        } catch {
            if error == .unexpectedResponse(404) { return [] }
            throw error
        }
        guard let answer = try? JSONDecoder().decode(SharesResponse.self, from: body) else {
            throw .unexpectedResponse(status)
        }
        return Set(answer.ocs.data.compactMap(\.id))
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

    private struct CapabilitiesResponse: Decodable {
        struct OCS: Decodable {
            struct Content: Decodable {
                let capabilities: Capabilities
            }

            let data: Content
        }

        struct Capabilities: Decodable {
            enum CodingKeys: String, CodingKey { case push = "notify_push" }

            let push: Push?

            // A form that is not understood counts as no push, and is not asked again and again.
            init(from decoder: any Decoder) throws {
                push = try? decoder.container(keyedBy: CodingKeys.self).decode(Push.self, forKey: .push)
            }
        }

        struct Push: Decodable {
            struct Endpoints: Decodable {
                let websocket: String
            }

            let type: [String]
            let endpoints: Endpoints
        }

        let ocs: OCS
    }

    private struct SharesResponse: Decodable {
        struct OCS: Decodable {
            let data: [Entry]
        }

        // One entry of an unknown form must not hide the others.
        struct Entry: Decodable {
            enum CodingKeys: String, CodingKey {
                case id
                case owner = "uid_owner"
                case ownerName = "displayname_owner"
                case path = "file_target"
                case file = "file_source"
            }

            let id: String?
            let item: SharedItem?

            init(from decoder: any Decoder) throws {
                let values = try? decoder.container(keyedBy: CodingKeys.self)
                id = try? values?.decode(Identifier.self, forKey: .id).text
                guard let values, let id,
                      let owner = try? values.decode(String.self, forKey: .owner),
                      let path = try? values.decode(String.self, forKey: .path)
                else {
                    item = nil
                    return
                }
                let parts = path.split(separator: "/")
                guard !parts.isEmpty, !parts.contains("..") else {
                    item = nil
                    return
                }
                item = SharedItem(
                    id: id, ownerID: owner, ownerName: (try? values.decode(String.self, forKey: .ownerName)) ?? owner,
                    path: path, fileID: (try? values.decode(Identifier.self, forKey: .file).text) ?? ""
                )
            }
        }

        let ocs: OCS
    }

    /// Sent as a number or as text.
    private struct Identifier: Decodable {
        let text: String

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let number = try? value.decode(Int.self) {
                text = String(number)
            } else {
                text = try value.decode(String.self)
            }
        }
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
