// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

struct PasswordStoreTests {
    // Unique per run, so no test can reach an item that belongs to anything else.
    private let store = KeychainPasswordStore(service: "ClientCoreTests-\(UUID().uuidString)")

    @Test func savesReplacesReadsAndDeletes() throws {
        let account = UUID()
        defer { try? store.deletePassword(for: account) }

        #expect(try store.password(for: account) == nil)
        try store.save("first", for: account)
        #expect(try store.password(for: account) == "first")
        try store.save("second ñ", for: account)
        #expect(try store.password(for: account) == "second ñ")
        try store.deletePassword(for: account)
        #expect(try store.password(for: account) == nil)
    }

    @Test func keepsAccountsApart() throws {
        let ana = UUID(), bea = UUID()
        defer {
            try? store.deletePassword(for: ana)
            try? store.deletePassword(for: bea)
        }

        try store.save("ana", for: ana)
        try store.save("bea", for: bea)
        try store.deletePassword(for: ana)

        #expect(try store.password(for: bea) == "bea")
    }

    @Test func aKeychainErrorNamesItsStatus() {
        #expect(KeychainError(status: -25308).localizedDescription.contains("-25308"))
    }

    @Test func deletingAMissingPasswordDoesNotThrow() throws {
        try store.deletePassword(for: UUID())
    }

    @Test func refusesAnEmptyService() async {
        await #expect(processExitsWith: .failure) {
            _ = KeychainPasswordStore(service: "")
        }
    }
}
