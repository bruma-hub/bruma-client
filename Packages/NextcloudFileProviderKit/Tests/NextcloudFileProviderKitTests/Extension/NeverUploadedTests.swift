//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import os
import Testing
import UniformTypeIdentifiers

private let folderID = UnknownItemFixture.identifier(41)
private let mine = Data("only here".utf8)
private let theirs = Data("theirs".utf8)
private let path = "Folder/New.txt"

/// How a file can be known that the server never had.
enum NeverUploaded: CaseIterable {
    /// Its name was ignored, and a row is kept for it.
    case ignoredBefore
    /// The same, with an identifier like those of the server.
    case ignoredBeforeWithServerIdentifier
    /// The same, held until a listing has it, which none can.
    case waitingForAListing
    case neverSent
    /// The server had no room for it.
    case refused
    /// The connection broke before the answer, and the server does not have it.
    case unconfirmed
    /// After macOS took it for deleted.
    case offeredAsNew
    /// As a change of an item that nobody knows.
    case offeredAsEdit

    var identifier: String { self == .ignoredBeforeWithServerIdentifier ? UnknownItemFixture.identifier(60) : "__fp/fs/docID(60)" }
    var hasRow: Bool { [.ignoredBefore, .ignoredBeforeWithServerIdentifier, .waitingForAListing].contains(self) }
    var isCreation: Bool { [.neverSent, .refused, .unconfirmed, .offeredAsNew].contains(self) }
    var options: NSFileProviderCreateItemOptions { self == .offeredAsNew ? .deletionConflicted : [] }
    /// macOS gives a new file another name itself when its name is taken.
    var getsAnotherNameFromMacOS: Bool { [.neverSent, .refused, .unconfirmed].contains(self) }
}

/// What the server has where the file belongs.
enum PlaceOnServer: CaseIterable {
    case folder, folderOfSomebodyElse, nothing, folderWithTheName
}

/// When that comes about.
enum Moment: CaseIterable {
    /// Before macOS offers the file.
    case first
    /// While the question is open.
    case asked
    /// After Upload Again, before macOS offers it.
    case answered
    /// After an upload that was allowed, and refused by the server.
    case failed
}

private extension UnknownItemFixture {
    func offer(_ file: NeverUploaded, contents: Data = mine, named name: String = "New.txt", inTrash: Bool = false, movedTo folder: NSFileProviderItemIdentifier? = nil) async throws -> (item: String?, error: (any Error)?) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let template = ItemTemplate(file.identifier, name, in: folder ?? (inTrash ? .trashContainer : .init(folderID)), contentType: .plainText)
        let fields: NSFileProviderItemFields = inTrash || folder != nil ? [.contents, .parentItemIdentifier] : [.contents]
        return await Self.waitForAnswer { answer in
            let completion: @Sendable (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void = { item, _, _, error in answer((item?.itemIdentifier.rawValue, error)) }
            if file.isCreation {
                _ = provider.createItem(basedOn: template, fields: fields, contents: url, options: file.options, request: NSFileProviderRequest(), completionHandler: completion)
            } else {
                _ = provider.modifyItem(template, baseVersion: .init(contentVersion: Data(), metadataVersion: Data()), changedFields: fields, contents: url, request: NSFileProviderRequest(), completionHandler: completion)
            }
        }
    }

    /// macOS repeats what passes, and searches for changes meanwhile.
    func offerUntilSettled(_ file: NeverUploaded, inTrash: Bool = false) async throws -> (item: String?, error: (any Error)?) {
        var answer = try await offer(file, inTrash: inTrash)
        for _ in 0 ..< 4 where [.serverUnreachable, nil].contains((answer.error as? NSFileProviderError)?.code) && answer.error != nil {
            try await search()
            answer = try await offer(file, inTrash: inTrash)
        }
        return answer
    }

    func search() async throws {
        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        defer { enumerator.invalidate() }
        let observer = RecordingObserver()
        enumerator.enumerateChanges?(for: observer, from: Enumerator.syncAnchor(at: Date(timeIntervalSinceNow: -60), storeIdentity: manager.storeIdentity))
        _ = try? await observer.identifiers()
    }

    func restarted() throws -> UnknownItemFixture {
        let next = try UnknownItemFixture(restarting: self)
        next.provider.locateItem = { URL(filePath: "/CloudStorage/Test/" + $0.rawValue) }
        return next
    }

