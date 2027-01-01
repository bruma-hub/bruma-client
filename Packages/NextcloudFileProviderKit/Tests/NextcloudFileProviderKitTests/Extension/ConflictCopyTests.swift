//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

private let reportID = UnknownItemFixture.identifier(42)
private let path = "Folder/Report.txt"
private let copyPath = "Folder/Report (conflicted copy).txt"
/// Longer than a chunk.
private let mine = Data("The contents saved on this Mac".utf8)
private let theirs = Data("theirs".utf8)

private struct Answer {
    let version: String?
    let fetchesContents: Bool
    let error: (any Error)?

    var isRetried: Bool {
        (error as? CocoaError)?.code == .fileWriteUnknown || (error as? NSFileProviderError)?.code == .serverUnreachable
    }
}

private extension UnknownItemFixture {
    /// macOS has version 1 of the file, and somebody else saved version 2.
    static func withAChangedFile(chunkSize: Int? = nil) async throws -> UnknownItemFixture {
        let fixture = UnknownItemFixture(chunkSize: chunkSize)
        try await fixture.recordItems()
        fixture.manager.setMaterializationStates([(ocId: reportID, downloaded: true, visitedDirectory: nil)])
        fixture.changeOnServer()
        return fixture
    }

    func changeOnServer() {
        server[path]?.etag = "v2"
        server[path]?.contents = theirs
    }

    /// macOS repeats an edit with the version it was made in, whatever it was told meanwhile.
    func save(_ contents: Data = mine, basedOn version: String = "v1") async throws -> Answer {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let answer: Answer = await Self.waitForAnswer { answer in
            _ = provider.modifyItem(
                ItemTemplate(reportID, "Report.txt", in: .init(Self.identifier(41)), contentType: .plainText, modifiedAt: Date(timeIntervalSince1970: 1_700_000_100)),
                baseVersion: .init(contentVersion: Data(version.utf8), metadataVersion: Data()),
                changedFields: [.contents, .contentModificationDate],
                contents: url,
                request: NSFileProviderRequest()
            ) { item, _, fetchesContents, error in
                answer(Answer(version: item.flatMap { $0.itemVersion.map { String(decoding: $0.contentVersion, as: UTF8.self) } }, fetchesContents: fetchesContents, error: error))
            }
        }
        // The mark of the answered item follows on the main actor.
        await MainActor.run {}
        return answer
    }

    /// The edit is refused, and a listing says what the server has instead.
    func refuseEdit() async throws {
        #expect(try await save().isRetried)
        try await recordItems()
    }

    var copies: [Data] {
        [copyPath, "Folder/Report (conflicted copy 2).txt", "Folder/Report (conflicted copy 3).txt"].compactMap { server[$0]?.contents }
    }

    func expectBothVersions(after answer: Answer, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(answer.error == nil, sourceLocation: sourceLocation)
        #expect(answer.version == "unfetched:v2", sourceLocation: sourceLocation)
        #expect(answer.fetchesContents, "Otherwise this Mac would show the edit as the server's version.", sourceLocation: sourceLocation)
        #expect(file?.contents == theirs, sourceLocation: sourceLocation)
        #expect(copies == [mine], sourceLocation: sourceLocation)
        #expect(await fetch().contents == theirs, sourceLocation: sourceLocation)
        #expect(try manager.openFailures().totalCount == 0, sourceLocation: sourceLocation)
    }
}

