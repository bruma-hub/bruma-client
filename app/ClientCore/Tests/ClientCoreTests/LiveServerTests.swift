// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

private let environment = ProcessInfo.processInfo.environment

@Suite(.enabled(if: ["TEST_SERVER", "TEST_LOGIN", "TEST_PASSWORD"].allSatisfy { environment[$0] != nil }))
struct LiveServerTests {
    let http = URLSessionHTTPClient(userAgent: "ClientCoreTests")

    // One test because revoking the password has to come last.
    @Test func readsTheAccountAndRevokesItsPassword() async throws {
        let server = try ServerAddress.parse(#require(environment["TEST_SERVER"]))
        let login = try #require(environment["TEST_LOGIN"])
        let password = try #require(environment["TEST_PASSWORD"])
        let api = ServerAPI(server: server, loginName: login, password: password, http: http)

        let user = try await api.currentUser()
        #expect(user.id == "admin")

        let before = try await api.rootFolder(userID: user.id).etag
        var file = URLRequest(url: server.appending(path: "remote.php/dav/files/\(user.id)/etag-test-\(UUID().uuidString).txt"))
        file.setValue("Basic " + Data("\(login):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        file.httpMethod = "PUT"
        file.httpBody = Data("test".utf8)
        #expect(try await http.send(file).1.statusCode == 201)
        let after = try await api.rootFolder(userID: user.id).etag
        file.httpMethod = "DELETE"
        file.httpBody = nil
        #expect(try await http.send(file).1.statusCode == 204)
        #expect(before != after)

        try await api.revokePassword()
        await #expect(throws: ServerError.unauthorized) { try await api.currentUser() }
    }

    @Test func startsASignIn() async throws {
        let server = try ServerAddress.parse(#require(environment["TEST_SERVER"]))

        let session = try await LoginFlow(http: http).start(server: server)

        #expect(session.loginURL.host() == server.host())
    }
}
