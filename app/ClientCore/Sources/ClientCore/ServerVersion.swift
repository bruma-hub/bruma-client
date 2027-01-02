// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum ServerVersion {
    /// The oldest major version Bruma syncs with.
    public static let oldestSupported = 20
}

private struct ServerStatus: Decodable {
    let versionstring: String
}

extension HTTPClient {
    /// Refuses only what the server clearly says.
    ///
    /// - Returns: Whether the server named a version; false for an answer which says nothing.
    @discardableResult
    func requireSupportedVersion(of server: URL) async throws(ServerError) -> Bool {
        let (body, response) = try await send(URLRequest(url: server.appending(path: "status.php")))
        if response.statusCode == 429 { throw ServerError(response: response) }
        guard response.statusCode == 200,
              let version = try? JSONDecoder().decode(ServerStatus.self, from: body).versionstring,
              let major = Int(version.prefix { $0 != "." })
        else { return false }
        guard major >= ServerVersion.oldestSupported else { throw .unsupportedVersion(major) }
        return true
    }
}
