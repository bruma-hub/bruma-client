//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import Testing

private let reportID = UnknownItemFixture.identifier(42)

/// An extension whose edit of `Folder/Report.txt` the server refuses, because it has another version.
private func refusingFixture() async throws -> UnknownItemFixture {
    let fixture = UnknownItemFixture()
    try await fixture.recordItems()
    fixture.server["Folder/Report.txt"] = .init(number: 42, etag: "v2", contents: Data("edited on the server".utf8))
    return fixture
}

@Suite("Changes which macOS is to repeat", .timeLimit(.minutes(10)))
struct RepeatedRequestTests {
    @Test func aRefusedEditIsAskedForAgainWithinAMinute() async throws {
        let fixture = try await refusingFixture()
        defer { fixture.finish() }
        let (waits, wait) = AsyncStream<Duration>.makeStream()
        let (requests, request) = AsyncStream<String>.makeStream()
        fixture.provider.waitBeforeRepeat = { wait.yield($0) }
        fixture.provider.requestRepeat = { request.yield($0.rawValue) }

        #expect((try await fixture.modify().error as? CocoaError)?.code == .fileWriteUnknown)

        for seconds in [5, 15, 30] {
            #expect(try await nextTestValue(from: waits) == .seconds(seconds))
            #expect(try await nextTestValue(from: requests) == reportID)
        }
    }

    @Test func anEditWhichWasTakenIsNotAskedForAgain() async throws {
        let fixture = try await refusingFixture()
        defer { fixture.finish() }
        let (cancellations, cancelled) = AsyncStream<Void>.makeStream()
        fixture.provider.waitBeforeRepeat = { _ in
            await withTaskCancellationHandler { try? await Task.sleep(for: .seconds(3600)) } onCancel: { cancelled.yield() }
            try Task.checkCancellation()
        }
        #expect(try await fixture.modify().error != nil)
        try await fixture.recordItems()

        #expect(try await fixture.modify().error == nil)

        _ = try await nextTestValue(from: cancellations)
    }
}
