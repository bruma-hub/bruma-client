// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudShareWire

/// The engine's service of one item, over XPC. Each request has its own connection, so an extension that macOS ended is no matter.
struct EngineShareService: ShareService {
    let domain: NSFileProviderDomainIdentifier
    let item: NSFileProviderItemIdentifier

    // The engine asks the server before it answers.
    private static let limit = Duration.seconds(60)

    func info() async throws -> ShareSheetInfo {
        try await decoded { try await $0.sheetInfo(identifier: $1) }
    }

    func shares() async throws -> [ShareSummary] {
        try await decoded { try await $0.shares(identifier: $1) }
    }

    func sharees(matching text: String) async throws -> [Sharee] {
        try await decoded { try await $0.searchSharees(identifier: $1, text: text) }
    }

    func create(_ draft: ShareDraft) async throws {
        let data = try JSONEncoder().encode(draft)
        _ = try await ask { try await $0.create(identifier: $1, draft: data) }
    }

    func update(_ change: ShareChange) async throws {
        let data = try JSONEncoder().encode(change)
        try await ask { try await $0.update(identifier: $1, change: data) }
    }

    func delete(_ id: String) async throws {
        try await ask { try await $0.delete(identifier: $1, shareID: id) }
    }

    /// Has the engine sign in again with what it has. Nil if that worked.
    func authenticate() async throws -> NSError? {
        try await ask { service, _ in await service.authenticate() }
    }

    private func decoded<Value: Decodable & Sendable>(
        _ request: @escaping @Sendable (any FPUIExtensionService, NSFileProviderItemIdentifier) async throws -> Data
    ) async throws -> Value {
        try await JSONDecoder().decode(Value.self, from: ask(request))
    }

    private func ask<Value: Sendable>(
        _ request: @escaping @Sendable (any FPUIExtensionService, NSFileProviderItemIdentifier) async throws -> Value
    ) async throws -> Value {
        guard let manager = NSFileProviderManager(for: NSFileProviderDomain(identifier: domain, displayName: "")) else {
            throw NSFileProviderError(.providerNotFound)
        }
        let item = item == .rootContainer ? item : await providerIdentifier(of: item) { identifier in
            try await NSFileProviderManager(for: NSFileProviderDomain(identifier: domain, displayName: ""))
                .unwrapped.getUserVisibleURL(for: identifier)
        } identify: { url in
            let isAccessing = url.startAccessingSecurityScopedResource()
            defer { if isAccessing { url.stopAccessingSecurityScopedResource() } }
            return try await NSFileProviderManager.identifierForUserVisibleFile(at: url).0
        }
        guard let service = try await manager.service(named: fpUiExtensionServiceName, for: item) else {
            throw NSFileProviderError(.providerNotFound)
        }

        // NSXPCConnection may be used from any thread.
        nonisolated(unsafe) let connection = try await service.fileProviderConnection()
        defer { connection.invalidate() }
        connection.remoteObjectInterface = NSXPCInterface(with: FPUIExtensionService.self)
        connection.resume()

        // A call on a connection that ends never returns, so the first of reply, connection error and time limit counts.
        let (answers, answer) = AsyncStream<Result<Value, any Error>>.makeStream()
        let asking = Task {
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in answer.yield(.failure(error)) }
            guard let service = proxy as? any FPUIExtensionService else {
                answer.finish()
                return
            }
            do {
                answer.yield(.success(try await request(service, item)))
            } catch {
                answer.yield(.failure(error))
            }
        }
        let timeLimit = Task {
            try await Task.sleep(for: Self.limit)
            answer.yield(.failure(CocoaError(.xpcConnectionReplyInvalid)))
        }
        defer {
            asking.cancel()
            timeLimit.cancel()
        }

        for await first in answers { return try first.get() }
        throw CocoaError(.xpcConnectionInvalid)
    }
}

private extension NSFileProviderManager? {
    var unwrapped: NSFileProviderManager {
        get throws {
            guard let self else { throw NSFileProviderError(.providerNotFound) }
            return self
        }
    }
}