    func set(_ place: PlaceOnServer) {
        server[path] = nil
        server["Folder/Report.txt"] = nil
        server["Folder"] = switch place {
            case .nothing: nil
            case .folderOfSomebodyElse: .init(number: 88, directory: true, etag: "again")
            case .folder, .folderWithTheName: .init(number: 41, directory: true, etag: "folder-\(UUID().uuidString)")
        }
        if place == .folderWithTheName { server[path] = .init(number: 77, etag: "theirs", contents: theirs) }
        server[""]?.etag = UUID().uuidString
    }

    func questions() throws -> [PendingQuestion] { try manager.questions() }

    func answerUploadAgain(_ file: NeverUploaded) async throws {
        let question = try #require(try questions().first { $0.itemIdentifier == file.identifier })
        let result: QuestionAnswer = await Self.waitForAnswer { answer in
            provider.answerQuestion(withIdentifier: file.identifier, revision: question.revision, choice: .uploadAgain) { result, _ in answer(result) }
        }
        try #require(result == .accepted)
    }
}

private func isHeld(_ error: (any Error)?) -> Bool { (error as? NSFileProviderError)?.code == .cannotSynchronize }

/// The callbacks read the same process-wide blockSync setting as the tests in this serialized suite.
extension BlockSyncTests {
    /// For such a file, a folder that is there means that it can be uploaded, and never that the file is back.
    @Suite("A file the server never had")
    struct NeverUploadedTests {
        private func fixture(_ file: NeverUploaded) async throws -> UnknownItemFixture {
            let fixture = UnknownItemFixture(offersTrash: true)
            fixture.server.setListsTrash()
            for listed in ["", "/Folder"] {
                let listing = await Enumerator.readServerUrl(
                    fixture.server.account.davFilesUrl + listed, account: fixture.server.account, remoteInterface: fixture.server.kit, dbManager: fixture.manager, log: FileProviderLogMock()
                )
                try #require(listing.error == nil)
            }
            fixture.manager.setMaterializationStates([(ocId: folderID, downloaded: nil, visitedDirectory: true)])
            fixture.provider.locateItem = { URL(filePath: "/CloudStorage/Test/" + $0.rawValue) }
            switch file {
                case .ignoredBefore, .ignoredBeforeWithServerIdentifier, .waitingForAListing:
                    var row = try #require(fixture.manager.itemMetadata(ocId: UnknownItemFixture.identifier(42)))
                    (row.ocId, row.fileId, row.etag, row.uploaded, row.downloaded) = (file.identifier, file.identifier, "", false, true)
                    row.fileProviderContentVersion = nil
                    if file == .waitingForAListing { row.status = Status.uploadAwaitingReconciliation.rawValue }
                    row.apply(fileName: "New.txt")
                    try fixture.manager.insertForTesting(row)
                case .refused, .unconfirmed:
                    fixture.server.answer { request -> DAVServerMock.Reply? in request.method == "PUT" ? (file == .refused ? DAVServerMock.davError(507, "InsufficientStorage") : .offline) : nil }
                    #expect(try await fixture.offer(file).error != nil)
                    fixture.server.answer(with: nil)
                case .neverSent, .offeredAsNew, .offeredAsEdit: break
            }
            return fixture
        }

