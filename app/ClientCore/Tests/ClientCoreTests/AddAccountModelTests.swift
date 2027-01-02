// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Synchronization
import Testing

@MainActor @Suite(.timeLimit(.minutes(1)))
struct AddAccountModelTests {
    private final class Browser {
        var opened: [URL] = []
    }

    private let browser = Browser()

    private func makeModel(
        _ responses: [StubHTTPClient.Response],
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        finish: @escaping @MainActor (LoginResult) async throws -> UUID = { _ in UUID() }
    ) -> AddAccountModel {
        let model = AddAccountModel(
            flow: LoginFlow(http: StubHTTPClient(responses), pollInterval: .milliseconds(5)),
            open: { [browser] in browser.opened.append($0) }, sleep: sleep
        )
        model.prepare(server: nil, finish: finish)
        model.address = "cloud.example.com/nextcloud"
        return model
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0 ..< 500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(4))
        }
        return condition()
    }

    @Test func signsInThroughTheBrowser() async {
        let id = UUID()
        let model = makeModel([LoginFlowTests.started(), LoginFlowTests.signedIn()], finish: { _ in id })
        model.submit()
        #expect(model.phase == .browser)
        #expect(await eventually { model.phase == .added(id) })
        #expect(browser.opened.count == 1)
        model.openBrowserAgain()
        #expect(browser.opened.count == 1)
    }

    @Test func opensTheBrowserAgainWhileItWaits() async {
        let model = makeModel([LoginFlowTests.started(), .status(404)])
        model.submit()
        #expect(await eventually { model.canOpenBrowser })
        model.openBrowserAgain()
        #expect(browser.opened.count == 2)
        model.cancel()
        #expect(model.phase == .address)
        #expect(model.message == nil)
    }

    @Test func saysUnderTheFieldWhatIsWrong() async {
        let model = makeModel([.failure(.unreachable)])
        model.address = "http://cloud.example.com"
        model.submit()
        #expect(model.phase == .address)
        #expect(model.message == "Use an address that begins with https://.")
        model.address = "cloud.example.com"
        model.submit()
        #expect(await eventually { model.message == "The server could not be reached. Check the address and your connection." })
        #expect(model.phase == .address)
    }

    @Test func saysThatTheServerLimitsAttempts() async {
        let refused = makeModel([.status(429)])
        refused.submit()
        #expect(await eventually { refused.message == "The server is limiting sign-in attempts. Wait a few minutes, then try again." })

        let waiting = makeModel([LoginFlowTests.started(), .status(429)])
        waiting.submit()
        #expect(await eventually { waiting.isThrottled })
        #expect(waiting.phase == .browser)
        waiting.cancel()
        #expect(!waiting.isThrottled)
    }

    @Test func aSignInThatTakesTooLongEnds() async {
        let model = makeModel([LoginFlowTests.started(), .status(404)], sleep: { _ in })
        model.submit()
        #expect(await eventually { model.message == "The sign-in took too long. Start it again." })
        #expect(model.phase == .address)
    }

    @Test func aSignInThatEndsWhileTheServerLimitsAttemptsSaysThat() async {
        // The deadline passes only after the server has answered with the limit.
        let reached = Mutex(false)
        let model = makeModel([LoginFlowTests.started(), .status(429)], sleep: { duration in
            if duration == AddAccountModel.deadline {
                while !reached.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            } else {
                try await Task.sleep(for: duration)
            }
        })
        model.submit()
        #expect(await eventually { model.isThrottled })
        reached.withLock { $0 = true }
        #expect(await eventually { model.message == "The server is limiting sign-in attempts. Wait a few minutes, then try again." })
    }

    @Test func signingInAgainUsesTheServerAsItIsStored() async {
        let http = StubHTTPClient([.failure(.unreachable)])
        let model = AddAccountModel(flow: LoginFlow(http: http), open: { _ in })
        model.prepare(server: URL(string: "https://cloud.example.com/apps/nextcloud")!) { _ in UUID() }
        model.submit()
        #expect(await eventually { model.phase == .address })
        let request = await http.requests.first
        #expect(request?.url?.absoluteString == "https://cloud.example.com/apps/nextcloud/index.php/login/v2")
    }

    @Test func aCancellationTheUserDidNotAskForIsSaid() async {
        let model = makeModel([LoginFlowTests.started(), LoginFlowTests.signedIn()], finish: { _ in throw CancellationError() })
        model.submit()
        #expect(await eventually { model.message == "This did not work. Try again in a moment." })
        #expect(model.phase == .address)
    }

    @Test func theServerIsFixedWhenSigningInAgain() {
        let model = makeModel([])
        model.prepare(server: URL(string: "https://cloud.example.com")!) { _ in UUID() }
        #expect(model.isServerFixed)
        #expect(model.address == "https://cloud.example.com")
    }
}
