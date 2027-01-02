//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudFileProviderXPC
import os

/// The calls of macOS that have no answer yet. A new process has none.
final class RunningOperations: Sendable {
    private struct State {
        var calls: [(operation: SyncOperation, server: ServerAccess?, progress: Progress?, isHeld: Bool)] = []
        var waiting: [(item: String, continuation: CheckedContinuation<Void, Never>)] = []
        var isHeld = false

        func hasUpload(of item: String) -> Bool { calls.contains { $0.operation.item.rawValue == item && $0.operation.bringsContents } }
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// - Parameter server: How the call uses the server, if it can be canceled.
    func begin(_ operation: SyncOperation, server: ServerAccess? = nil, progress: Progress? = nil) {
        let isHeld = state.withLockUnchecked { state in
            state.calls.append((operation, server, progress, state.isHeld))
            return state.isHeld
        }
        // The call passed the gate before the pause, and registered after it.
        if isHeld { Self.stop(operation, server: server, progress: progress) }
    }

    /// Stop what changes the server or downloads from it, now and until ``release()``, and keep the chunks already sent.
    func hold() {
        let calls = state.withLockUnchecked { state in
            state.isHeld = true
            for index in state.calls.indices {
                state.calls[index].isHeld = true
            }
            return state.calls
        }
        calls.forEach { Self.stop($0.operation, server: $0.server, progress: $0.progress) }
    }

    func release() {
        state.withLock { $0.isHeld = false }
    }

    var isHolding: Bool { state.withLockUnchecked { $0.isHeld } }

    /// Whether a pause stopped this call, also if it was released since.
    func wasHeld(_ operation: SyncOperation) -> Bool {
        state.withLockUnchecked { $0.calls.contains { $0.operation.offer == operation.offer && $0.isHeld } }
    }

    private static func stop(_ operation: SyncOperation, server: ServerAccess?, progress: Progress?) {
        server?.hold()
        if operation.kind == .fetch { progress?.cancel() }
    }

    /// The bytes of the calls whose transfer told them, by ``SyncOperation/offer``.
    var transferred: [String: (completed: Int64, total: Int64)] {
        state.withLockUnchecked { state in
            let counts = state.calls.compactMap { call -> (String, (completed: Int64, total: Int64))? in
                guard let progress = call.progress, progress.kind == .file, progress.totalUnitCount > 0 else { return nil }
                return (call.operation.offer, (progress.completedUnitCount, progress.totalUnitCount))
            }
            return Dictionary(counts, uniquingKeysWith: { _, last in last })
        }
    }

    func end(_ operation: SyncOperation) {
        let ended = state.withLockUnchecked { state in
            state.calls.removeAll { $0.operation.offer == operation.offer }
            let waiting = state.waiting
            state.waiting = waiting.filter { state.hasUpload(of: $0.item) }
            return waiting.filter { !state.hasUpload(of: $0.item) }
        }
        ended.forEach { $0.continuation.resume() }
    }

    /// In the order in which they began.
    var all: [SyncOperation] { state.withLockUnchecked { $0.calls.map(\.operation) } }

    func isRunning(offer: String) -> Bool { all.contains { $0.offer == offer } }
    func isRunning(_ item: String) -> Bool { all.contains { $0.item.rawValue == item } }

    func upload(of item: String) -> SyncOperation? { all.first { $0.item.rawValue == item && $0.bringsContents } }

    /// Let the uploads of an item send nothing more.
    func closeUploads(of item: String) {
        let servers = state.withLockUnchecked { $0.calls.filter { $0.operation.item.rawValue == item && $0.operation.bringsContents }.map(\.server) }
        servers.forEach { $0?.close() }
    }

    /// Let no call change anything on the server anymore.
    func closeAll() {
        state.withLockUnchecked { $0.calls.map(\.server) }.forEach { $0?.close() }
    }

    /// Until the uploads of an item ended.
    func waitForUploads(of item: String) async {
        await withCheckedContinuation { continuation in
            let isRunning = state.withLockUnchecked { state in
                guard state.hasUpload(of: item) else { return false }
                state.waiting.append((item, continuation))
                return true
            }
            if !isRunning { continuation.resume() }
        }
    }
}
