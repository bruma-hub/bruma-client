// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
@preconcurrency import FileProvider

/// Has macOS offer one item to the engine once more.
struct ItemOffer: Sendable {
    typealias Finish = @Sendable ((any Error)?) -> Void

    /// Changes nothing about the item: macOS sends the date with whatever still waits.
    let requestDate: @Sendable (NSFileProviderItemIdentifier, @escaping Finish) -> Void
    /// The URL is security-scoped.
    let locate: @Sendable (NSFileProviderItemIdentifier) async throws -> URL
    /// macOS has to create the item to tell its identifier, and answers after that.
    let requestIdentifier: @Sendable (URL, @escaping Finish) -> Void
    let limit: Duration

    /// An error can also be the engine's refusal of the item, and after a timeout macOS can still be uploading it. The
    /// engine's questions tell.
    func offer(_ identifier: NSFileProviderItemIdentifier) async throws {
        do {
            try await answer { requestDate(identifier, $0) }
        } catch let error as NSFileProviderError where error.code == .noSuchItem {
            // macOS says this of a new item although it can locate it.
            let location = try await locate(identifier)
            let isAccessing = location.startAccessingSecurityScopedResource()
            defer { if isAccessing { location.stopAccessingSecurityScopedResource() } }
            try await answer { requestIdentifier(location, $0) }
        }
    }

    private func answer(to request: (@escaping Finish) -> Void) async throws {
        try await Reply<Void>.value(within: limit) { reply in
            request { error in reply.finish(error.map { .failure($0) } ?? .success(())) }
        }
    }
}
