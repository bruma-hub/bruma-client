//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudFileProviderXPC
import os

/// A finished transfer, as listed under Recent.
struct TransferEntry: Codable, Equatable, Sendable {
    let kind: TransferKind.RawValue
    let itemIdentifier, name: String
    let path: String?
    let date: Date
}

///
/// The latest transfers of one domain, one per item, kept in a file.
///
/// Nothing here fails or waits for a transfer: a list that cannot be read is empty, and one that cannot be written stays in memory.
///
final class RecentTransfers: Sendable {
    static let limit = 50

    private struct State {
        var entries: [TransferEntry] = []
        var isDirty = false
        var isScheduled = false
        var isErased = false
        var isClosed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Orders the writes and the removal of the file.
    private let queue = DispatchQueue(label: "RecentTransfers", qos: .utility)
    private let file: URL?
    private let logger: FileProviderLogger?
    private let sleep: @Sendable (Duration) async -> Void

    init(file: URL?, log: (any FileProviderLogging)? = nil, sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.file = file
        logger = log.map { FileProviderLogger(category: "RecentTransfers", log: $0) }
        self.sleep = sleep
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let entries = try JSONDecoder().decode([TransferEntry].self, from: Data(contentsOf: file))
            state.withLock { $0.entries = Array(entries.prefix(Self.limit)) }
        } catch {
            report("The list of recent transfers cannot be read.", error)
        }
    }

    func note(_ entry: TransferEntry) {
        let schedulesWrite = state.withLock { state in
            guard !state.isErased, !state.isClosed else { return false }
            state.entries.removeAll { $0.itemIdentifier == entry.itemIdentifier }
            state.entries.insert(entry, at: 0)
            if state.entries.count > Self.limit {
                state.entries.removeLast()
            }
            guard file != nil else { return false }
            state.isDirty = true
            defer { state.isScheduled = true }
            return !state.isScheduled
        }
        guard schedulesWrite else { return }
        // Transfers of many small files finish together, so they share one write.
        Task {
            await sleep(.seconds(1))
            queue.async {
                self.state.withLock { $0.isScheduled = false }
                self.write()
            }
        }
    }

    /// The latest first.
    func list() -> [TransferEntry] {
        state.withLock { $0.entries }
    }

    func flush() {
        queue.sync { write() }
    }

    /// Forgets the list and takes nothing more until ``resume()``, as when the account is removed.
    func erase() {
        state.withLock {
            $0.entries = []
            $0.isDirty = false
            $0.isErased = true
        }
        guard let file else { return }
        queue.sync {
            do {
                try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileNoSuchFile {
            } catch {
                report("The list of recent transfers cannot be deleted.", error)
            }
        }
    }

    func resume() {
        state.withLock { $0.isErased = false }
    }

    /// Writes what is left and takes nothing more, so that it cannot replace the list of a later instance.
    func close() {
        state.withLock { $0.isClosed = true }
        flush()
    }

    /// Only on `queue`. The folder is not created: a removed account must not get it back.
    private func write() {
        guard let file else { return }
        let entries: [TransferEntry]? = state.withLock { state in
            guard state.isDirty else { return nil }
            state.isDirty = false
            return state.entries
        }
        guard let entries else { return }
        do {
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
        } catch {
            state.withLock { $0.isDirty = !$0.isErased }
            report("The list of recent transfers cannot be written.", error)
        }
    }

    private func report(_ message: LogText, _ error: any Error) {
        // Only the domain and code: the description of an error can name files.
        let error = error as NSError
        logger?.error(message, [.error: "\(error.domain) \(error.code)"])
    }
}
