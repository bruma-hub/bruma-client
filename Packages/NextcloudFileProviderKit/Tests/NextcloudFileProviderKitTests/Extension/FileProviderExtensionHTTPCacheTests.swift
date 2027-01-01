//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
@testable import NextcloudKit
import Testing

///
/// Nothing about a request is kept on disk. The account setup tests cover the cache after `setup`.
///
@Suite("HTTP cache")
struct FileProviderExtensionHTTPCacheTests {
    @Test func creatingAnExtensionDisablesTheSharedCache() {
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "HTTP cache test")
        let provider = FileProviderExtension(domain: domain, ncKit: NextcloudKit())
        defer { provider.invalidate() }

        #expect(URLCache.shared.diskCapacity == 0)
        #expect(URLCache.shared.memoryCapacity == 0)
    }

    @Test func disablingTheCacheErasesStoredResponses() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 10_000_000, directory: directory)
        let url = try #require(URL(string: "https://cloud.example/thumbnail"))
        var request = URLRequest(url: url)
        request.setValue("Basic secret", forHTTPHeaderField: "Authorization")
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=3600"]
        ))
        cache.storeCachedResponse(CachedURLResponse(response: response, data: Data("image".utf8)), for: request)
        try #require(cache.cachedResponse(for: request) != nil)

        FileProviderExtension.disableHTTPCache(replacing: cache)

        // The cache erases in the background.
        for _ in 0 ..< 1200 where cache.cachedResponse(for: request) != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(cache.cachedResponse(for: request) == nil)
        #expect(URLCache.shared.diskCapacity == 0)
        #expect(URLCache.shared.memoryCapacity == 0)
    }
}
