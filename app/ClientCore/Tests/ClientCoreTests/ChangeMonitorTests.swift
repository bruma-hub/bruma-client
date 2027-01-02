// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct ChangeMonitorTests {
    /// The server, macOS and the state, as one monitor sees them.
    private final class World: Sendable {
        struct State {
            var answer: Result<String, ServerError> = .success("a")
            var canSignal = true
            var signals = 0
            var reports: [ServerError?] = []
            var pauses: [Duration] = []
        }

        let state = Mutex(State())
        var signals: Int { state.withLock { $0.signals } }
        var reports: [ServerError?] { state.withLock { $0.reports } }

        func answer(_ answer: Result<String, ServerError>) { state.withLock { $0.answer = answer } }
        func setCanSignal(_ canSignal: Bool) { state.withLock { $0.canSignal = canSignal } }

        func monitor(sleep: @escaping @Sendable (Duration) async -> Void = { _ in }) -> ChangeMonitor {
            ChangeMonitor(
                fetchETag: { () throws(ServerError) in try self.state.withLock { $0.answer }.get() },
                signal: { self.state.withLock { $0.signals += 1; return $0.canSignal } },
                report: { error in self.state.withLock { $0.reports.append(error) } },
                sleep: sleep
            )
        }

        /// Runs one check per step; each step prepares the check after it.
        func run(_ steps: [@Sendable () -> Void] = []) async {
            let remaining = Mutex(steps[...])
            let runner = Mutex<Task<Void, Never>?>(nil)
            let monitor = monitor { duration in
                self.state.withLock { $0.pauses.append(duration) }
                if let step = remaining.withLock({ $0.popFirst() }) {
                    step()
                } else {
                    runner.withLock { $0 }?.cancel()
                }
            }
            let start = AsyncStream.makeStream(of: Void.self)
            let task = Task {
                for await _ in start.stream { break }
                await monitor.run()
            }
            runner.withLock { $0 = task }
            start.continuation.yield()
            await task.value
        }
    }

    private let world = World()

    @Test func theFirstCheckSignals() async {
        await world.run()
        #expect(world.signals == 1)
        #expect(world.reports == [nil])
    }

    @Test func anUnchangedETagDoesNotSignalAndAChangedOneDoes() async {
        await world.run([{}, {}])
        #expect(world.signals == 1)

        let other = World()
        await other.run([{}, { other.answer(.success("b")) }, {}])
        #expect(other.signals == 2)
    }

    @Test func aFailedSignalIsRepeatedWithTheSameETag() async {
        world.setCanSignal(false)
        await world.run([{}, { [world] in world.setCanSignal(true) }, {}])
        #expect(world.signals == 3)
    }

    @Test func anErrorIsReportedAndTheNextSuccessClearsIt() async {
        world.answer(.failure(.unreachable))
        await world.run([{ [world] in world.answer(.success("a")) }])
        #expect(world.reports == [.unreachable, nil])
        #expect(world.signals == 1)
    }

    @Test func aThrottlingServerIsLeftAloneForAsLongAsItAsks() async {
        world.answer(.failure(.throttled(retryAfter: .seconds(600))))
        await world.run([{ [world] in world.answer(.success("a")) }])
        #expect(world.state.withLock { $0.pauses } == [.seconds(600), .seconds(30)])
    }

    @Test func aSuccessfulCheckEndsTheWaitForAThrottlingServer() async {
        world.answer(.failure(.throttled(retryAfter: .seconds(3600))))
        let waits = Mutex<[Duration]>([])
        let monitor = world.monitor { duration in
            waits.withLock { $0.append(duration) }
            try? await Task.sleep(for: duration)
        }
        let runner = Task { await monitor.run() }
        while waits.withLock({ $0.isEmpty }) { await Task.yield() }

        world.answer(.success("a"))
        await monitor.checkNow()
        while waits.withLock({ $0.count < 2 }) { await Task.yield() }
        runner.cancel()
        await runner.value

        #expect(waits.withLock { $0 } == [.seconds(3600), .seconds(30)])
    }

    @Test func checkingNowSignalsNothingToAThrottlingServer() async {
        world.answer(.failure(.throttled(retryAfter: nil)))
        await world.monitor().checkNow()
        #expect(world.signals == 0)
    }

    @Test func aChangeDuringAnOutageIsSignalledOnceTheServerAnswers() async {
        await world.run([
            { [world] in world.answer(.failure(.unavailable)) }, { [world] in world.answer(.success("b")) },
        ])
        #expect(world.signals == 2)
        #expect(world.reports == [nil, .unavailable, nil])
    }

    @Test func aCancelledRequestReportsNothing() async {
        world.answer(.failure(.cancelled))
        await world.run()
        await world.monitor().checkNow()
        #expect(world.reports.isEmpty)
        #expect(world.signals == 0)
    }

    @Test func aRefusedPasswordIsSentAgainMuchLater() async {
        world.answer(.failure(.unauthorized))
        await world.run([{ [world] in world.answer(.success("a")) }])
        #expect(world.state.withLock { $0.pauses } == [.seconds(900), .seconds(30)])
        #expect(world.reports == [.unauthorized, nil])
    }

    @Test func checkNowSignalsWithAnUnchangedETag() async {
        let monitor = world.monitor()
        await monitor.checkNow()
        await monitor.checkNow()
        #expect(world.signals == 2)
    }

    @Test func checkNowSignalsAlthoughTheServerDoesNotAnswer() async {
        world.answer(.failure(.unavailable))
        await world.monitor().checkNow()
        #expect(world.signals == 1)
        #expect(world.reports == [.unavailable])
    }

    @Test func checkNowDoesNotSignalWithARefusedPassword() async {
        world.answer(.failure(.unauthorized))
        await world.monitor().checkNow()
        #expect(world.signals == 0)
    }

    @Test func checksDoNotOverlap() async {
        let running = Mutex(0), most = Mutex(0)
        let monitor = ChangeMonitor(
            fetchETag: { () throws(ServerError) in
                let count = running.withLock { $0 += 1; return $0 }
                most.withLock { $0 = max($0, count) }
                try? await Task.sleep(for: .milliseconds(5))
                running.withLock { $0 -= 1 }
                return "a"
            },
            signal: { true }, report: { _ in }
        )
        await withDiscardingTaskGroup { group in
            for _ in 0 ..< 5 { group.addTask { await monitor.checkNow() } }
        }
        #expect(most.withLock { $0 } == 1)
    }
}
