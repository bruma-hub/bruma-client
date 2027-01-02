//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderXPC
import os
import Testing
import UniformTypeIdentifiers

private let reportID = UnknownItemFixture.identifier(42)
private let folderID = UnknownItemFixture.identifier(41)

/// An extension with a recorded `Folder/Report.txt`, on a server which refuses every change with the status 403.
private struct Refusing: Sendable {
    let fixture: UnknownItemFixture
    /// Answers about the terms in place of the usual one.
    let termsReply = OSAllocatedUnfairLock<DAVServerMock.Reply?>(initialState: nil)
    /// What the server answers about its terms; nil for a server without the app for them.
    private let hasSigned = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    /// One value per look of the extension at the terms after the first.
    let looks = AsyncStream<Void>.makeStream()
    private let turns = AsyncStream<Void>.makeStream()
    private let suite: String

    init(hasSigned signed: Bool?) async throws {
        suite = "com.nextcloud.ServerHoldTests.\(UUID().uuidString)"
        fixture = UnknownItemFixture(globalDefaults: try #require(UserDefaults(suiteName: suite)))
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: folderID, downloaded: nil, visitedDirectory: true), (ocId: reportID, downloaded: true, visitedDirectory: nil)])
        _ = await fixture.server.kit.currentCapabilities(account: fixture.server.account)
        hasSigned.withLock { $0 = signed }
        let (looked, turns) = (looks.continuation, turns.stream)
        fixture.provider.waitBeforeTermsCheck = {
            looked.yield()
            var iterator = turns.makeAsyncIterator()
            _ = await iterator.next()
        }
        answer(refusesChanges: true)
        server.forgetRequests()
    }

    var provider: FileProviderExtension { fixture.provider }
    var server: DAVServerMock { fixture.server }

    func answer(refusesChanges: Bool) {
        server.answer { [hasSigned, termsReply] request in
            if request.path.hasSuffix("apps/terms_of_service/terms") {
                if let reply = termsReply.withLock({ $0 }) { return reply }
                guard let signed = hasSigned.withLock({ $0 }) else { return .page(404) }
                return DAVServerMock.Reply(status: 200, body: Data(#"{"ocs":{"data":{"hasSigned":\#(signed)}}}"#.utf8))
            }
            return refusesChanges && ["PUT", "DELETE"].contains(request.method) ? DAVServerMock.Reply(status: 403) : nil
        }
    }

    func accept() {
        hasSigned.withLock { $0 = true }
        answer(refusesChanges: false)
    }

    /// Lets the next look at the terms happen.
    func pass() { turns.continuation.yield() }

    var questionsAboutTerms: Int { server.requests.filter { $0.path.hasSuffix("apps/terms_of_service/terms") }.count }

    /// As the app which saw nothing of the terms.
    func appReleases() async {
        await withCheckedContinuation { continuation in
            provider.setServerHold(nil, completionHandler: { continuation.resume() })
        }
    }

    func deleteAtOnce(_ count: Int) async -> [Int] {
        let (provider, account) = (provider, server.account)
        return await withTaskGroup(of: Int.self) { group in
            for number in 0 ..< count {
                group.addTask {
                    await provider.remote.delete(remotePath: account.davFilesUrl + "/\(number).txt", account: account, options: .init(), taskHandler: { _ in }).error.errorCode
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
    }

    func finish() {
        fixture.finish()
        fixture.globalDefaults.removePersistentDomain(forName: suite)
    }

    func edit() async throws -> (any Error)? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("edited here".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return await UnknownItemFixture.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(reportID, "Report.txt", in: .init(folderID), contentType: .plainText),
                baseVersion: .init(contentVersion: Data("v1".utf8), metadataVersion: Data()),
                changedFields: [.contents], contents: url, request: NSFileProviderRequest()
            ) { answer($3) }
        }
    }

    func questions() async throws -> Int {
        let actions: PendingActions? = await UnknownItemFixture.waitForAnswer { answer in provider.getPendingActions { answer($0) } }
        return try #require(actions).questions.count
    }

    func failures() throws -> [OpenFailure] {
        try provider.failureLog.list().failures
    }
}

private func code(_ error: (any Error)?) -> NSFileProviderError.Code? {
    (error as? NSFileProviderError)?.code
}

@Suite("Holding back for the server", .timeLimit(.minutes(5)))
struct ServerHoldTests {
    @Test func aRefusalWhileNewTermsWaitHoldsTheAccountAndAsksNothing() async throws {
        let refusing = try await Refusing(hasSigned: false)
        defer { refusing.finish() }

        #expect(try await code(refusing.edit()) == .serverUnreachable)
        #expect(refusing.provider.serverHold == .terms)
        #expect(try await refusing.questions() == 0)
        #expect(try refusing.failures().allSatisfy { $0.kind == .serverUnreachable })

        refusing.server.forgetRequests()
        #expect(try await code(refusing.edit()) == .serverUnreachable)
        #expect(refusing.server.requests.isEmpty)
    }

    @Test(arguments: [true, nil] as [Bool?])
    func aRefusalWithoutUnacceptedTermsIsOneAboutPermissions(hasSigned: Bool?) async throws {
        let refusing = try await Refusing(hasSigned: hasSigned)
        defer { refusing.finish() }

        #expect(try await code(refusing.edit()) == .cannotSynchronize)
        #expect(refusing.provider.serverHold == nil)
        #expect(try await refusing.questions() == 1)
    }

    @Test func theHoldEndsByItselfOnceTheTermsAreAccepted() async throws {
        let refusing = try await Refusing(hasSigned: false)
        defer { refusing.finish() }
        var looks = refusing.looks.stream.makeAsyncIterator()
        _ = try await refusing.edit()
        _ = await looks.next()
        refusing.server.forgetRequests()

        refusing.pass()
        _ = await looks.next()
        #expect(refusing.provider.serverHold == .terms)
        #expect(refusing.server.requests.count == 1)

        refusing.accept()
        refusing.pass()
        while refusing.provider.serverHold != nil || refusing.provider.runningOperations.isHolding {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await refusing.edit() == nil)
    }

    @Test func questionsAskedBeforeTheCauseWasKnownAreWithdrawn() async throws {
        let refusing = try await Refusing(hasSigned: true)
        defer { refusing.finish() }
        _ = try await refusing.edit()
        #expect(try await refusing.questions() == 1)

        refusing.provider.setServerHold(.terms)

        #expect(try await refusing.questions() == 0)
        #expect(try refusing.failures().isEmpty)
        refusing.accept()
        refusing.provider.setServerHold(nil)
        #expect(try await refusing.edit() == nil)
    }

    @Test func anUnsupportedVersionSendsNothing() async throws {
        let refusing = try await Refusing(hasSigned: nil)
        defer { refusing.finish() }

        refusing.provider.setServerHold("unsupportedVersion", completionHandler: nil)

        #expect(try await code(refusing.edit()) == .serverUnreachable)
        #expect(refusing.server.requests.isEmpty)
        #expect(try await refusing.questions() == 0)
    }

    @Test func resumingAPauseDoesNotEndTheHold() async throws {
        let refusing = try await Refusing(hasSigned: nil)
        defer { refusing.finish() }

        refusing.provider.setServerHold(.unsupportedVersion)
        refusing.provider.setSyncPaused(true)
        refusing.provider.setSyncPaused(false)

        #expect(refusing.provider.blockSync)
        #expect(refusing.provider.runningOperations.isHolding)
    }

    @Test func theHoldIsStillThereAfterARestart() async throws {
        let refusing = try await Refusing(hasSigned: nil)
        defer { refusing.finish() }
        refusing.provider.setServerHold(.unsupportedVersion)
        let domain = refusing.provider.domain

        let restarted = FileProviderExtension(domain: domain, ncKit: refusing.server.kit, globalDefaults: refusing.fixture.globalDefaults)

        #expect(restarted.serverHold == .unsupportedVersion)
        restarted.setServerHold(nil)
        #expect(restarted.serverHold == nil)
    }

    @Test(arguments: [(false, -2004), (true, 403)])
    func manyRefusalsAtOnceAskAboutTheTermsOnce(hasSigned: Bool, code: Int) async throws {
        let refusing = try await Refusing(hasSigned: hasSigned)
        defer { refusing.finish() }

        #expect(await refusing.deleteAtOnce(20).allSatisfy { $0 == code })
        #expect(refusing.questionsAboutTerms == 1)
        _ = await refusing.deleteAtOnce(1)
        #expect(refusing.questionsAboutTerms == 1)
    }

    @Test(arguments: [429, 503])
    func aQuestionWithoutAnAnswerLeavesTheRefusalAboutPermissions(status: Int) async throws {
        let refusing = try await Refusing(hasSigned: nil)
        defer { refusing.finish() }
        refusing.termsReply.withLock { $0 = .page(status) }

        #expect(try await code(refusing.edit()) == .cannotSynchronize)
        #expect(refusing.provider.serverHold == nil)
        #expect(try await refusing.questions() == 1)
        #expect(refusing.provider.remote.isWaiting(refusing.server.account) == (status == 429))
    }

    @Test(arguments: [DAVServerMock.Reply(status: 200, body: Data("<html>".utf8)), .page(401), .page(403), .page(503)])
    func anAnswerWhichSaysNothingDoesNotEndTheHold(reply: DAVServerMock.Reply) async throws {
        let refusing = try await Refusing(hasSigned: false)
        defer { refusing.finish() }
        _ = try await refusing.edit()
        refusing.termsReply.withLock { $0 = reply }

        await refusing.appReleases()

        #expect(refusing.provider.serverHold == .terms)
    }

    @Test func theAppCannotEndTheHoldWhileTheTermsAreOpen() async throws {
        let refusing = try await Refusing(hasSigned: false)
        defer { refusing.finish() }
        _ = try await refusing.edit()

        await refusing.appReleases()
        #expect(refusing.provider.serverHold == .terms)

        refusing.accept()
        await refusing.appReleases()
        #expect(refusing.provider.serverHold == nil)
    }

    @Test func theAppIsToldOfTermsWhichTheExtensionNotices() async throws {
        let refusing = try await Refusing(hasSigned: false)
        defer { refusing.finish() }
        let app = HoldCapturingApp()
        refusing.provider.app = app

        _ = try await refusing.edit()

        #expect(app.holds.withLock { $0 } == ["terms"])
    }

    @Test func termsDoNotReplaceAHoldForTheVersion() async throws {
        let refusing = try await Refusing(hasSigned: false)
        defer { refusing.finish() }
        refusing.provider.setServerHold(.unsupportedVersion)

        #expect(await refusing.provider.serverGate.isRefusedForTerms())
        #expect(refusing.provider.serverHold == .unsupportedVersion)
    }
}

private final class HoldCapturingApp: SyncStatusCapturingAppProxy, @unchecked Sendable {
    let holds = OSAllocatedUnfairLock(initialState: [String]())

    @objc(reportServerHold:forDomainIdentifier:)
    func reportServerHold(_ reason: String, forDomainIdentifier _: String) {
        holds.withLock { $0.append(reason) }
    }
}
