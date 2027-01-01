// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@preconcurrency import FileProvider

extension DomainService {
    func location(ofItem identifier: String, in folder: AccountFolder) async throws -> URL {
        try await Self.location(of: NSFileProviderItemIdentifier(identifier), in: manager(of: folder))
    }

    /// `requestDownloadForItem` accepts the request but does not begin it.
    @concurrent func startDownload(at location: URL) async throws {
        try Task.checkCancellation()
        let isAccessing = location.startAccessingSecurityScopedResource()
        defer { if isAccessing { location.stopAccessingSecurityScopedResource() } }
        try FileManager.default.startDownloadingUbiquitousItem(at: location)
    }

    /// Not through the engine: macOS repeats a download that the engine ends by itself.
    func cancelDownload(at location: URL, within limit: Duration) async -> Bool {
        let isAccessing = location.startAccessingSecurityScopedResource()
        defer { if isAccessing { location.stopAccessingSecurityScopedResource() } }
        nonisolated(unsafe) var subscriber: Any?
        defer { subscriber.map(Progress.removeSubscriber) }
        do {
            try await Reply<Void>.value(within: limit) { reply in
                subscriber = Progress.addSubscriber(forFileURL: location) { progress in
                    // The property is nil in another process, but the user info arrives.
                    let kind = progress.userInfo[.fileOperationKindKey] as? String
                    if kind == Progress.FileOperationKind.downloading.rawValue {
                        progress.cancel()
                        reply.finish(.success(()))
                    }
                    return nil
                }
            }
            return true
        } catch {
            return false
        }
    }
}
