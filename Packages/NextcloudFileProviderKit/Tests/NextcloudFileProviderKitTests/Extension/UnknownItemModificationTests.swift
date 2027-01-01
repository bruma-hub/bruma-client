//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import Testing
import UniformTypeIdentifiers

/// An edit of an item the metadata database does not know, as after the database was replaced.
/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    @Test func anEditOfAnUnknownItemUploadsToTheSameFile() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        let (identifier, error) = try await fixture.modify()

        #expect(error == nil)
        #expect(identifier == UnknownItemFixture.identifier(42))
        #expect(fixture.file?.contents == fixture.edit)
        #expect(fixture.server.requests(method: "PUT").map { $0.headers["If-Match"] } == ["\"v1\""])
    }

    @Test func aDeletedRecordDoesNotDiscardAnEdit() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        var stored = SendableItemMetadata(ocId: UnknownItemFixture.identifier(42), fileName: "Report.txt", account: fixture.server.account)
        stored.serverUrl += "/Folder"
        stored.deleted = true
        stored.syncTime = .distantPast
        try fixture.manager.insertForTesting(stored)

        let (_, error) = try await fixture.modify()

        #expect(error == nil)
        #expect(fixture.file?.contents == fixture.edit)
    }

    @Test func anEditOfAnUnknownItemNeverReplacesANewerVersion() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"]?.etag = "v2"

        let (_, error) = try await fixture.modify()

        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(fixture.file?.contents == Data("server".utf8))
        #expect(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(42))?.retainsLocalUpload == true)
    }

    /// macOS passes no usable version when it never knew one, so nothing proves that the edit is based on the server's file.
    @Test(arguments: [Data(), NSFileProviderItemVersion.beforeFirstSyncComponent, Data("W/\"weak\"".utf8)], [false, true])
    func anEditWithoutAKnownVersionIsAConflict(baseVersion: Data, failsOnConflict: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        let options: NSFileProviderModifyItemOptions = if #available(macOS 26.0, *), failsOnConflict { [.failOnConflict] } else { [] }

        for _ in 0 ..< 2 {
            let (_, error) = try await fixture.modify(baseVersion: baseVersion, options: options)
            if #available(macOS 26.0, *), failsOnConflict {
                #expect((error as? NSFileProviderError)?.code == .localVersionConflictingWithServer)
            } else {
                #expect((error as? CocoaError)?.code == .fileWriteUnknown)
            }
        }
        #expect(fixture.server.requests(method: "PUT").isEmpty)
        #expect(fixture.file?.contents == Data("server".utf8))

        let listing = await Enumerator.readServerUrl(
            fixture.server.account.davFilesUrl + "/Folder",
            account: fixture.server.account,
            remoteInterface: fixture.server.kit,
            dbManager: fixture.manager,
            log: FileProviderLogMock()
        )
        #expect(listing.error == nil)
        #expect(listing.changes?.updated.map(\.ocId).contains(UnknownItemFixture.identifier(42)) == true)

        let (_, error) = try await fixture.modify(options: options)
        #expect(error == nil)
        #expect(fixture.file?.contents == fixture.edit)
    }

    @Test(arguments: [false, true])
    func anEditOfAFileTheServerNoLongerHasBecomesANewFileOnceTheUserAllowsIt(folderIsKnown: Bool) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = nil
        if folderIsKnown {
            var folder = SendableItemMetadata(ocId: UnknownItemFixture.identifier(41), fileName: "Folder", account: fixture.server.account)
            folder.directory = true
            try fixture.manager.insertForTesting(folder)
        }

        #expect(try await (fixture.modify().error as? NSFileProviderError)?.code == .cannotSynchronize)
        #expect(fixture.server.requests(method: "PUT").isEmpty)
        let actions: PendingActions? = await UnknownItemFixture.waitForAnswer { answer in fixture.provider.getPendingActions { answer($0) } }
        let question = try #require(actions?.questions.first)
        let result: QuestionAnswer = await UnknownItemFixture.waitForAnswer { answer in
            fixture.provider.answerQuestion(withIdentifier: question.itemIdentifier, revision: question.revision, choice: .uploadAgain) { result, _ in answer(result) }
        }
        #expect(result == .accepted)

        let (identifier, error) = try await fixture.modify()

        #expect(error == nil)
        let created = try #require(fixture.file)
        #expect(created.contents == fixture.edit)
        #expect(identifier == created.ocId)
        #expect(created.ocId != UnknownItemFixture.identifier(42))
        #expect(fixture.server.requests(method: "PUT").map { $0.headers["If-None-Match"] } == ["*"])
    }

    /// The record has the server's place, which macOS learns with the next working-set changes.
    @Test(arguments: ["Folder/Renamed.txt", "Other/Report.txt"])
    func anEditOfAnUnknownItemMovedOnTheServerWaitsForItsNewPlace(place: String) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Other"] = .init(number: 43, directory: true, etag: "other-1")
        fixture.server.move("Folder/Report.txt", to: place)

        let (_, error) = try await fixture.modify()

        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        #expect(fixture.server.requests(method: "PUT").isEmpty)
        let changes = try #require(fixture.manager.pendingWorkingSetChanges(since: .distantPast))
        #expect(changes.updated.first { $0.ocId == UnknownItemFixture.identifier(42) }?.remotePath() == fixture.server.account.davFilesUrl + "/" + place)

        let (_, retryError) = try await fixture.modify(name: (place as NSString).lastPathComponent, parent: place.hasPrefix("Other") ? 43 : 41)
        #expect(retryError == nil)
        #expect(fixture.server[place]?.contents == fixture.edit)
        #expect(fixture.server.requests(method: "PUT").map { $0.headers["If-Match"] } == ["\"v1\""])
    }

    /// Someone else can have put another file at the same name.
    @Test func aNewFileForAnEditReplacesNothing() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = .init(number: 77, etag: "other", contents: Data("other".utf8))

        let (identifier, error) = try await fixture.modify()

        #expect(error == nil)
        #expect(fixture.file?.contents == Data("other".utf8))
        let copy = try #require(fixture.server["Folder/Report (conflicted copy).txt"])
        #expect(copy.contents == fixture.edit && copy.ocId == identifier)
        #expect(try fixture.manager.questions().map(\.situation) == [.changedOnBothSides])
    }

    enum Obstacle: CaseIterable {
        case searchFails, searchAnswersWithAPage, searchIsTruncated, rootAnswersWithAPage, everythingAnswersWithAPage, unauthorized, folderIsGoneToo
    }

    @Test(arguments: Obstacle.allCases)
    func anEditWaitsWhenNothingCanBeDecided(obstacle: Obstacle) async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        if obstacle == .folderIsGoneToo {
            fixture.server["Folder"] = nil
            fixture.server["Folder/Report.txt"] = nil
        }
        fixture.server.answer { request in
            switch obstacle {
                case .searchFails: request.method == "SEARCH" ? DAVServerMock.davError(503, "ServiceUnavailable") : nil
                case .searchAnswersWithAPage: request.method == "SEARCH" ? .page(200) : nil
                case .searchIsTruncated: request.method == "SEARCH" ? .init(status: 207, body: Data(#"<d:multistatus xmlns:d="DAV:">"#.utf8)) : nil
                case .rootAnswersWithAPage: request.method == "PROPFIND" ? .page(200) : nil
                case .everythingAnswersWithAPage: .page(200)
                case .unauthorized: DAVServerMock.davError(401, "NotAuthenticated")
                case .folderIsGoneToo: nil
            }
        }

        let (_, error) = try await fixture.modify()

        switch error {
            case let error as CocoaError: #expect(error.code == .fileWriteUnknown)
            case let error as NSFileProviderError: #expect([.serverUnreachable, .notAuthenticated].contains(error.code), "\(error)")
            default: Issue.record("Unexpected result: \(String(describing: error))")
        }
        #expect(fixture.server.requests(method: "PUT").isEmpty)
    }

    @Test func aRenameOfAnUnknownItemFindsItOnTheServer() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }

        let (_, error) = try await fixture.modify(fields: [.filename], name: "Renamed.txt")

        // The mock server refuses the MOVE, which shows that it was asked.
        #expect((error as? NSFileProviderError)?.code != .noSuchItem)
        #expect(fixture.server.requests(method: "MOVE").map(\.path) == ["/remote.php/dav/files/user/Folder/Report.txt"])
    }

    @Test func aRenameOfAFileTheServerNoLongerHasRemovesIt() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = nil

        let (_, error) = try await fixture.modify(fields: [.filename], name: "Renamed.txt")

        #expect((error as? NSFileProviderError)?.code == .noSuchItem)
    }

    /// Edits below the folder can still wait to be sent, and macOS would delete them with it.
    @Test func aRenameOfAFolderTheServerNoLongerHasWaitsForAListing() async throws {
        let fixture = UnknownItemFixture()
        defer { fixture.finish() }
        fixture.server["Folder/Report.txt"] = nil

        let (_, error) = try await fixture.modify(fields: [.filename], name: "Renamed", contentType: .folder)

        #expect((error as? CocoaError)?.code == .fileWriteUnknown)
    }
}
