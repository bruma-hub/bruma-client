// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

struct ServerAddressTests {
    @Test(arguments: [
        ("cloud.example.com", "https://cloud.example.com"),
        (" https://cloud.example.com/ ", "https://cloud.example.com"),
        ("https://example.com/nextcloud/index.php/", "https://example.com/nextcloud"),
        ("cloud.example.com:8443", "https://cloud.example.com:8443"),
        ("http://127.0.0.1:18080", "http://127.0.0.1:18080"),
        ("http://localhost:18080", "http://localhost:18080"),
        ("https://example.com/nextcloud/index.php/apps/files/files?dir=/", "https://example.com/nextcloud"),
        ("https://example.com/nextcloud/index.php/login", "https://example.com/nextcloud"),
        ("https://cloud.example.com/apps/files/", "https://cloud.example.com"),
        ("https://example.com/nextcloud/login?redirect_url=/x", "https://example.com/nextcloud"),
        ("https://example.com/myapps/logins", "https://example.com/myapps/logins"),
        ("https://Cloud.Example.com:443/", "https://cloud.example.com"),
        ("HTTPS://Example.COM:8443/NextCloud/", "https://example.com:8443/NextCloud"),
        ("http://LocalHost:80", "http://localhost"),
        ("https://cloud.example.com:80", "https://cloud.example.com:80"),
    ])
    func normalizes(input: String, expected: String) throws {
        #expect(try ServerAddress.parse(input).absoluteString == expected)
    }

    @Test func refusesPlainHTTPToAnotherMachine() {
        #expect(throws: ServerAddressError.notSecure) { try ServerAddress.parse("http://cloud.example.com") }
    }

    @Test(arguments: ["", "ftp://x", "https://", "https://user:pw@host"])
    func refusesInvalidAddresses(input: String) {
        #expect(throws: ServerAddressError.invalid) { try ServerAddress.parse(input) }
    }
}
