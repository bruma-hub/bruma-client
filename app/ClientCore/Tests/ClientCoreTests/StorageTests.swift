// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

struct StorageTests {
    private func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US"))) }

    @Test func theTotalIsWhatIsUsedAndWhatIsLeft() throws {
        let storage = try #require(Storage(used: "250", available: "750"))

        #expect(storage == Storage(used: 250, total: 1000))
        #expect(storage.fraction == 0.25)
        #expect(storage.text == "\(size(250)) of \(size(1000))")
    }

    @Test(arguments: ["-1", "-2", "-3", "", "many", nil, "9223372036854775807"] as [String?])
    func withoutAKnownLimitOnlyWhatIsUsedIsSaid(available: String?) throws {
        let storage = try #require(Storage(used: "250", available: available))

        #expect(storage.total == nil && storage.fraction == nil)
        #expect(storage.text == "\(size(250)) used")
    }

    /// The server says zero both for a full account and for one over its limit.
    @Test func withNothingLeftTheTotalIsNotWhatIsUsed() throws {
        let storage = try #require(Storage(used: "250", available: "0"))

        #expect(storage.total == nil)
    }

    @Test func aStorageOfNothingHasNoGauge() {
        #expect(Storage(used: "0", available: "0")?.fraction == nil)
    }

    @Test(arguments: ["-1", "", "many", nil] as [String?])
    func withoutAKnownUseThereIsNothingToSay(used: String?) {
        #expect(Storage(used: used, available: "750") == nil)
    }
}
