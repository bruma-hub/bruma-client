// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import FileProvider
import NextcloudFileProviderXPC
import Synchronization
import Testing

@MainActor @Suite("Engine connection", .timeLimit(.minutes(1)))
struct EngineConnectionTests {
    private let events = IgnoredEvents()
    private let peer = EnginePeer(identifier: "domain")
    private let credentials = EngineCredentials(
        loginName: "user", userID: "user", password: "secret", server: URL(string: "https://cloud.example.com")!
    )

    private func makeConnection(
        requestLimit: Duration = .seconds(5), lookUpService: @escaping EngineConnection.ServiceLookup
    ) -> EngineConnection {
        EngineConnection(
            domain: NSFileProviderDomain(identifier: .init("domain"), displayName: "Domain"),
            receiver: EngineReceiver(events: events),
            requestLimit: requestLimit,
            lookUpService: lookUpService
        )
    }

    /// Waits for a condition that another process queue makes true.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0 ..< 200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func sendsTheDeletionWarningOnceConnected() async throws {
        let connection = makeConnection { [peer] in $0(peer, nil) }
        connection.warnBeforeDeleting(.always)
        try await connection.connect()
        connection.warnBeforeDeleting(.above50)
        #expect(await eventually { peer.state.withLock { $0.deletionWarningLimits } == [50] })
    }

    @Test func forgettingThePasswordKeepsTheListsOfTheEngine() async throws {
        let connection = makeConnection { [peer] in $0(peer, nil) }
        try await connection.connect()
        // The peer refuses the request which also deletes the lists.
        #expect(await connection.deletePassword())
    }

    @Test func connectsAndConfigures() async throws {
        let connection = makeConnection { [peer] in $0(peer, nil) }
        try await connection.connect()
        #expect(await connection.isAlive())
        try await connection.configure(credentials, ignoring: ["*.tmp"])
        #expect(peer.configuredUsers == ["user"])
        #expect(peer.state.withLock { $0.ignoreLists } == [["*.tmp"]])
        connection.invalidate()
    }

    @Test(arguments: [AccountSetupError.Code.connection, .invalidCredentials, .differentAccount])
    func configureReportsWhyTheEngineDidNotSetUpTheAccount(code: AccountSetupError.Code) async throws {
        peer.state.withLock { $0.setupReply = .answer(AccountSetupError(code)) }
        let connection = makeConnection { [peer] in $0(peer, nil) }
        try await connection.connect()

        let error = await #expect(throws: AccountSetupError.self) { try await connection.configure(credentials, ignoring: []) }

        #expect(error?.code == code)
        #expect(await connection.isAlive())
        connection.invalidate()
    }

    @Test func configureWithoutAConnectionIsRefused() async {
        let connection = makeConnection { [peer] in $0(peer, nil) }
        await #expect(throws: EngineError.notConnected) { try await connection.configure(credentials, ignoring: []) }
    }

    @Test(arguments: [false, true])
    func configureStopsWhenTheConnectionEndsBeforeTheReply(byThePeer: Bool) async throws {
        let (connection, configuring) = try await configureWithoutReply()

        if byThePeer { peer.dropConnections() } else { connection.invalidate() }

        await #expect(throws: EngineError.notConnected) { try await configuring.value }
    }

    @Test func configureStopsWhenAnotherConnectStarts() async throws {
        let (connection, configuring) = try await configureWithoutReply()

        try await connection.connect()

        await #expect(throws: EngineError.notConnected) { try await configuring.value }
        #expect(await connection.isAlive())
        connection.invalidate()
    }

    @Test func cancellationStopsConfiguring() async throws {
        let (connection, configuring) = try await configureWithoutReply()

        configuring.cancel()

        await #expect(throws: CancellationError.self) { try await configuring.value }
        #expect(await connection.isAlive())
        connection.invalidate()
    }

    /// Returns once the engine has the account and the caller waits for a reply that never comes.
    private func configureWithoutReply() async throws -> (EngineConnection, Task<Void, any Error>) {
        peer.state.withLock { $0.setupReply = .never }
        let connection = makeConnection { [peer] in $0(peer, nil) }
        try await connection.connect()
        let configuring = Task { try await connection.configure(credentials, ignoring: []) }
        try #require(await eventually { peer.configuredUsers == ["user"] })
        return (connection, configuring)
    }

    @Test func refusesTheServiceOfAnotherDomain() async {
        let other = EnginePeer(identifier: "other")
        let connection = makeConnection { $0(other, nil) }
        await #expect(throws: EngineError.wrongDomain) { try await connection.connect() }
        #expect(await eventually { other.endedConnections == 1 })
    }

    @Test func invalidateDuringTheServiceLookupStopsConnecting() async {
        let lookup = Gate()
        let connection = makeConnection { [peer] completion in lookup.hold { completion(peer, nil) } }
        let connecting = Task { try await connection.connect() }
        await lookup.reached()

        connection.invalidate()
        lookup.open()

        await #expect(throws: EngineError.notConnected) { try await connecting.value }
        await #expect(throws: EngineError.notConnected) { try await connection.configure(credentials, ignoring: []) }
        #expect(peer.configuredUsers.isEmpty)
        #expect(peer.acceptedConnections == 0)
    }

    @Test func invalidateWhileOpeningStopsConnecting() async {
        let service = GatedService(peer: peer)
        let connection = makeConnection { $0(service, nil) }
        let connecting = Task { try await connection.connect() }
        await service.gate.reached()

        connection.invalidate()
        service.gate.open()

        await #expect(throws: EngineError.notConnected) { try await connecting.value }
        await #expect(throws: EngineError.notConnected) { try await connection.configure(credentials, ignoring: []) }
        #expect(peer.configuredUsers.isEmpty)
        #expect(peer.acceptedConnections == 0)
    }

    @Test func invalidateDuringIdentificationStopsConnecting() async {
        let slow = EnginePeer(identifier: "domain", identifierDelay: 0.5)
        let connection = makeConnection { $0(slow, nil) }
        var interruptions = 0
        connection.onInterruption = { interruptions += 1 }
        let connecting = Task { try await connection.connect() }
        #expect(await eventually { slow.acceptedConnections == 1 })

        connection.invalidate()

        await #expect(throws: EngineError.notConnected) { try await connecting.value }
        #expect(await eventually { slow.endedConnections == 1 })
        #expect(interruptions == 0)
    }

    @Test func cancellationStopsConnecting() async {
        let lookup = Gate()
        let connection = makeConnection { [peer] completion in lookup.hold { completion(peer, nil) } }
        let connecting = Task { try await connection.connect() }
        await lookup.reached()

        connecting.cancel()
        lookup.open()

        await #expect(throws: CancellationError.self) { try await connecting.value }
        #expect(peer.acceptedConnections == 0)
    }

    @Test func theLaterOfTwoOverlappingConnectsWins() async throws {
        let first = GatedService(peer: peer)
        let second = GatedService(peer: peer)
        var services = [first, second]
        let connection = makeConnection { $0(services.removeFirst(), nil) }

        let earlier = Task { try await connection.connect() }
        await first.gate.reached()
        let later = Task { try await connection.connect() }
        await second.gate.reached()

        second.gate.open()
        try await later.value
        first.gate.open()

        await #expect(throws: EngineError.notConnected) { try await earlier.value }
        #expect(await connection.isAlive())
        #expect(peer.acceptedConnections == 1)
        #expect(peer.endedConnections == 0)
        connection.invalidate()
    }

    @Test func interruptionIsReportedOnce() async throws {
        let connection = makeConnection { [peer] in $0(peer, nil) }
        var interruptions = 0
        connection.onInterruption = { interruptions += 1 }
        try await connection.connect()

        peer.dropConnections()

        #expect(await eventually { interruptions == 1 })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(interruptions == 1)
        #expect(await connection.isAlive() == false)
    }

    @Test func invalidateIsNotReportedAsAnInterruption() async throws {
        let connection = makeConnection { [peer] in $0(peer, nil) }
        var interruptions = 0
        connection.onInterruption = { interruptions += 1 }
        try await connection.connect()

        connection.invalidate()

        #expect(await eventually { peer.endedConnections == 1 })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(interruptions == 0)
    }

    @Test func aConnectionOpenedAfterTheTimeLimitIsEnded() async {
        let service = GatedService(peer: peer)
        let connection = makeConnection(requestLimit: .milliseconds(200)) { $0(service, nil) }
        await #expect(throws: EngineError.timedOut) { try await connection.connect() }

        service.gate.open()

        #expect(service.isOpenedConnectionEnded)
        #expect(await connection.isAlive() == false)
    }

    @Test func anIdentifierAfterTheTimeLimitIsIgnored() async {
        let slow = EnginePeer(identifier: "domain", identifierDelay: 0.6)
        let connection = makeConnection(requestLimit: .milliseconds(200)) { $0(slow, nil) }
        await #expect(throws: EngineError.timedOut) { try await connection.connect() }
        try? await Task.sleep(for: .milliseconds(600))
        #expect(await connection.isAlive() == false)
        #expect(await eventually { slow.endedConnections == 1 })
    }

    @Test func droppingTheObjectEndsTheConnection() async throws {
        var connection: EngineConnection? = makeConnection { [peer] in $0(peer, nil) }
        try await connection?.connect()
        #expect(peer.endedConnections == 0)
        connection = nil
        #expect(await eventually { peer.endedConnections == 1 })
    }
}