/// A file edited here and on the server, when macOS leaves the conflict to the engine.
/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Test(arguments: [nil, 10])
    func aConflictKeepsBothVersions(chunkSize: Int?) async throws {
        let fixture = try await UnknownItemFixture.withAChangedFile(chunkSize: chunkSize)
        defer { fixture.finish() }
        try await fixture.refuseEdit()

        try await fixture.expectBothVersions(after: fixture.save())

        #expect(fixture.server.requests.contains { $0.path.contains("/uploads/") } == (chunkSize != nil))
        let copy = try #require(fixture.server[copyPath])
        #expect(copy.ocId != reportID)
        #expect(fixture.manager.itemMetadata(ocId: copy.ocId)?.downloaded != true, "macOS does not have it yet.")
        try fixture.materialize(UnknownItemFixture.identifier(41))
        let enumerator = try fixture.provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(), storeIdentity: fixture.manager.storeIdentity))
        #expect(try await observer.identifiers().contains(copy.ocId))
    }

    /// The process ends after every answer, before macOS receives that the edit was kept.
    @Test func aRepeatedEditIsKeptOnce() async throws {
        var fixture = try await UnknownItemFixture.withAChangedFile()
        defer { fixture.finish() }
        try await fixture.refuseEdit()

        for _ in 0 ..< 2 {
            fixture = try UnknownItemFixture(restarting: fixture)
            #expect(try await fixture.save().error == nil)
            fixture = try UnknownItemFixture(restarting: fixture)
            try await fixture.refuseEdit()
        }

        try await fixture.expectBothVersions(after: fixture.save())
    }

    /// - Parameter arrived: Otherwise the request did not reach the server.
    @Test(arguments: [false, true], [false, true])
    func anInterruptedUploadOfTheCopyIsFinished(arrived: Bool, restarts: Bool) async throws {
        var fixture = try await UnknownItemFixture.withAChangedFile()
        defer { fixture.finish() }
        try await fixture.refuseEdit()
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(504, "GatewayTimeout") : nil }
        #expect(try await fixture.save().isRetried)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.retainsLocalUpload == true)
        fixture.server.answer(with: nil)
        if arrived {
            let checksum = fixture.server.requests(method: "PUT").last?.headers["OC-Checksum"]
            fixture.server[copyPath] = .init(number: 45, etag: "c", contents: mine, checksum: checksum)
        }
        let uploads = fixture.server.requests(method: "PUT").count
        if restarts {
            fixture = try UnknownItemFixture(restarting: fixture)
        }

        try await fixture.expectBothVersions(after: fixture.save())

        #expect(fixture.server.requests(method: "PUT").count == uploads + (arrived ? 0 : 1))
    }

    /// The file changed on the server while the reply to the first upload was lost.
    @Test(arguments: [false, true])
    func aConflictAfterAnInterruptedEditKeepsBothVersions(restarts: Bool) async throws {
        var fixture = UnknownItemFixture()
        defer { fixture.finish() }
        try await fixture.recordItems()
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(504, "GatewayTimeout") : nil }
        #expect(try await fixture.save().isRetried)
        fixture.server.answer(with: nil)
        fixture.changeOnServer()
        if restarts {
            fixture = try UnknownItemFixture(restarting: fixture)
        }
        #expect(try await fixture.save().isRetried)
        try await fixture.recordItems()

        try await fixture.expectBothVersions(after: fixture.save())
    }

    /// Whoever has the name keeps it.
    @Test func aCopyNeverReplacesAnotherFile() async throws {
        let fixture = try await UnknownItemFixture.withAChangedFile()
        defer { fixture.finish() }
        let earlier = Data("an earlier copy".utf8)
        fixture.server[copyPath] = .init(number: 45, etag: "c", contents: earlier)
        try await fixture.refuseEdit()

        #expect(try await fixture.save().error == nil)

        #expect(fixture.copies == [earlier, mine])
        #expect(fixture.file?.contents == theirs)
    }

    /// The user saves again before macOS replaced the contents.
    @Test func everyFurtherEditIsKeptToo() async throws {
        let fixture = try await UnknownItemFixture.withAChangedFile()
        defer { fixture.finish() }
        try await fixture.refuseEdit()
        #expect(try await fixture.save().error == nil)
        let later = Data("saved later".utf8)

        #expect(try await fixture.save(later).isRetried)
        try await fixture.recordItems()
        #expect(try await fixture.save(later).error == nil)

        #expect(fixture.copies == [mine, later])
        #expect(fixture.file?.contents == theirs)
    }

    /// The Mac still has the first edit then, so another one must not replace the server's version.
    @Test func anEditMadeBeforeTheServersVersionArrivedIsKeptToo() async throws {
        let fixture = try await UnknownItemFixture.withAChangedFile()
        defer { fixture.finish() }
        try await fixture.refuseEdit()
        let version = try #require(try await fixture.save().version)
        fixture.server.answer { $0.method == "GET" ? .init(status: 503, body: Data()) : nil }
        #expect(await fixture.fetch().error != nil)
        fixture.server.answer(with: nil)
        let later = Data("saved later".utf8)

        _ = try await fixture.save(later, basedOn: version)
        try await fixture.recordItems()
        #expect(try await fixture.save(later, basedOn: version).error == nil)

        #expect(fixture.copies == [mine, later])
        #expect(fixture.file?.contents == theirs)
    }

    @Test func theSameEditOnTheServerNeedsNoCopy() async throws {
        let fixture = try await UnknownItemFixture.withAChangedFile()
        defer { fixture.finish() }
        #expect(try await fixture.save().isRetried)
        fixture.server[path]?.contents = mine
        fixture.server[path]?.checksum = fixture.server.requests(method: "PUT").last?.headers["OC-Checksum"]
        try await fixture.recordItems()

        let answer = try await fixture.save()

        #expect(answer.error == nil)
        #expect(answer.version == "v2")
        #expect(fixture.copies.isEmpty)
    }

    /// The edit stays on this Mac, and the user is told.
    @Test func aCopyTheServerRefusesIsAFailure() async throws {
        let fixture = try await UnknownItemFixture.withAChangedFile()
        defer { fixture.finish() }
        try await fixture.refuseEdit()
        fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(403, "Forbidden") : nil }

        let answer = try await fixture.save()

        #expect((answer.error as? NSFileProviderError)?.code == .cannotSynchronize)
        #expect(!answer.fetchesContents)
        #expect(fixture.manager.itemMetadata(ocId: reportID)?.retainsLocalUpload == true)
        #expect(try fixture.manager.openFailures().totalCount == 1)
    }
}
