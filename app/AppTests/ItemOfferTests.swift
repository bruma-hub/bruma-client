// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import FileProvider
import Foundation
import Synchronization
import Testing

/// What the app asks macOS for, with stand-ins for its calls.
@Suite("Offering an item again", .timeLimit(.minutes(1)))
struct ItemOfferTests {
    private let asked = Asked()

    private final class Asked: Sendable {
        let calls = Mutex<[String]>([])
        func note(_ call: String) { calls.withLock { $0.append(call) } }
    }

    /// - Parameters: What the calls answer; nil if they never do.
    private func offer(
        date: Result<Void, any Error>?, location: Result<URL, any Error> = .success(URL(filePath: "/folder/a")),
        identifier: Result<Void, any Error>? = .success(())
    ) async throws {
        @Sendable func answer(_ result: Result<Void, any Error>?, _ finish: ItemOffer.Finish) {
            switch result {
                case .success: finish(nil)
                case let .failure(error): finish(error)
                case nil: break
            }
        }
        try await ItemOffer(
            requestDate: { [asked] in
                asked.note("date \($0.rawValue)")
                answer(date, $1)
            },
            locate: { _ in try location.get() },
            requestIdentifier: { [asked] in
                asked.note("identifier \($0.lastPathComponent)")
                answer(identifier, $1)
            },
            limit: .milliseconds(50)
        ).offer(.init("item"))
    }

    private var calls: [String] { asked.calls.withLock { $0 } }
    private static let unknown = Result<Void, any Error>.failure(NSFileProviderError(.noSuchItem))

    @Test func anItemMacOSKnowsIsRequestedByItsIdentifier() async throws {
        try await offer(date: .success(()))
        #expect(calls == ["date item"])
    }

    @Test func aNewItemIsOfferedByItsPlace() async throws {
        try await offer(date: Self.unknown)
        #expect(calls == ["date item", "identifier a"])
    }

    @Test func anotherErrorIsPassedOn() async {
        await #expect(throws: NSFileProviderError(.providerNotFound)) {
            try await offer(date: .failure(NSFileProviderError(.providerNotFound)))
        }
        #expect(calls == ["date item"])
    }

    @Test func aNewItemThatCannotBeOfferedIsAnError() async {
        await #expect(throws: NSFileProviderError(.cannotSynchronize)) {
            try await offer(date: Self.unknown, identifier: .failure(NSFileProviderError(.cannotSynchronize)))
        }
        await #expect(throws: Refused.self) { try await offer(date: Self.unknown, location: .failure(Refused())) }
        await #expect(throws: EngineError.timedOut) { try await offer(date: Self.unknown, identifier: nil) }
        await #expect(throws: EngineError.timedOut) { try await offer(date: nil) }
    }
}