        @Test(arguments: NeverUploaded.allCases, Moment.allCases)
        func itsFolderDecides(file: NeverUploaded, moment: Moment) async throws {
            for place in PlaceOnServer.allCases {
                let context = "\(place)"
                let fixture = try await fixture(file)
                defer { fixture.finish() }
                if moment != .first {
                    fixture.set(.nothing)
                    #expect(try await isHeld(fixture.offerUntilSettled(file).error), "\(context)")
                    #expect(try fixture.questions().map(\.situation) == [.folderDeletedThere], "\(context)")
                }
                if moment == .answered || moment == .failed { try await fixture.answerUploadAgain(file) }
                if moment == .failed {
                    fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
                    #expect(try await (fixture.offer(file).error as? NSFileProviderError)?.code == .insufficientQuota, "\(context)")
                    fixture.server.answer(with: nil)
                }
                fixture.set(place)
                let earlierPuts = fixture.server.requests(method: "PUT").count
                let earlierUploads = fixture.server.acceptedPuts
                if moment == .asked { await fixture.provider.settleQuestionsAboutDeletions() }

                // Its identifier says that the server gave it out, so the user still decides.
                if moment == .asked, file == .ignoredBeforeWithServerIdentifier, place != .nothing {
                    #expect(try await isHeld(fixture.offerUntilSettled(file).error), "\(context)")
                    #expect(try fixture.questions().count == 1, "\(context)")
                    try await fixture.answerUploadAgain(file)
                }
                let isAllowed = moment == .answered || moment == .failed
                if place == .nothing, !isAllowed {
                    // Nobody creates the folder again without being asked.
                    #expect(try await isHeld(fixture.offerUntilSettled(file).error), "\(context)")
                    #expect(try fixture.questions().map(\.situation) == [.folderDeletedThere], "\(context)")
                    #expect(fixture.server["Folder"] == nil, "\(context)")
                    try await fixture.answerUploadAgain(file)
                }
                let answer = try await fixture.offerUntilSettled(file)

                if place == .folderWithTheName {
                    #expect(fixture.server[path]?.contents == theirs, "\(context)")
                    if file.getsAnotherNameFromMacOS && !isAllowed || file.hasRow && file != .waitingForAListing && moment == .first {
                        #expect((answer.error as? NSFileProviderError)?.code == .filenameCollision, "\(context)")
                        continue
                    }
                    #expect(fixture.server["Folder/New (conflicted copy).txt"]?.contents == mine, "\(context)")
                    // Without an answer it keeps being a new file, which only gets another name.
                    let isKeptAsNew = !isAllowed && [.ignoredBefore, .waitingForAListing].contains(file)
                    #expect(try fixture.questions().map(\.situation) == (isKeptAsNew ? [] : [.changedOnBothSides]), "\(context)")
                    #expect(fixture.server["Folder/New (conflicted copy 2).txt"] == nil, "\(context)")
                } else {
                    #expect(fixture.server[path]?.contents == mine, "\(context)")
                    #expect(answer.item == fixture.server[path]?.ocId, "\(context)")
                    #expect(try fixture.questions().isEmpty, "\(context)")
                }
                #expect(answer.error == nil, "\(context)")
                #expect(fixture.server.acceptedPuts == earlierUploads + 1, "\(context)")
                // A pending copy learns from a refused write that its name, or its folder, is taken or gone.
                #expect(fixture.server.requests(method: "PUT").count <= earlierPuts + 2, "\(context)")
                #expect(fixture.server.files(in: "Folder").values.count { $0 == mine } == 1, "\(context)")
                #expect(fixture.manager.itemMetadata(ocId: file.identifier).map { !$0.deleted } != true, "\(context)")
                #expect(try fixture.manager.openFailures().failures.filter { $0.itemIdentifier == file.identifier }.isEmpty, "\(context)")
            }
        }

        /// The server has the allowed upload, and macOS never heard of it.
        @Test(arguments: NeverUploaded.allCases, [false, true])
        func anUploadWhoseAnswerWasLostIsNotSentTwice(file: NeverUploaded, restarts: Bool) async throws {
            var fixture = try await fixture(file)
            defer { fixture.finish() }
            fixture.set(.nothing)
            #expect(try await isHeld(fixture.offerUntilSettled(file).error))
            try await fixture.answerUploadAgain(file)
            let isSent = OSAllocatedUnfairLock(initialState: false)
            fixture.server.run { [server = fixture.server] request in
                guard request.method == "PUT", server["Folder"] != nil, !isSent.withLock({ $0 }) else { return }
                server[path] = .init(number: 9700, etag: "arrived", contents: mine)
                isSent.withLock { $0 = true }
            }
            fixture.server.answer { _ in isSent.withLock { $0 } ? .offline : nil }
            #expect(try await fixture.offer(file).error != nil)
            try #require(isSent.withLock { $0 })
            fixture.server.run(beforeAnswer: nil)
            fixture.server.answer(with: nil)
            let puts = fixture.server.requests(method: "PUT").count
            if restarts { fixture = try fixture.restarted() }

            // A file nobody can tell from it is a question.
            var answer = try await fixture.offerUntilSettled(file)
            if isHeld(answer.error), let question = try fixture.questions().first, question.situation == .unconfirmedUpload {
                #expect(try fixture.manager.answerQuestion(ofItem: file.identifier, revision: question.revision, choice: .tryAgain) == .accepted)
                answer = try await fixture.offerUntilSettled(file)
            }

            #expect(answer.error == nil)
            #expect(answer.item == UnknownItemFixture.identifier(9700))
            #expect(fixture.server.files(in: "Folder") == ["New.txt": mine])
            #expect(fixture.server.requests(method: "PUT").count == puts)
            #expect(try fixture.questions().isEmpty)
        }

