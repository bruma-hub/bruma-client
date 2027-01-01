//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import os
import Testing

/// macOS never answers for an item in a trashed folder it cannot read.
private final class SilentAbout: Sendable {
    let silent: String
    let requests = OSAllocatedUnfairLock(initialState: 0)
    let answersNow = OSAllocatedUnfairLock(initialState: false)
    private let waiting = OSAllocatedUnfairLock<[CheckedContinuation<URL, any Error>]>(initialState: [])

    init(_ silent: String) { self.silent = silent }

    func locate(_ identifier: NSFileProviderItemIdentifier) async throws -> URL {
        requests.withLock { $0 += 1 }
        guard identifier.rawValue == silent else { throw NSFileProviderError(.noSuchItem) }
        guard !answersNow.withLock({ $0 }) else { return URL(filePath: "/found") }
        return try await withCheckedThrowingContinuation { continuation in waiting.withLock { $0.append(continuation) } }
    }

    func answer() {
        let all = waiting.withLock { waiting in defer { waiting = [] }; return waiting }
        all.forEach { $0.resume(returning: URL(filePath: "/found")) }
    }

    deinit { answer() }
}

/// The time limits of a locator, which end when the test says: at once, or never. How many were started tells how many wait.
private final class Limits: Sendable {
    private let over: Int
    private let started = OSAllocatedUnfairLock<[Duration]>(initialState: [])

    /// - Parameter over: How many of the first limits are over at once.
    init(over: Int) {
        self.over = over
    }

    /// The length of each limit which was started.
    var lengths: [Duration] {
        started.withLock { $0 }
    }

    func wait(_ length: Duration) async {
        let number = started.withLock { lengths in
            lengths.append(length)
            return lengths.count
        }
        if number > over {
            try? await Task.sleep(for: asyncTestTimeout)
        }
    }
}

/// Unlike the pause and the default, so that no other length passes for the limit.
private let limit = Duration.seconds(7)

@Suite("Where macOS shows an item", .timeLimit(.minutes(10)))
struct ItemLocatorTests {
    @Test func theAnswerOfMacOSIsPassedOn() async throws {
        let macOS = SilentAbout("")
        let locator = ItemLocator { try await macOS.locate($0) }
        await #expect(throws: NSFileProviderError(.noSuchItem)) { try await locator.locate(.init("other")) }
    }

    /// Nothing follows from it, so it is neither of the errors which say that the item is gone.
    @Test func aLookupWithoutAnAnswerEnds() async throws {
        let macOS = SilentAbout("silent")
        let locator = ItemLocator(limit: .milliseconds(50)) { try await macOS.locate($0) }
        await #expect(throws: URLError(.timedOut)) { try await locator.locate(.init("silent")) }
    }

    /// Checks are repeated for as long as the extension runs, and must not wait each time.
    @Test func anItemWithoutAnAnswerIsNotWaitedForAgain() async throws {
        let macOS = SilentAbout("silent")
        let limits = Limits(over: 1)
        let locator = ItemLocator(limit: limit, wait: { await limits.wait($0) }) { try await macOS.locate($0) }
        _ = try? await locator.locate(.init("silent"))

        for _ in 0 ..< 3 { await #expect(throws: URLError(.timedOut)) { try await locator.locate(.init("silent")) } }

        #expect(limits.lengths == [limit])
        #expect(macOS.requests.withLock { $0 } == 1)
    }

    /// Its folder can be restored meanwhile, and the first request still gets no answer.
    @Test func macOSIsAskedAgainAfterAWhile() async throws {
        let macOS = SilentAbout("silent")
        let limits = Limits(over: 1)
        let locator = ItemLocator(limit: limit, pause: .milliseconds(100), wait: { await limits.wait($0) }) { try await macOS.locate($0) }
        _ = try? await locator.locate(.init("silent"))
        try await Task.sleep(for: .milliseconds(150))
        macOS.answersNow.withLock { $0 = true }
        #expect(try await locator.locate(.init("silent")) == URL(filePath: "/found"))
        #expect(limits.lengths == [limit, limit])
    }

    @Test func aLateAnswerEndsThePause() async throws {
        let macOS = SilentAbout("silent")
        let limits = Limits(over: 1)
        let locator = ItemLocator(limit: limit, wait: { await limits.wait($0) }) { try await macOS.locate($0) }
        _ = try? await locator.locate(.init("silent"))
        macOS.answersNow.withLock { $0 = true }
        macOS.answer()
        while (try? await locator.locate(.init("silent"))) == nil { await Task.yield() }
        #expect(limits.lengths.allSatisfy { $0 == limit })
    }

    @Test func everyoneWhoWaitsGetsTheAnswer() async throws {
        let macOS = SilentAbout("silent")
        let limits = Limits(over: 0)
        let locator = ItemLocator(limit: limit, wait: { await limits.wait($0) }) { try await macOS.locate($0) }
        async let first = locator.locate(.init("silent"))
        async let second = locator.locate(.init("silent"))
        #expect(try await waitForCondition { limits.lengths == [limit, limit] && macOS.requests.withLock { $0 } == 1 })
        macOS.answer()
        #expect(try await [first, second] == [URL(filePath: "/found"), URL(filePath: "/found")])
        #expect(macOS.requests.withLock { $0 } == 1)
    }
}
