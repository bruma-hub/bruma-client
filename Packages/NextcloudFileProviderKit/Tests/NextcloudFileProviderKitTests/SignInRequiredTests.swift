//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import os
import TestInterface
import Testing

/// After the server rejected the password the account stays, and what was to be transferred waits for the sign-in.
@Suite(.timeLimit(.minutes(5)))
struct SignInRequiredTests {
    /// Sent at once, and in chunks.
    @Test(arguments: [nil, 4])
    func aPendingUploadWaitsForTheSignInAndThenGoesUp(chunkSize: Int?) async throws {
        let fixture = UnknownItemFixture(chunkSize: chunkSize)
        defer { fixture.server.stop() }
        try await fixture.recordItems()
        _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
        let puts = AsyncStream<Void>.makeStream()
        fixture.server.answer { request in
            guard request.method == "PUT" else { return nil }
            puts.continuation.yield()
            return .unanswered
        }
        async let underWay = fixture.createNew()
        _ = try await nextTestValue(from: puts.stream)

        fixture.provider.removeAccountConfig()

        let cutOff = try await underWay
        #expect((cutOff as? NSFileProviderError)?.code == .notAuthenticated)
        let offeredMeanwhile = try await fixture.createNew()
        #expect((offeredMeanwhile as? NSFileProviderError)?.code == .notAuthenticated)

        fixture.server.answer(with: nil)
        fixture.server.installSession()
        let refusal = fixture.provider.publishAccount(fixture.server.account, generation: fixture.provider.setupGeneration, userAgent: "FileProvider-test", isSaved: true)
        try #require(refusal == nil)
        fixture.provider.dbManager = fixture.manager

        #expect(try await fixture.createNew() == nil)
        #expect(fixture.server.files(in: "Folder")["New.txt"] == fixture.edit)
    }

    @Test func aRejectedPasswordDuringAHoldEndsAsASignInAndLiftsTheHold() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.server.stop() }
        try await fixture.recordItems()
        fixture.provider.setServerHold(.unsupportedVersion)
        fixture.server.forgetRequests()

        fixture.provider.removeAccountConfig()
        let offered = try await fixture.createNew()

        #expect((offered as? NSFileProviderError)?.code == .notAuthenticated)
        #expect(fixture.provider.serverHold == nil)
        #expect(fixture.server.requests.isEmpty)
    }

    @Test func aRequestHeldAndSignedOutIsRefusedAsALogin() async {
        let server = DAVServerMock()
        defer { server.stop() }
        let requests = RunningRequests()
        requests.signOut()
        let remote = RateLimitedRemote(server.kit, limit: RateLimit(), requests: requests, gate: ServerGate(isHeld: { true }))

        let deletion = await remote.delete(remotePath: server.account.davFilesUrl + "/file", account: server.account, options: .init(), taskHandler: { _ in }).error
        let shares = await remote.sendOCS(TermsAnswer.request, account: server.account)

        #expect(deletion.isRefusedLogin && !deletion.isAmbiguousCreateResponse)
        #expect(shares.status == 401)
        #expect(server.requests.isEmpty)
    }

    /// Whether the sign-out comes before the 403 or while the terms are asked about, and whatever they would say.
    @Test(arguments: [false, true], [false, true])
    func aRefusalMetBySigningOutIsNeitherOneOfTheTermsNorOfPermissions(whileAsking: Bool, areOpen: Bool) async {
        let server = DAVServerMock()
        defer { server.stop() }
        let requests = RunningRequests()
        server.answer { _ in
            if !whileAsking { requests.signOut() }
            return DAVServerMock.Reply(status: 403)
        }
        let gate = ServerGate(isRefusedForTerms: {
            if whileAsking { requests.signOut() }
            return areOpen
        })
        let remote = RateLimitedRemote(server.kit, limit: RateLimit(), requests: requests, gate: gate)

        let error = await remote.delete(remotePath: server.account.davFilesUrl + "/file", account: server.account, options: .init(), taskHandler: { _ in }).error

        #expect(error.isRefusedLogin && !error.isAmbiguousCreateResponse)
    }

    @Test func aRequestCutOffBySigningOutIsNotAskedAboutTheTerms() async {
        let server = DAVServerMock()
        defer { server.stop() }
        let requests = RunningRequests()
        server.answer { _ in
            requests.signOut()
            return .offline
        }
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let gate = ServerGate(isRefusedForTerms: {
            asked.withLock { $0 += 1 }
            return true
        })
        let remote = RateLimitedRemote(server.kit, limit: RateLimit(), requests: requests, gate: gate)

        let error = await remote.delete(remotePath: server.account.davFilesUrl + "/file", account: server.account, options: .init(), taskHandler: { _ in }).error

        #expect(error.isRefusedLogin && error.isAmbiguousCreateResponse)
        #expect(asked.withLock { $0 } == 0)
    }
}