        /// The process ends before macOS offers it again.
        @Test(arguments: NeverUploaded.allCases, PlaceOnServer.allCases)
        func theAnswerOutlivesARestart(file: NeverUploaded, place: PlaceOnServer) async throws {
            var fixture = try await fixture(file)
            defer { fixture.finish() }
            fixture.set(.nothing)
            #expect(try await isHeld(fixture.offerUntilSettled(file).error))
            try await fixture.answerUploadAgain(file)
            fixture = try fixture.restarted()
            fixture.set(place)

            #expect(try await fixture.offerUntilSettled(file).error == nil)

            let files = fixture.server.files(in: "Folder")
            #expect(files == (place == .folderWithTheName ? ["New.txt": theirs, "New (conflicted copy).txt": mine] : ["New.txt": mine]))
            #expect(try fixture.questions().map(\.situation) == (place == .folderWithTheName ? [.changedOnBothSides] : []))
        }

        /// The user discards it while it waits, before or after an upload the server refused.
        @Test(arguments: [NeverUploaded.ignoredBefore, .ignoredBeforeWithServerIdentifier], [false, true])
        func discardedItStaysInTheTrash(file: NeverUploaded, isAfterAFailure: Bool) async throws {
            let fixture = try await fixture(file)
            defer { fixture.finish() }
            fixture.set(.nothing)
            #expect(try await isHeld(fixture.offerUntilSettled(file).error))
            if isAfterAFailure {
                try await fixture.answerUploadAgain(file)
                fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
                _ = try await fixture.offer(file)
                fixture.server.answer(with: nil)
            }
            let puts = fixture.server.requests(method: "PUT").count
            fixture.provider.locateItem = { URL(filePath: "/CloudStorage/Test/.Trash/" + $0.rawValue) }

            #expect(try await (fixture.offerUntilSettled(file, inTrash: true).error as? NSFileProviderError)?.code == .excludedFromSync)
            #expect(fixture.server.requests(method: "PUT").count == puts)
            #expect(fixture.server[path] == nil)
        }

        /// The user takes it out of the deleted folder while it waits, or while the allowed upload failed.
        @Test(arguments: [NeverUploaded.ignoredBefore, .ignoredBeforeWithServerIdentifier, .waitingForAListing], [false, true])
        func movedToAnotherFolderItIsUploadedThere(file: NeverUploaded, isAfterAFailure: Bool) async throws {
            let fixture = try await fixture(file)
            defer { fixture.finish() }
            fixture.set(.nothing)
            #expect(try await isHeld(fixture.offerUntilSettled(file).error))
            if isAfterAFailure {
                try await fixture.answerUploadAgain(file)
                fixture.server.answer { $0.method == "PUT" ? DAVServerMock.davError(507, "InsufficientStorage") : nil }
                _ = try await fixture.offer(file)
                fixture.server.answer(with: nil)
                fixture.set(.nothing)
            }

            var answer = try await fixture.offer(file, movedTo: .rootContainer)
            if file == .ignoredBeforeWithServerIdentifier {
                // Its identifier says that the server gave it out, so the user decides about it in the other folder, too.
                #expect(isHeld(answer.error))
                #expect(try fixture.questions().map(\.situation) == [.fileDeletedThere])
                try await fixture.answerUploadAgain(file)
                answer = try await fixture.offer(file, movedTo: .rootContainer)
            }

            #expect(answer.error == nil)
            #expect(fixture.server["New.txt"]?.contents == mine)
            #expect(fixture.server["Folder"] == nil)
            #expect(try fixture.questions().isEmpty)
        }

        /// A listing after an interrupted attempt must not make it two files beside the other one.
        @Test(arguments: [NeverUploaded.ignoredBefore, .ignoredBeforeWithServerIdentifier, .waitingForAListing])
        func anInterruptedAttemptBesideAnotherFileIsNotSentTwice(file: NeverUploaded) async throws {
            let fixture = try await fixture(file)
            defer { fixture.finish() }
            fixture.set(.nothing)
            #expect(try await isHeld(fixture.offerUntilSettled(file).error))
            try await fixture.answerUploadAgain(file)
            fixture.set(.folderWithTheName)
            let earlierPuts = fixture.server.requests(method: "PUT").count
            let isSent = OSAllocatedUnfairLock(initialState: false)
            fixture.server.answer { request in
                if request.method == "PUT" { isSent.withLock { $0 = true } }
                return request.method != "PUT" && isSent.withLock { $0 } ? .offline : nil
            }
            #expect(try await fixture.offer(file).error != nil)
            #expect(fixture.server["Folder/New (conflicted copy).txt"]?.contents == mine)
            fixture.server.answer(with: nil)

            try await fixture.search()
            // macOS learned the name the listing gave it.
            let name = try #require(fixture.manager.itemMetadata(ocId: file.identifier)).fileName
            let answer = try await fixture.offer(file, named: name)

            #expect(answer.error == nil)
            #expect(fixture.server.requests(method: "PUT").count == earlierPuts + 1)
            #expect(fixture.server["Folder/New (conflicted copy 2).txt"] == nil)
            #expect(fixture.server[path]?.contents == theirs)
            #expect(try fixture.questions().map(\.situation) == [.changedOnBothSides])
        }

