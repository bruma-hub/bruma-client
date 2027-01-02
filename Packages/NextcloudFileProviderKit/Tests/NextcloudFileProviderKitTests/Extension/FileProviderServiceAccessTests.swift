//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderXPC
import NextcloudShareWire
@testable import NextcloudKit
import Testing
@testable import TestInterface

///
/// Who can find and use the XPC services of the extension.
///
@Suite("Service access", .timeLimit(.minutes(10)))
struct FileProviderServiceAccessTests {
    /// The test runner is not signed by a team, so a test of an accepted connection needs a requirement that everybody meets.
    private static let anyClient = "always"

    /// Only ends a test which hangs. In a full run all tests start at once, and a connection can take seconds.
    private static let hangTimeout = asyncTestTimeout

    private func makeProvider(
        clientCodeRequirement: @escaping () throws -> String = ClientCodeRequirement.sameTeam
    ) -> FileProviderExtension {
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Service access test")
        return FileProviderExtension(domain: domain, ncKit: NextcloudKit(), clientCodeRequirement: clientCodeRequirement)
    }

    /// Connects to the client communication service as an app does, and returns the domain identifier it answers with.
    private func askForDomainIdentifier(_ provider: FileProviderExtension) async throws -> String? {
        let connection = try NSXPCConnection(listenerEndpoint: provider.makeListenerEndpoint())
        connection.remoteObjectInterface = NSXPCInterface(with: ClientCommunicationProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        let (answers, answer) = AsyncStream<Result<String?, any Error>>.makeStream()

        let service = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
            answer.yield(.failure(error))
        } as? any ClientCommunicationProtocol
        try #require(service).getFileProviderDomainIdentifier { identifier, _ in
            answer.yield(.success(identifier))
        }

