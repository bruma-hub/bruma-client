//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@testable import NextcloudFileProviderKit
import Testing

/// Runs the tests of all suites which use the login keychain one after another.
///
/// Their calls share a lock which blocks a thread. In parallel they took most threads of the pool every test runs on, so tests elsewhere ran out of time. Waiting for a turn takes no thread.
struct LoginKeychainTurn: SuiteTrait, TestTrait, TestScoping {
    private static let turn = ScanReadLimiter(limit: 1)

    let isRecursive = true

    func provideScope(for _: Test, testCase _: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        guard await Self.turn.acquireUnlessCancelled() else { throw CancellationError() }
        do {
            try await function()
        } catch {
            await Self.turn.release()
            throw error
        }
        await Self.turn.release()
    }
}

extension Trait where Self == LoginKeychainTurn {
    static var loginKeychainTurn: Self {
        Self()
    }
}