        /// The same, but somebody did something to the copy before the listing.
        @Test(arguments: [NeverUploaded.ignoredBefore, .ignoredBeforeWithServerIdentifier, .waitingForAListing], ["locked", "saved over", "deleted"])
        func theCopyOfAnInterruptedAttemptIsLookedAt(file: NeverUploaded, change: String) async throws {
            let fixture = try await fixture(file)
            defer { fixture.finish() }
            let copyPath = "Folder/New (conflicted copy).txt"
            let later = Data("saved over the copy".utf8)
            fixture.set(.nothing)
            #expect(try await isHeld(fixture.offerUntilSettled(file).error))
            try await fixture.answerUploadAgain(file)
            fixture.set(.folderWithTheName)
            let isSent = OSAllocatedUnfairLock(initialState: false)
            fixture.server.answer { request in
                if request.method == "PUT" { isSent.withLock { $0 = true } }
                return request.method != "PUT" && isSent.withLock { $0 } ? .offline : nil
            }
            #expect(try await fixture.offer(file).error != nil)
            fixture.server.answer(with: nil)
            try #require(fixture.server[copyPath]?.contents == mine)
            fixture.server[copyPath]?.checksum = nil
            fixture.server[copyPath]?.etag = change
            switch change {
                case "saved over": fixture.server[copyPath]?.contents = later
                case "deleted": fixture.server[copyPath] = nil
                default: break
            }

            try await fixture.search()
            var answer = try await fixture.offer(file, named: #require(fixture.manager.itemMetadata(ocId: file.identifier)).fileName)
            for _ in 0 ..< 3 where answer.error != nil {
                if isHeld(answer.error) {
                    // Nothing has the edit, and the identifier says that the server gave it out, so the user decides again.
                    #expect(file == .ignoredBeforeWithServerIdentifier && change != "locked")
                    try await fixture.answerUploadAgain(file)
                }
                try await fixture.search()
                answer = try await fixture.offer(file, named: #require(fixture.manager.itemMetadata(ocId: file.identifier)).fileName)
            }

            #expect(answer.error == nil)
            let files = fixture.server.files(in: "Folder").values
            #expect(files.count { $0 == mine } == 1)
            #expect(files.contains(theirs) && files.contains(later) == (change == "saved over"))
        }

        /// The upload was allowed, and nobody knows whether it arrived.
        @Test(arguments: [NeverUploaded.ignoredBefore, .ignoredBeforeWithServerIdentifier], [PlaceOnServer.folder, .nothing])
        func anUnconfirmedUploadCanBeTriedAgain(file: NeverUploaded, place: PlaceOnServer) async throws {
            let fixture = try await fixture(file)
            defer { fixture.finish() }
            fixture.set(.nothing)
            #expect(try await isHeld(fixture.offerUntilSettled(file).error))
            try await fixture.answerUploadAgain(file)
            fixture.server.answer { $0.method == "PUT" ? .init(status: 504) : nil }
            #expect(try await isHeld(fixture.offerUntilSettled(file).error))
            fixture.server.answer(with: nil)
            let question = try #require(try fixture.questions().first)
            #expect(question.situation == .unconfirmedUpload)
            if place == .nothing { fixture.set(.nothing) }

            #expect(try fixture.manager.answerQuestion(ofItem: file.identifier, revision: question.revision, choice: .tryAgain) == .accepted)
            var answer = try await fixture.offerUntilSettled(file)
            if place == .nothing {
                #expect(isHeld(answer.error))
                #expect(try fixture.questions().map(\.situation) == [.folderDeletedThere])
                try await fixture.answerUploadAgain(file)
                answer = try await fixture.offerUntilSettled(file)
            }

            #expect(answer.error == nil)
            #expect(fixture.server[path]?.contents == mine)
            #expect(try fixture.questions().isEmpty)
        }
    }
}