        return try #require(try await nextTestValue(from: answers, timeout: Self.hangTimeout)).get()
    }

    /// Connects to the sheet's service as the UI extension does, and returns once it has answered.
    private func askTheSheetsService(of provider: FileProviderExtension) async throws {
        let source = FPUIExtensionServiceSource(fpExtension: provider)
        // NSXPCConnection may be used from any thread.
        nonisolated(unsafe) let connection = try NSXPCConnection(listenerEndpoint: source.makeListenerEndpoint())
        connection.remoteObjectInterface = NSXPCInterface(with: FPUIExtensionService.self)
        connection.resume()
        defer { connection.invalidate() }
        let (answers, answer) = AsyncStream<Result<Void, any Error>>.makeStream()

        let asking = Task {
            let service = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                answer.yield(.failure(error))
            } as? any FPUIExtensionService
            guard let service else { return }
            _ = await service.userAgent()
            answer.yield(.success(()))
        }
        defer { asking.cancel() }

        try #require(try await nextTestValue(from: answers, timeout: Self.hangTimeout)).get()
        // The listener holds its delegate weakly.
        withExtendedLifetime(source) {}
    }

    @Test func bothServicesAreRestricted() {
        let provider = makeProvider()
        defer { provider.invalidate() }
        let sources: [any NSFileProviderServiceSource] = [provider, FPUIExtensionServiceSource(fpExtension: provider)]

        #expect(sources.map(\.isRestricted) == [true, true])
    }

    @Test(arguments: [NSFileProviderItemIdentifier.rootContainer, .init("item")])
    func theAppsAndTheSheetsServicesAreOffered(for item: NSFileProviderItemIdentifier) async throws {
        let provider = makeProvider()
        defer { provider.invalidate() }
        let (answers, answer) = AsyncStream<[NSFileProviderServiceName]>.makeStream()

        _ = provider.supportedServiceSources(for: item) { sources, _ in
            answer.yield(sources?.map(\.serviceName) ?? [])
            answer.finish()
        }

        #expect(try await nextTestValue(from: answers, timeout: Self.hangTimeout) == [provider.serviceName, fpUiExtensionServiceName])
    }

    @Test func aClientThatMeetsTheRequirementIsAccepted() async throws {
        let provider = makeProvider(clientCodeRequirement: { Self.anyClient })
        defer { provider.invalidate() }

        #expect(try await askForDomainIdentifier(provider) == provider.domain.identifier.rawValue)
    }

    @Test func aClientOfAnotherTeamIsRejected() async throws {
        let provider = makeProvider(clientCodeRequirement: { try ClientCodeRequirement.signedByTeam("ABCDE12345") })
        defer { provider.invalidate() }

        // Only the end of the connection counts as a rejection, not an answer which never came.
        let error = await #expect(throws: CocoaError.self) { try await askForDomainIdentifier(provider) }
        #expect(error?.code == .xpcConnectionInterrupted)
        #expect(provider.connections.isEmpty)
        #expect(provider.app == nil)
    }

    @Test func theSheetsServiceAcceptsAClientThatMeetsTheRequirement() async throws {
        let provider = makeProvider(clientCodeRequirement: { Self.anyClient })
        defer { provider.invalidate() }

        await #expect(throws: Never.self) { try await askTheSheetsService(of: provider) }
    }

    @Test func theSheetsServiceRejectsAClientOfAnotherTeam() async throws {
        let provider = makeProvider(clientCodeRequirement: { try ClientCodeRequirement.signedByTeam("ABCDE12345") })
        defer { provider.invalidate() }

        let error = await #expect(throws: CocoaError.self) { try await askTheSheetsService(of: provider) }
        #expect(error?.code == .xpcConnectionInterrupted)
    }

    @Test func anExtensionWithoutTeamOffersNoEndpoint() {
        let provider = makeProvider()
        defer { provider.invalidate() }

        #expect(throws: CocoaError(.xpcConnectionInvalid)) { try provider.makeListenerEndpoint() }
        #expect(throws: CocoaError(.xpcConnectionInvalid)) {
            try FPUIExtensionServiceSource(fpExtension: provider).makeListenerEndpoint()
        }
    }

    @Test func aTornDownExtensionEndsItsConnections() async throws {
        let provider = makeProvider(clientCodeRequirement: { Self.anyClient })
        let connection = try NSXPCConnection(listenerEndpoint: provider.makeListenerEndpoint())
        connection.remoteObjectInterface = NSXPCInterface(with: ClientCommunicationProtocol.self)
        // Without it, the first status report ends the connection.
        connection.exportedInterface = NSXPCInterface(with: AppProtocol.self)
        connection.exportedObject = SyncStatusCapturingAppProxy()
        let (ends, end) = AsyncStream<Void>.makeStream()
        connection.interruptionHandler = { end.yield() }
        connection.invalidationHandler = { end.yield() }
        connection.resume()
        defer { connection.invalidate() }
        let (answers, answer) = AsyncStream<String?>.makeStream()
        let service = try #require(connection.remoteObjectProxy as? any ClientCommunicationProtocol)
        service.getFileProviderDomainIdentifier { identifier, _ in answer.yield(identifier) }
        try #require(try await nextTestValue(from: answers, timeout: Self.hangTimeout) != nil)

        provider.invalidate()

        #expect(try await nextTestValue(from: ends, timeout: Self.hangTimeout) != nil)
        #expect(throws: CocoaError(.xpcConnectionInvalid)) { try provider.makeListenerEndpoint() }
    }

    @Test func theListOfFailuresArrivesComplete() async throws {
        let provider = makeProvider(clientCodeRequirement: { Self.anyClient })
        defer { provider.invalidate() }
        provider.dbManager = DatabaseTestSuites.makeManager()
        provider.failureLog.record(NSFileProviderError(.insufficientQuota), of: .init(kind: .create, item: .init("new"), parent: .rootContainer, name: "a.mov"))
        provider.failureLog.record(NSFileProviderError(.serverUnreachable), of: .scan)
        let connection = try NSXPCConnection(listenerEndpoint: provider.makeListenerEndpoint())
        connection.remoteObjectInterface = NSXPCInterface(with: ClientCommunicationProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: AppProtocol.self)
        connection.exportedObject = SyncStatusCapturingAppProxy()
        connection.resume()
        defer { connection.invalidate() }
        let (answers, answer) = AsyncStream<Result<OpenFailureList?, any Error>>.makeStream()
        let service = connection.remoteObjectProxyWithErrorHandler { @Sendable error in answer.yield(.failure(error)) } as? any ClientCommunicationProtocol
        try #require(service).getOpenFailures { list, error in answer.yield(error.map { .failure($0) } ?? .success(list)) }

        let list = try #require(try await nextTestValue(from: answers, timeout: Self.hangTimeout)?.get())
        #expect(list.totalCount == 2)
        #expect(!list.hasReadRemoteChanges)
        #expect(list.failures.map(\.operation) == [.scan, .create])
        #expect(list.failures.map(\.path) == [nil, "a.mov"])
        #expect(list.failures.map(\.kind) == [.serverUnreachable, .storageFull])
        #expect(try abs(#require(list.failures.first).date.timeIntervalSinceNow) < 60)
    }

    @Test func theRequirementNamesAppleAndTheTeam() throws {
        #expect(
            try ClientCodeRequirement.signedByTeam("ABCDE12345")
                == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\""
        )
    }

    @Test(arguments: [nil, "", "ABCDE1234", "ABCDE\" or true"])
    func aMissingOrMalformedTeamIsRefused(team: String?) {
        #expect(throws: CocoaError(.xpcConnectionInvalid)) { try ClientCodeRequirement.signedByTeam(team) }
    }
}
