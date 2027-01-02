// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Testing

struct ServerHoldTests {
    private let server = URL(string: "https://cloud.example.com")!
    private static let unsigned = #"<?xml version="1.0"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>OCA\TermsOfService\TermsNotSignedException</s:exception></d:error>"#

    private func answer(_ response: StubHTTPClient.Response) async -> ServerError? {
        let api = ServerAPI(server: server, loginName: "ana", password: "secret", http: StubHTTPClient([response]))
        do throws(ServerError) {
            _ = try await api.rootFolder(userID: "ana")
            return nil
        } catch {
            return error
        }
    }

    @Test func unacceptedTermsAreNotTakenForAMissingPermission() async {
        #expect(await answer(.status(403, Self.unsigned)) == .termsRequired)
        #expect(await answer(.status(403, #"<d:error xmlns:d="DAV:"/>"#)) == .unexpectedResponse(403))
        #expect(await answer(.failure(.unreachable)) == .unreachable)
    }

    private static let statuses: [(Int, String, Int?)] = [
        (200, #"{"installed":true,"versionstring":"19.0.13"}"#, 19),
        (200, #"{"installed":true,"versionstring":"20.0.0"}"#, nil),
        (200, #"{"installed":true,"versionstring":"32.0.1"}"#, nil),
        (200, "<html>", nil),
        (404, "", nil),
    ]

    @Test(arguments: statuses)
    func onlyAnOlderVersionTheServerNamesIsRefused(status: Int, body: String, refused: Int?) async {
        let api = ServerAPI(server: server, loginName: "ana", password: "secret", http: StubHTTPClient([.status(404)], status: .status(status, body)))
        var error: ServerError?
        do throws(ServerError) { try await api.requireSupportedVersion() } catch let failure { error = failure }

        #expect(error == refused.map { .unsupportedVersion($0) })
    }

    private static let termsAnswers: [(Int, String, TermsState)] = [
        (200, #"{"ocs":{"data":{"hasSigned":false}}}"#, .open),
        (200, #"{"ocs":{"data":{"hasSigned":true}}}"#, .signed),
        (404, "", .signed),
        (200, "<html>", .unknown),
        (503, "", .unknown),
    ]

    @Test(arguments: termsAnswers)
    func theTermsAreAskedForThemselves(status: Int, body: String, state: TermsState) async throws {
        let api = ServerAPI(server: server, loginName: "ana", password: "secret", http: StubHTTPClient([.status(status, body)]))

        #expect(try await api.termsState() == state)
    }

    @Test func aLimitOnEitherQuestionIsNoAnswer() async {
        let api = ServerAPI(server: server, loginName: "ana", password: "secret", http: StubHTTPClient([.status(429)], status: .status(429)))

        await #expect(throws: ServerError.throttled(retryAfter: nil)) { try await api.termsState() }
        await #expect(throws: ServerError.throttled(retryAfter: nil)) { try await api.requireSupportedVersion() }
    }

    @Test func theStateSaysWhichOfTheTwoItIs() {
        let terms = AccountStatus(isFolderEnabled: true, serverError: .termsRequired, engine: .idle)
        let version = AccountStatus(isFolderEnabled: true, serverError: .unsupportedVersion(19), engine: .idle)

        #expect(SyncState.of(terms) == .termsRequired)
        #expect(SyncState.of(version) == .serverUnsupported(19))
        #expect(terms.isWaitingForServer && version.isWaitingForServer)
        #expect(StatusText.title(.termsRequired) == "Terms of Service")
        #expect(StatusText.title(.serverUnsupported(19)) == "Server Not Supported")
        var context = StatusText.Context()
        context.server = "cloud.example.com"
        #expect(StatusText.detail(.serverUnsupported(19), progress: nil, context: context) == "cloud.example.com runs Nextcloud 19. Bruma needs Nextcloud 20 or later.")
        #expect(AccountButton.offered(in: .termsRequired) == [.reviewTerms])
        #expect(AccountButton.offered(in: .serverUnsupported(19)).isEmpty)
    }

    @Test func needsAttentionOffersTheTerms() throws {
        var account = AccountActivity(id: UUID(), name: "Ana")
        account.serverHold = .termsRequired

        let row = try #require(ActivityRow.rows(of: [account]).first)

        #expect(row.section == .needsAttention)
        #expect(row.buttons.map(\.action) == [.reviewTerms])
        #expect(row.buttons.map(\.title) == ["Review Terms…"])
    }

    @MainActor @Test func signingInSaysThatTheVersionIsNotSupported() async {
        let http = StubHTTPClient([LoginFlowTests.started()], status: .status(200, #"{"versionstring":"19.0.0"}"#))
        var opened: [URL] = []
        let model = AddAccountModel(flow: LoginFlow(http: http), open: { opened.append($0) })
        model.prepare(server: nil) { _ in UUID() }
        model.address = "cloud.example.com"
        model.submit()

        for _ in 0 ..< 500 where model.message == nil { try? await Task.sleep(for: .milliseconds(4)) }

        #expect(model.message == "This server runs Nextcloud 19. Bruma needs Nextcloud 20 or later.")
        #expect(opened.isEmpty)
    }
}
