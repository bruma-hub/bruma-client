// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum ServerAddressError: Error {
    case invalid, notSecure
}

public enum ServerAddress {
    public static func parse(_ input: String) throws(ServerAddressError) -> URL {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Without "://" a host with a port would be read as a scheme.
        guard var components = URLComponents(string: address.contains("://") ? address : "https://" + address),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = components.host, !host.isEmpty, !host.contains(where: \.isWhitespace),
              components.user == nil, components.password == nil
        else { throw .invalid }
        guard scheme == "https" || isLoopback(host) else { throw .notSecure }

        // A typed address may be a page address copied from the browser.
        let segments = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        if let page = segments.firstIndex(of: "index.php")
            ?? segments.firstIndex(where: { $0 == "apps" || $0 == "login" }) {
            components.percentEncodedPath = segments[..<page].joined(separator: "/")
        }
        guard let url = baseAddress(components) else { throw .invalid }
        return url
    }

    static func baseAddress(_ components: URLComponents) -> URL? {
        var components = components
        components.query = nil
        components.fragment = nil
        // One spelling per server: accounts are matched by comparing these URLs.
        components.encodedHost = components.encodedHost?.lowercased()
        let defaultPorts = ["https": 443, "http": 80]
        if components.port == defaultPorts[components.scheme?.lowercased() ?? ""] { components.port = nil }
        components.scheme = components.scheme?.lowercased()
        while components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath.removeLast() }
        return components.url
    }

    static func isLoopback(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
    }
}
