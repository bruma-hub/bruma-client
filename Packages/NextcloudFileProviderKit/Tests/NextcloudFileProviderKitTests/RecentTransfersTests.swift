//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderXPC
import os
import Testing

@Suite struct RecentTransfersTests {
    private let file = TestFolder.make().appendingPathComponent("recent.json")

    private func entry(_ identifier: String, _ kind: TransferKind = .uploaded) -> TransferEntry {
        TransferEntry(kind: kind.rawValue, itemIdentifier: identifier, name: identifier + ".txt", path: identifier + ".txt", date: Date(timeIntervalSinceReferenceDate: 800_000_000))
    }

    /// A list whose delayed write the test never lets happen, so only `flush` writes.
    private func makeList(_ file: URL?) -> RecentTransfers {
        RecentTransfers(file: file) { _ in try? await Task.sleep(for: asyncTestTimeout) }
    }

    @Test func theLatestComesFirstAndAnItemIsListedOnce() {
        let list = makeList(nil)

        list.note(entry("a"))
        list.note(entry("b"))
        list.note(entry("a", .deleted))

        #expect(list.list().map(\.itemIdentifier) == ["a", "b"])
        #expect(list.list().first?.kind == TransferKind.deleted.rawValue)
    }

    @Test func onlyTheLast50AreKept() {
        let list = makeList(nil)

        for number in 0 ..< 2000 {
            list.note(entry("\(number)"))
        }

        #expect(list.list().count == 50)
        #expect(list.list().first?.itemIdentifier == "1999")
    }

    @Test func manyNotesBeforeTheDelayWriteOnce() async throws {
        let delay = Gate()
        let delays = OSAllocatedUnfairLock(initialState: 0)
        let list = RecentTransfers(file: file) { _ in
            delays.withLock { $0 += 1 }
            await delay.wait()
        }

        for number in 0 ..< 2000 {
            list.note(entry("\(number)"))
        }

        #expect(try await waitForCondition { delays.withLock { $0 } > 0 })
        #expect(!FileManager.default.fileExists(atPath: file.path))
        while await delay.entries == 0 {
            await Task.yield()
        }
        await delay.release()
        #expect(try await waitForCondition { FileManager.default.fileExists(atPath: file.path) })
        #expect(try JSONDecoder().decode([TransferEntry].self, from: Data(contentsOf: file)).count == 50)
        #expect(delays.withLock { $0 } == 1)
    }

    @Test func theListSurvivesARestart() {
        let list = makeList(file)
        list.note(entry("a"))
        list.note(entry("b", .downloaded))

        list.flush()

        #expect(makeList(file).list() == list.list())
    }

    @Test func aFileWhichCannotBeReadGivesAnEmptyList() throws {
        try Data("{".utf8).write(to: file)

        let list = makeList(file)

        #expect(list.list().isEmpty)
        list.note(entry("a"))
        list.flush()
        #expect(makeList(file).list().map(\.itemIdentifier) == ["a"])
    }

    @Test func nothingIsWrittenAfterErasing() {
        let list = makeList(file)
        list.note(entry("a"))
        list.flush()

        list.erase()
        list.note(entry("b"))
        list.flush()

        #expect(list.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        list.resume()
        list.note(entry("c"))
        #expect(list.list().map(\.itemIdentifier) == ["c"])
    }

    @Test func aListThatCannotBeWrittenStaysInMemory() {
        let list = makeList(TestFolder.make().appendingPathComponent("missing/recent.json"))

        list.note(entry("a"))
        list.flush()
        list.note(entry("b"))

        #expect(list.list().map(\.itemIdentifier) == ["b", "a"])
    }

    @Test func aClosedListTakesNothingMore() {
        let list = makeList(file)
        list.note(entry("a"))

        list.close()
        list.note(entry("b"))
        list.flush()

        #expect(makeList(file).list().map(\.itemIdentifier) == ["a"])
    }
}
