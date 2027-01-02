//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit
@testable import NextcloudFileProviderKit
import Testing

@Suite(.timeLimit(.minutes(5)))
struct RateLimitTests {
    private static let waits: [(String?, TimeInterval?)] = [
        ("120", 120),
        (" 5 ", 5),
        ("86400", 600),
        // 90 seconds after the time of the test.
        ("Fri, 15 Jan 2027 08:01:30 GMT", 90),
        ("Fri, 15 Jan 2027 07:00:00 GMT", nil),
        ("0", nil),
        ("-3", nil),
        ("soon", nil),
        (nil, nil),
    ]

    @Test(arguments: waits)
    func theServerSaysHowLongInSecondsOrAsADate(header: String?, wait: TimeInterval?) {
        #expect(RateLimit.wait(retryAfter: header, now: Date(timeIntervalSince1970: 1_800_000_000)) == wait)
    }

    @Test func theTimeOfTheServerReplacesTheDefaultInEitherOrder() {
        let clock = TestClock()
        let limit = RateLimit(now: { clock.now })
        let first = "https://first.example.invalid"
        let second = "https://second.example.invalid"

        limit.note(first, retryAfter: nil)
        limit.note(first, retryAfter: "5")
        limit.note(second, retryAfter: "5")
        limit.note(second, retryAfter: nil)
        clock.advance(6)

        #expect(!limit.isWaiting(for: first))
        #expect(!limit.isWaiting(for: second))
    }

    private func list(_ remote: RateLimitedRemote, _ server: DAVServerMock) async -> NKError {
        await remote.enumerate(
            remotePath: server.account.davFilesUrl + "/", depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil,
            account: server.account, options: .init(), taskHandler: { _ in }
        ).error
    }

    private static let refusals: [([String: String], TimeInterval)] = [(["Retry-After": "120"], 120), ([:], 60)]

    @Test(arguments: refusals)
    func nothingIsSentUntilTheWaitIsOver(headers: [String: String], wait: TimeInterval) async {
        let server = DAVServerMock()
        defer { server.stop() }
        let clock = TestClock()
        let remote = RateLimitedRemote(server.kit, limit: RateLimit(now: { clock.now }))
        server.answer { _ in DAVServerMock.Reply(status: 429, headers: headers) }
        #expect(await list(remote, server).errorCode == 429)
        server.answer(with: nil)
        server.forgetRequests()

        clock.advance(wait - 1)
        let refused = await list(remote, server)
        let deletion = await remote.delete(remotePath: server.account.davFilesUrl + "/file", account: server.account, options: .init(), taskHandler: { _ in })
        let thumbnail = await remote.downloadThumbnail(url: URL(fileURLWithPath: "/thumbnail"), account: server.account, options: .init(), taskHandler: { _ in })
        let attempt = await remote.tryAuthenticationAttempt(account: server.account, options: .init(), taskHandler: { _ in })

        #expect(server.requests.isEmpty)
        #expect(refused.errorCode == 429)
        #expect(deletion.error.errorCode == 429)
        #expect(thumbnail.error.errorCode == 429)
        #expect(!refused.isRefusedLogin && !refused.isUnauthenticatedError)
        #expect(attempt == .connectionError)

        clock.advance(2)
        #expect(await list(remote, server) == .success)
        #expect(server.requests.count == 1)
    }

    /// NextcloudKit returns no headers for a move, so the time comes from the task of the request.
    @Test(arguments: ["MOVE", "MKCOL"])
    func theTimeOfAnAnswerWithoutReturnedHeadersIsUsed(method: String) async {
        let server = DAVServerMock()
        defer { server.stop() }
        let clock = TestClock()
        let limit = RateLimit(now: { clock.now })
        let remote = RateLimitedRemote(server.kit, limit: limit)
        server.answer { _ in DAVServerMock.Reply(status: 429, headers: ["Retry-After": "300"]) }
        let folder = server.account.davFilesUrl + "/New"

        let error = if method == "MOVE" {
            await remote.move(
                remotePathSource: folder, remotePathDestination: folder + "2", overwrite: false, account: server.account, options: .init(), taskHandler: { _ in }
            ).error
        } else {
            await remote.createFolder(remotePath: folder, account: server.account, options: .init(), taskHandler: { _ in }).error
        }

        #expect(error.errorCode == 429)
        clock.advance(299)
        #expect(limit.isWaiting(for: server.account.serverUrl))
        clock.advance(2)
        #expect(!limit.isWaiting(for: server.account.serverUrl))
    }

    @Test func aWaitNotedBeforeTheClockWasSetBackEnds() {
        let clock = TestClock()
        let limit = RateLimit(now: { clock.now })
        limit.note("https://cloud.example.invalid", retryAfter: "600")

        clock.advance(-86400)

        #expect(!limit.isWaiting(for: "https://cloud.example.invalid"))
    }
}
