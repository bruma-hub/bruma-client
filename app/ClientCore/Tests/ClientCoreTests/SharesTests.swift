// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct SharesTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "Shares-\(UUID().uuidString)")
    private let account = UUID()
    private var fileURL: URL { directory.appending(path: "SeenShares.json") }
    private var seen: SeenShares { SeenShares(fileURL: fileURL) }

    private func share(_ id: String) -> SharedItem {
        SharedItem(id: id, ownerID: "bo", ownerName: "Bo", path: "/Plan \(id).pdf", fileID: "7")
    }

    @Test func theFirstReadAnnouncesNothing() throws {
        #expect(try seen.news(of: [share("1")], for: account) == [])
        #expect(try seen.news(of: [share("1"), share("2")], for: account) == [share("2")])

        let empty = UUID()
        #expect(try seen.news(of: [], for: empty) == [])
        #expect(try seen.news(of: [share("3")], for: empty) == [share("3")])
    }

    @Test func aNewShareIsAnnouncedOnce() throws {
        _ = try seen.news(of: [], for: account)
        // Until it is recorded, it is news again.
        #expect(try seen.news(of: [share("1")], for: account) == [share("1")])
        #expect(try seen.news(of: [share("1")], for: account) == [share("1")])

        try seen.record(["1"], for: account)

        #expect(try SeenShares(fileURL: fileURL).news(of: [share("1")], for: account) == [])
    }

    @Test func aShareThatComesBackIsNotAnnouncedAgain() throws {
        _ = try seen.news(of: [share("1")], for: account)
        #expect(try seen.news(of: [], for: account) == [])
        try seen.record(["2"], for: account)

        #expect(try seen.news(of: [share("1"), share("2"), share("3")], for: account) == [share("3")])
    }

    @Test func aDamagedListStartsOverSilently() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: fileURL)

        #expect(try seen.news(of: [share("1")], for: account) == [])
        #expect(try seen.news(of: [share("1"), share("2")], for: account) == [share("2")])
    }

    @Test func aForgottenAccountStartsOver() throws {
        _ = try seen.news(of: [], for: account)
        #expect(try seen.news(of: [share("1")], for: account) == [share("1")])

        try seen.forget(account)

        #expect(try seen.news(of: [share("1")], for: account) == [])
    }

    @Test func aStoppedWatcherEndsItsWaitAndChecksNoMore() async {
        let sleeps = Sleeps()
        let checks = Mutex(0)
        let watcher = ShareWatcher(
            check: { checks.withLock { $0 += 1 } }, sleep: { await sleeps.sleep($0) }
        )
        await watcher.changed()
        #expect(await eventually { sleeps.isWaiting(for: .seconds(60)) })
        await watcher.changed()

        await watcher.stop()
        #expect(await eventually { !sleeps.isWaiting(for: .seconds(60)) })
        await watcher.changed()

        #expect(await eventually { await watcher.isIdle })
        #expect(checks.withLock { $0 } == 1)
    }

    @Test func manyChangesBecomeOneLaterCheck() async {
        let sleeps = Sleeps()
        let checks = Mutex(0)
        let watcher = ShareWatcher(
            check: { checks.withLock { $0 += 1 } }, sleep: { await sleeps.sleep($0) }
        )
        await watcher.changed()
        #expect(await eventually { sleeps.isWaiting(for: .seconds(60)) })
        #expect(checks.withLock { $0 } == 1)
        for _ in 0 ..< 100 { await watcher.changed() }
        #expect(checks.withLock { $0 } == 1)

        await sleeps.release(.seconds(60))
        #expect(await eventually { checks.withLock { $0 } == 2 && sleeps.isWaiting(for: .seconds(60)) })
        await sleeps.release(.seconds(60))
        #expect(await eventually { !sleeps.isWaiting(for: .seconds(60)) })
        #expect(checks.withLock { $0 } == 2)
    }
}