@MainActor struct OpenFailureListTests {
    private let peer = EnginePeer(identifier: "domain")

    private func connect(events: any EngineEvents = IgnoredEvents()) async throws -> EngineConnection {
        let connection = EngineConnection(
            domain: NSFileProviderDomain(identifier: .init("domain"), displayName: ""), receiver: EngineReceiver(events: events),
            requestLimit: .seconds(5)
        ) { [peer] in $0(peer, nil) }
        try await connection.connect()
        return connection
    }

    private func failure(_ operation: SyncOperationKind, _ kind: SyncFailureKind, _ path: String?, at time: Double = 0) -> OpenFailure {
        OpenFailure(
            itemIdentifier: "id", operation: operation, kind: kind, name: path.map { ($0 as NSString).lastPathComponent } ?? "",
            path: path, date: Date(timeIntervalSinceReferenceDate: time)
        )
    }

    @Test func recentTransfersAndBytesArriveFromTheEngine() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 0)
        peer.state.withLock {
            $0.recent = TransferRecordList(records: [
                TransferRecord(itemIdentifier: "a", kind: .uploaded, name: "a.txt", path: "Docs/a.txt", date: date),
                // From a newer engine.
                TransferRecord(itemIdentifier: "c", kind: TransferKind(rawValue: 99)!, name: "c.txt", path: nil, date: date),
            ])
            $0.pendingActions = PendingActions(operations: [QueuedOperation(
                itemIdentifier: "b", operation: .fetch, purpose: .download, name: "b.txt", path: nil, waitingSince: nil, canBeCancelled: true,
                completedBytes: 34, totalBytes: 80
            )], cancelledUploads: [], questions: [])
        }
        let connection = try await connect()

        #expect(await connection.recentTransfers() == [RecentTransfer(id: "a", kind: .uploaded, name: "a.txt", path: "Docs/a.txt", date: date)])
        #expect(try await connection.runningDownloads().map(\.transferred) == [TransferredBytes(completed: 34, total: 80)])
        connection.invalidate()
    }

    @Test func theListArrivesWithReasonsAndTotal() async throws {
        let connection = try await connect()
        peer.state.withLock {
            $0.failures = OpenFailureList(
                failures: [failure(.create, .storageFull, "Docs/b.mov"), failure(.fetch, .serverUnreachable, "a.txt"), failure(.scan, .temporary, nil)],
                totalCount: 9, hasReadRemoteChanges: false
            )
        }
        let report = try #require(await connection.openFailures())
        #expect(report.total == 9)
        #expect(!report.hasReadRemoteChanges)
        #expect(report.problems.map(\.path) == ["", "a.txt", "Docs/b.mov"])
        #expect(report.problems.map(\.isQuota) == [false, false, true])
        #expect(report.problems.map(\.waitsForServer) == [false, true, false])
        #expect(report.problems.map(\.isReading) == [true, false, false])
        #expect(report.problems.map(\.itemIdentifier) == [nil, "id", "id"], "The scan concerns no item.")
    }

    @Test func whatIsKeptDownloadedArrives() async throws {
        let connection = try await connect()
        let cases: [(Bool, Bool, Int, KeptDownloads)] = [
            (true, false, 2, .checking), (true, true, 2, .checking), (false, false, 1240, .missing(1240)), (false, false, 0, .complete),
            (false, true, 3, .unreadable(3)), (false, true, 0, .unreadable(0))
        ]
        for (isListing, isUnreadable, missing, kept) in cases {
            peer.state.withLock {
                $0.failures = OpenFailureList(
                    failures: [], totalCount: 0, hasReadRemoteChanges: true, isAwaitingImport: false,
                    hasKeptItems: true, isListingKeptItems: isListing, missingKeptFiles: missing,
                    hasUnreadableKeptFolders: isUnreadable
                )
            }
            #expect(await connection.openFailures()?.kept == kept)
        }
    }

    @Test func theFactsForAProblemReportKeepTheOperationTheErrorAndTheTime() async throws {
        let connection = try await connect()
        peer.state.withLock {
            $0.failures = OpenFailureList(failures: [failure(.create, .storageFull, "Docs/b.mov", at: 60)], totalCount: 3, hasReadRemoteChanges: true)
            $0.serverVersion = "31.0.4"
        }

        let facts = try await connection.reportFacts()

        #expect(facts == EngineFacts(
            failures: [.init(
                itemIdentifier: "id", operation: "create", error: "server storage full", name: "b.mov", path: "Docs/b.mov",
                date: Date(timeIntervalSinceReferenceDate: 60)
            )],
            total: 3, serverVersion: "31.0.4"
        ))
        peer.state.withLock { $0.failures = nil }
        #expect(try await connection.reportFacts().failures == nil)
    }

    @Test func theReportSaysThatMacOSHasNotFinished() async throws {
        let connection = try await connect()
        peer.state.withLock { $0.failures = OpenFailureList(failures: [], totalCount: 0, hasReadRemoteChanges: false, isAwaitingImport: true) }
        #expect(try #require(await connection.openFailures()).isAwaitingImport)
    }

    /// The app lists what the engine and macOS report as one item, so both must give the same reason.
    @Test(arguments: [
        (SyncFailureKind.inTrash, CocoaError.Code.fileWriteVolumeReadOnly, "This item is in the Trash. Restore it to sync your changes."),
        (.neverDownloaded, .fileReadNoSuchFile, "This item cannot be restored. The server no longer has it, and its contents are not on this Mac."),
        (.unconfirmedUpload, .fileWriteFileExists, "The upload of “a.txt” couldn’t be confirmed. The server may or may not have it."),
        (.deletedOnServer, .fileNoSuchFile, "This item was deleted on the server. Your changes are only on this Mac."),
    ])
    func anItemHasTheReasonMacOSReports(kind: SyncFailureKind, code: CocoaError.Code, reason: String) async throws {
        let connection = try await connect()
        peer.state.withLock { $0.failures = OpenFailureList(failures: [failure(.modify, kind, "a.txt")], totalCount: 1, hasReadRemoteChanges: true) }
        let error = NSFileProviderError(.cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(code) as NSError])

        let reasons = try #require(await connection.openFailures()).problems.map(\.reason)
        #expect(reasons == [reason])
        #expect(reasons == [SyncProblem(path: "a.txt", name: "a.txt", error: error)?.reason])
    }

    @Test func aFileNeverUploadedInATrashedFolderSaysWhatToRestore() async throws {
        let connection = try await connect()
        peer.state.withLock { $0.failures = OpenFailureList(failures: [failure(.create, .inTrash, "a.txt")], totalCount: 1, hasReadRemoteChanges: true) }

        let reasons = try #require(await connection.openFailures()).problems.map(\.reason)
        #expect(reasons == ["This file was never uploaded. Restore its folder to upload it."])
    }

    @Test func onlyDownloadsThatCanStillSucceedWait() async throws {
        let connection = try await connect()
        peer.state.withLock {
            $0.failures = OpenFailureList(
                failures: [
                    failure(.fetch, .serverUnreachable, "Docs/b.mov", at: 5), failure(.fetch, .temporary, "a.txt", at: 4),
                    failure(.fetch, .notPermitted, "c.txt"), failure(.fetch, .neverDownloaded, "d.txt"), failure(.modify, .serverUnreachable, "e.txt"),
                ], totalCount: 5, hasReadRemoteChanges: true
            )
        }
        let report = try #require(await connection.openFailures())
        #expect(report.waitingDownloads == [
            QueueItem(id: "id", name: "b.mov", path: "Docs/b.mov", state: .waiting(since: Date(timeIntervalSinceReferenceDate: 5))),
            QueueItem(id: "id", name: "a.txt", path: "a.txt", state: .waiting(since: Date(timeIntervalSinceReferenceDate: 4))),
        ])
        #expect(report.problems.count == 5)
        #expect(report.isComplete)
    }

    @Test func runningDownloadsArrive() async throws {
        let connection = try await connect()
        #expect(try await connection.runningDownloads().isEmpty)
        peer.state.withLock {
            $0.pendingActions = PendingActions(operations: [
                QueuedOperation(itemIdentifier: "1", operation: .fetch, purpose: .download, name: "a.txt", path: "Docs/a.txt", waitingSince: nil, canBeCancelled: true),
                QueuedOperation(itemIdentifier: "2", operation: .fetch, purpose: .download, name: "", path: nil, waitingSince: nil, canBeCancelled: true),
                QueuedOperation(itemIdentifier: "3", operation: .modify, purpose: .upload, name: "b.txt", path: "b.txt", waitingSince: nil, canBeCancelled: true),
            ], cancelledUploads: [], questions: [])
        }
        #expect(try await connection.runningDownloads() == [
            QueueItem(id: "1", name: "a.txt", path: "Docs/a.txt", state: .inProgress), QueueItem(id: "2", name: "", path: "", state: .inProgress),
        ])
        connection.invalidate()
        await #expect(throws: EngineError.notConnected) { try await connection.runningDownloads() }
    }

    @Test func aCancellationHasItsAnswer() async throws {
        let connection = try await connect()
        #expect(try await connection.cancelDownload(of: "1") == .cancelled)
        peer.state.withLock { $0.cancellation = (.alreadyFinished, nil) }
        #expect(try await connection.cancelDownload(of: "2") == .alreadyFinished)
        peer.state.withLock { $0.cancellation = (.failed, AccountSetupError(.databaseUnavailable)) }
        await #expect(throws: AccountSetupError.self) { try await connection.cancelDownload(of: "3") }
        #expect(peer.state.withLock { $0.cancelled } == ["1", "2", "3"])
    }

    @Test func theDatabaseProblemAndItsAnswerCross() async throws {
        let connection = try await connect()
        #expect(try await connection.databaseProblem() == nil)
        peer.state.withLock {
            $0.databaseFault = DatabaseFault(kind: .damaged, losses: DatabaseLosses(items: 2, exclusionMarks: 0, unfinishedUploads: -1, failures: 0), reason: nil)
            $0.databaseLosses = DatabaseLosses(items: 2, exclusionMarks: 0, unfinishedUploads: 0, failures: 0)
        }

        let problem = try #require(try await connection.databaseProblem())

        #expect(problem.kind == .damaged(.init(items: 2, uploads: nil)))
        #expect(try await connection.answerDatabaseProblem(problem, with: .repair) == .init(items: 2))
        #expect(peer.state.withLock { $0.databaseChoices } == [.repair])
        peer.state.withLock { $0.unseenLosses = DatabaseLosses(items: 2, exclusionMarks: 0, unfinishedUploads: 0, failures: 0) }
        let unseen = try #require(try await connection.databaseLosses())
        #expect(unseen == .init(items: 2))
        try await connection.acknowledgeDatabaseLosses(unseen)
        #expect(peer.state.withLock { $0.acknowledgedItems } == [2])
    }

    @Test func theWishToBeOfferedTheItemsAgainArrives() async throws {
        let connection = try await connect()

        try await connection.offerItemsAgain()

        #expect(peer.state.withLock { $0.requestsForItems } == 1)
    }

    @Test func theQueueArrives() async throws {
        let connection = try await connect()
        let date = Date(timeIntervalSinceReferenceDate: 5)
        func operation(_ id: String, _ kind: SyncOperationKind, _ purpose: QueuedOperationPurpose, since: Date? = date, canBeCancelled: Bool = true) -> QueuedOperation {
            QueuedOperation(itemIdentifier: id, operation: kind, purpose: purpose, name: "a.txt", path: id == "2" ? nil : "Docs/a.txt", waitingSince: since, canBeCancelled: canBeCancelled)
        }
        peer.state.withLock {
            $0.pendingActions = PendingActions(operations: [
                operation("0", .fetch, .download, since: nil), operation("1", .create, .upload, since: nil), operation("2", .modify, .upload), operation("3", .delete, .deletion),
                operation("4", .modify, .deletion), operation("5", .modify, .change, canBeCancelled: false), operation("7", .create, .change, canBeCancelled: false),
            ], cancelledUploads: [CancelledUpload(itemIdentifier: "6", name: "b.txt", path: nil, revision: 8, date: date)], questions: [])
        }
        func item(_ id: String, _ kind: QueueItem.Kind, _ state: QueueItem.State = .waiting(since: date), canCancel: Bool = true) -> QueueItem {
            QueueItem(id: id, name: "a.txt", path: id == "2" ? "a.txt" : "Docs/a.txt", state: state, kind: kind, canCancel: canCancel)
        }
        var newFolder = item("7", .change, canCancel: false)
        newFolder.isNewFolder = true
        #expect(try await connection.changes() == [
            item("1", .upload, .inProgress), item("2", .upload), item("3", .deletion(toTrash: false)), item("4", .deletion(toTrash: true)), item("5", .change, canCancel: false), newFolder,
        ])
        let onlyHere = OnlyHere(id: "6", name: "b.txt", path: "b.txt", revision: 8, date: date)
        #expect(try await connection.onlyHere() == [onlyHere])
        peer.state.withLock { $0.failures = OpenFailureList(failures: [], totalCount: 0, hasReadRemoteChanges: true) }
        #expect(await connection.openFailures()?.onlyHere == [onlyHere])
        #expect(await connection.openFailures()?.waitingUploads == ["2"])

        for (result, expected) in [(OperationCancellation.cancelled, CancelResult.cancelled), (.alreadyFinished, .alreadyFinished), (.unconfirmed, .unconfirmed)] {
            peer.state.withLock { $0.cancellation = (result, nil) }
            #expect(try await connection.cancel(item("1", .upload)) == expected)
        }
        _ = try await connection.cancel(item("3", .deletion(toTrash: false)))
        _ = try await connection.cancel(item("4", .deletion(toTrash: true)))
        #expect(peer.state.withLock { $0.cancelledChanges.map(\.operation) } == [.modify, .modify, .modify, .delete, .modify])
        #expect(try await connection.upload(onlyHere) == .accepted)
        #expect(peer.state.withLock { $0.answered.map(\.choice) } == [.upload] && peer.state.withLock { $0.answered.map(\.revision) } == [8])
    }

    @Test func questionsArrive() async throws {
        let connection = try await connect()
        #expect(try await connection.questions().isEmpty)
        let date = Date(timeIntervalSinceReferenceDate: 5)
        func question(_ id: String, _ situation: QuestionSituation, path: String?) -> PendingQuestion {
            PendingQuestion(itemIdentifier: id, situation: situation, name: "a.txt", path: path, revision: 7, date: date, heldDigest: nil, keptCopy: nil)
        }
        let copy = KeptCopy(itemIdentifier: "5", name: "a (conflicted copy).txt", path: nil, digest: "mine", replacedDigest: "theirs", progress: .replacing)
        peer.state.withLock {
            $0.pendingActions = PendingActions(operations: [], cancelledUploads: [], questions: [
                question("1", .notPermitted, path: "Docs/a.txt"), question("2", .unconfirmedUpload, path: nil), question("3", .permanent, path: "a.txt"),
                PendingQuestion(itemIdentifier: "4", situation: .changedOnBothSides, name: "a.txt", path: "a.txt", revision: 7, date: date, heldDigest: nil, keptCopy: copy),
                question("6", .deletedHereChangedThere, path: "a.txt"),
                PendingQuestion(itemIdentifier: "7", situation: .fileDeletedThere, name: "a.txt", path: "a.txt", revision: 7, date: date, heldDigest: "mine", keptCopy: nil),
                question("8", .folderDeletedThere, path: "a.txt"),
                question("9", .folderHoldsUnsentChanges, path: "a.txt"),
                PendingQuestion(itemIdentifier: "10", situation: .foundDifferent, name: "a.txt", path: "a.txt", revision: 7, date: date, heldDigest: nil, keptCopy: copy),
            ])
        }
        #expect(try await connection.questions() == [
            Question(id: "1", situation: .notPermitted, name: "a.txt", path: "Docs/a.txt", revision: 7, date: date),
            Question(id: "2", situation: .unconfirmedUpload, name: "a.txt", path: "a.txt", revision: 7, date: date),
            Question(id: "3", situation: .refused, name: "a.txt", path: "a.txt", revision: 7, date: date),
            Question(id: "4", situation: .changedOnBothSides(Question.Copy(
                id: "5", name: "a (conflicted copy).txt", path: "a (conflicted copy).txt", digest: "mine", replacedDigest: "theirs", progress: .replacing
            )), name: "a.txt", path: "a.txt", revision: 7, date: date),
            Question(id: "6", situation: .deletedHereChangedThere, name: "a.txt", path: "a.txt", revision: 7, date: date),
            Question(id: "7", situation: .fileDeletedThere, name: "a.txt", path: "a.txt", revision: 7, date: date, heldDigest: "mine"),
            Question(id: "8", situation: .folderDeletedThere, name: "a.txt", path: "a.txt", revision: 7, date: date),
            Question(id: "9", situation: .folderHoldsUnsentChanges, name: "a.txt", path: "a.txt", revision: 7, date: date),
            Question(id: "10", situation: .changedOnBothSides(Question.Copy(
                id: "5", name: "a (conflicted copy).txt", path: "a (conflicted copy).txt", digest: "mine", replacedDigest: "theirs", progress: .replacing, isFoundDifferent: true
            )), name: "a.txt", path: "a.txt", revision: 7, date: date),
        ])
        peer.state.withLock { $0.failures = OpenFailureList(failures: [], totalCount: 0, hasReadRemoteChanges: true) }
        #expect(await connection.openFailures()?.questions.count == 9)
    }

    @Test func anAnswerArrivesWithItsRevision() async throws {
        let connection = try await connect()
        #expect(try await connection.answerQuestion(of: "1", revision: 7, with: .tryAgain) == .accepted)
        peer.state.withLock { $0.answer = (.changed, nil) }
        #expect(try await connection.answerQuestion(of: "2", revision: 8, with: .cancel) == .changed)
        peer.state.withLock { $0.answer = (.failed, AccountSetupError(.databaseUnavailable)) }
        await #expect(throws: AccountSetupError.self) { try await connection.answerQuestion(of: "3", revision: 9, with: .tryAgain) }
        await #expect(throws: CocoaError.self) { try await connection.answerQuestion(of: "4", revision: 1, with: .saveACopy) }

        let answered = peer.state.withLock { $0.answered }
        #expect(answered.map(\.item) == ["1", "2", "3"])
        #expect(answered.map(\.revision) == [7, 8, 9])
        #expect(answered.map(\.choice) == [.tryAgain, .cancel, .tryAgain])
    }

    @Test func everyChoiceAboutVersionsArrives() async throws {
        let connection = try await connect()
        for choice in [Question.Choice.keepBoth, .keepMine, .keepServers, .keep, .deleteAnyway, .uploadAgain, .discard] {
            #expect(try await connection.answerQuestion(of: "1", revision: 7, with: choice) == .accepted)
        }
        #expect(try await connection.askAgain(about: "1", revision: 7) == .accepted)
        #expect(peer.state.withLock { $0.answered }.map(\.choice) == [.keepBoth, .keepMine, .keepServers, .keep, .deleteAnyway, .uploadAgain, .discard, .askAgain])
    }

    @Test(arguments: [0, 500, 501]) func whatTheCutListsLeaveOutIsCounted(_ count: Int) async throws {
        let connection = try await connect()
        let sent = min(count, 500)
        let date = Date(timeIntervalSinceReferenceDate: 5)
        let questions = (0 ..< sent).map {
            PendingQuestion(itemIdentifier: "\($0)", situation: .permanent, name: "a", path: nil, revision: 1, date: date, heldDigest: nil, keptCopy: nil)
        }
        let operations = (0 ..< sent).map {
            QueuedOperation(itemIdentifier: "\($0)", operation: .modify, purpose: .upload, name: "a", path: nil, waitingSince: date, canBeCancelled: true)
        }
        peer.state.withLock {
            $0.failures = OpenFailureList(
                failures: [], totalCount: count, hasReadRemoteChanges: true, isAwaitingImport: false, hasKeptItems: false, isListingKeptItems: false,
                missingKeptFiles: 0, hasUnreadableKeptFolders: false, itemCount: count
            )
            $0.pendingActions = PendingActions(operations: operations, cancelledUploads: [], questions: questions, waitingItemCount: count, questionCount: count)
            $0.countedItems = ["b"]
        }

        let report = try #require(await connection.openFailures())

        #expect(report.itemCount == count)
        #expect(report.unlistedQuestions == count - sent)
        #expect(report.unlistedWaiting == count - sent)
        try await connection.showNextQuestions()
        #expect(peer.state.withLock { $0.pagesShown } == 1)
        #expect(await connection.items(countedAmong: ["a", "b"]) == ["b"])
    }

    @Test func anErrorIsNoList() async throws {
        let connection = try await connect()
        #expect(await connection.openFailures() == nil)
        connection.invalidate()
        peer.state.withLock { $0.failures = OpenFailureList(failures: [], totalCount: 0, hasReadRemoteChanges: true) }
        #expect(await connection.openFailures() == nil)
    }

    @Test func aChangeIsAnnounced() async throws {
        final class Events: EngineEvents {
            var changed: [String] = []
            func engineReported(status _: String, domain _: String) {}
            func engineExcluded(path _: String, name _: String, reason _: String, domain _: String) {}
            func engineFailuresChanged(domain: String) { changed.append(domain) }
            func engineHeld(reason _: String, domain _: String) {}
            func openInBrowser(fileID _: String, domain _: String) {}
            func copyLink(fileID _: String, domain _: String) {}
        }
        let events = Events()
        let connection = try await connect(events: events)
        peer.announceFailures()
        #expect(await eventually { events.changed == ["domain"] })
        connection.invalidate()
    }
}

/// Holds a completion until the test opens it.
private final class Gate: Sendable {
    private let held = Mutex<(@Sendable () -> Void)?>(nil)

    func hold(_ completion: @escaping @Sendable () -> Void) { held.withLock { $0 = completion } }

    func reached() async {
        while held.withLock({ $0 == nil }) { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func open() { held.withLock { $0 }?() }
}

/// Hands over the peer's connection only once its gate opens.
private final class GatedService: EngineService, Sendable {
    let gate = Gate()
    private let peer: EnginePeer
    private let ended = Mutex(false)

    init(peer: EnginePeer) { self.peer = peer }

    var isOpenedConnectionEnded: Bool { ended.withLock { $0 } }

    func getFileProviderConnection(
        completionHandler: @escaping @Sendable (NSXPCConnection?, (any Error)?) -> Void
    ) {
        gate.hold { [self] in
            let connection = TrackedConnection(listenerEndpoint: peer.endpoint)
            completionHandler(connection, nil)
            ended.withLock { $0 = connection.isEnded }
        }
    }
}

private final class TrackedConnection: NSXPCConnection {
    private(set) var isEnded = false

    override func invalidate() {
        isEnded = true
        super.invalidate()
    }
}

final class IgnoredEvents: EngineEvents {
    func engineReported(status _: String, domain _: String) {}
    func engineExcluded(path _: String, name _: String, reason _: String, domain _: String) {}
    func engineFailuresChanged(domain _: String) {}
    func engineHeld(reason _: String, domain _: String) {}
    func openInBrowser(fileID _: String, domain _: String) {}
    func copyLink(fileID _: String, domain _: String) {}
}
