// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
@preconcurrency import FileProvider
import NextcloudFileProviderXPC
import OSLog
import Synchronization

struct EngineCredentials: Sendable {
    let loginName, userID, password: String
    let server: URL
}

enum EngineError: Error {
    case domainUnavailable
    case serviceUnavailable
    case notConnected
    case timedOut
    case wrongDomain
}

/// What a found service offers; a protocol because tests cannot create an `NSFileProviderService`.
protocol EngineService {
    func getFileProviderConnection(
        completionHandler: @escaping @Sendable (NSXPCConnection?, (any Error)?) -> Void
    )
}

extension NSFileProviderService: EngineService {}

/// What an account needs from the engine that serves its folder; `EngineConnection` documents each call.
@MainActor protocol EngineLink: AnyObject {
    var onInterruption: (() -> Void)? { get set }
    func connect() async throws
    /// Does nothing without a connection.
    func warnBeforeDeleting(_ warning: DeletionWarning)
    /// Does nothing without a connection.
    func ignore(_ patterns: [String])
    func configure(_ credentials: EngineCredentials, ignoring patterns: [String]) async throws
    func isAlive() async -> Bool
    func signalChanges() async -> Bool
    func forgetAccount() -> Bool
    func openFailures() async -> EngineReport?
    /// The latest first; nil if the engine does not answer.
    func recentTransfers() async -> [RecentTransfer]?
    /// Which of these items the report's count has; nil if the engine cannot tell.
    func items(countedAmong identifiers: [String]) async -> Set<String>?
    /// The next list of questions is the next page of a long one.
    func showNextQuestions() async throws
    /// Returns once it is in effect.
    func setSyncPaused(_ paused: Bool) async throws
    /// See `ServerError.holdReason`; nil lets the engine go on.
    func setServerHold(_ reason: String?) async throws
    /// Starts nothing in the engine.
    func reportFacts() async throws -> EngineFacts
    func runningDownloads() async throws -> [QueueItem]
    func cancelDownload(of identifier: String) async throws -> CancelResult
    func changes() async throws -> [QueueItem]
    func onlyHere() async throws -> [OnlyHere]
    func cancel(_ change: QueueItem) async throws -> CancelResult
    func upload(_ item: OnlyHere) async throws -> AnswerResult
    func questions() async throws -> [Question]
    func answerQuestion(of identifier: String, revision: Int, with choice: Question.Choice) async throws -> AnswerResult
    func askAgain(about identifier: String, revision: Int) async throws -> AnswerResult
    func databaseProblem() async throws -> DatabaseProblem?
    func answerDatabaseProblem(_ problem: DatabaseProblem, with choice: DatabaseProblem.Choice) async throws -> DatabaseProblem.Losses?
    func databaseLosses() async throws -> DatabaseProblem.Losses?
    func acknowledgeDatabaseLosses(_ losses: DatabaseProblem.Losses) async throws
    /// Asks macOS once more for the items of the folder, while the engine waits for them.
    func offerItemsAgain() async throws
    /// Whether the account's folder is kept downloaded as a whole; nil if the engine cannot tell.
    func keepsEverythingDownloaded() async -> Bool?
    /// Returns once everything is listed, which can take long.
    func setKeepsEverythingDownloaded(_ keeps: Bool) async throws
    func deletePassword() async -> Bool
    func invalidate()
}

/// The XPC connection to the extension process that serves one domain.
@MainActor final class EngineConnection: EngineLink {
    typealias ServiceLookup = @MainActor (
        _ completion: @escaping @Sendable ((any EngineService)?, (any Error)?) -> Void
    ) throws -> Void

    var onInterruption: (() -> Void)?

    // The name is fixed in the engine.
    private static let serviceName = NSFileProviderServiceName(
        "com.nextcloud.desktopclient.ClientCommunicationService"
    )
    private static let livenessLimit = Duration.seconds(2)
    // The engine answers after asking the server once, which can take a minute, and may finish another attempt first.
    private static let setupLimit = Duration.seconds(130)
    /// Keeping everything lists every folder of the account first.
    private static let listingLimit = Duration.seconds(86400)
    /// The engine can have to download the server's version.
    private static let comparisonLimit = Duration.seconds(1800)

    private let domain: NSFileProviderDomain
    private let receiver: EngineReceiver
    private let requestLimit: Duration
    private let lookUpService: ServiceLookup
    private var connection: NSXPCConnection?
    private var isIdentified = false
    // Changes with every connect() and invalidate(), so that whatever belongs to an earlier one is recognized.
    private var attempt = 0
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "EngineConnection")

    convenience init(domain: NSFileProviderDomain, receiver: EngineReceiver) {
        self.init(domain: domain, receiver: receiver, requestLimit: .seconds(10)) { completion in
            guard let manager = NSFileProviderManager(for: domain) else { throw EngineError.domainUnavailable }
            manager.getService(named: Self.serviceName, for: .rootContainer) { @Sendable service, error in
                completion(service, error)
            }
        }
    }

    init(
        domain: NSFileProviderDomain, receiver: EngineReceiver, requestLimit: Duration,
        lookUpService: @escaping ServiceLookup
    ) {
        self.domain = domain
        self.receiver = receiver
        self.requestLimit = requestLimit
        self.lookUpService = lookUpService
    }

    isolated deinit {
        connection?.invalidate()
    }

    /// Throws `EngineError.notConnected` if `invalidate()` or another `connect()` is called meanwhile.
    func connect() async throws {
        invalidate()
        let attempt = attempt

        let service = try await findService()
        try checkCurrent(attempt)

        let opened = try await openConnection(to: service)
        do {
            try checkCurrent(attempt)
        } catch {
            opened.invalidate()
            throw error
        }
        adopt(opened)

        do {
            let identifier = try await identifier(within: requestLimit)
            try checkCurrent(attempt)
            guard identifier == domain.identifier.rawValue else { throw EngineError.wrongDomain }
            isIdentified = true
        } catch {
            guard self.attempt == attempt else { throw EngineError.notConnected }
            invalidate()
            throw error
        }
    }

    /// Returns once the server accepted the account, and throws an `AccountSetupError` if the engine did not set it up.
    /// After `.connection` the engine keeps trying by itself for some minutes.
    /// With `.credentialStorageUnavailable` the account works, but the engine could not save it for its next launch.
    ///
    /// Throws `EngineError.notConnected` without a connection, or if it ends or is replaced before the engine answers.
    func configure(_ credentials: EngineCredentials, ignoring patterns: [String]) async throws {
        guard isIdentified else { throw EngineError.notConnected }
        let attempt = attempt

        let failure: (any Error)?
        do {
            failure = try await ask(within: Self.setupLimit) { service, reply in
                // Sent first: the engine rejects uploads while it has an account but no ignore list.
                service.setIgnoreList(patterns)
                service.configureAccount(
                    withUser: credentials.loginName,
                    userId: credentials.userID,
                    serverUrl: Self.engineAddress(of: credentials.server),
                    password: credentials.password,
                    userAgent: Self.userAgent
                ) { error in
                    reply.finish(.success(error))
                }
            }
        } catch {
            try checkCurrent(attempt)
            // The connection reports its end here before it calls its handlers.
            throw error is EngineError ? error : EngineError.notConnected
        }

        try checkCurrent(attempt)
        if let failure { throw failure }
    }

    func isAlive() async -> Bool {
        await (try? identifier(within: Self.livenessLimit)) == domain.identifier.rawValue
    }

    /// Signals the system directly, to learn whether the signal failed.
    func signalChanges() async -> Bool {
        guard let manager = NSFileProviderManager(for: domain) else { return false }
        do {
            try await Reply.value(within: requestLimit) { (reply: Reply<Void>) in
                manager.signalEnumerator(for: .workingSet) { @Sendable error in
                    reply.finish(error.map { .failure($0) } ?? .success(()))
                }
            }
            return true
        } catch {
            logger.error("Could not signal changes: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// Returns false without a connection, and then nothing was sent.
    func forgetAccount() -> Bool {
        guard let service = identifiedService(for: "forgetAccount") else { return false }
        service.removeAccountConfig()
        return true
    }

    func warnBeforeDeleting(_ warning: DeletionWarning) {
        identifiedService(for: "warnBeforeDeleting")?.setDeletionWarningLimit(warning.rawValue)
    }

    func ignore(_ patterns: [String]) {
        identifiedService(for: "ignore")?.setIgnoreList(patterns)
    }

    /// Everything the engine tried that is still not synced, and its questions; nil if the engine cannot tell.
    func openFailures() async -> EngineReport? {
        do {
            let list = try await ask(within: requestLimit) { (service, reply: Reply<OpenFailureList>) in
                service.getOpenFailures { list, error in
                    reply.finish(list.map { .success($0) } ?? .failure(error ?? EngineError.serviceUnavailable))
                }
            }
            return try await EngineReport(list, pendingActions())
        } catch {
            logger.error("The engine did not tell what failed: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    func recentTransfers() async -> [RecentTransfer]? {
        do {
            let list = try await ask(within: requestLimit) { (service, reply: Reply<TransferRecordList>) in
                service.getRecentTransfers { list in
                    reply.finish(list.map { .success($0) } ?? .failure(EngineError.serviceUnavailable))
                }
            }
            return list.records.compactMap(RecentTransfer.init)
        } catch {
            logger.error("The engine did not list the recent transfers: \(error.logCode, privacy: .public)")
            return nil
        }
    }

    func keepsEverythingDownloaded() async -> Bool? {
        do {
            return try await ask(within: requestLimit) { (service, reply: Reply<Bool>) in
                service.getKeepsEverythingDownloaded { keeps in
                    reply.finish(keeps.map { .success($0.boolValue) } ?? .failure(EngineError.serviceUnavailable))
                }
            }
        } catch {
            logger.error("The engine did not tell whether everything is kept: \(error.logCode, privacy: .public)")
            return nil
        }
    }

    func setKeepsEverythingDownloaded(_ keeps: Bool) async throws {
        try await ask(within: Self.listingLimit) { (service, reply: Reply<Void>) in
            service.setKeepsEverythingDownloaded(keeps) { error in
                reply.finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    func showNextQuestions() async throws {
        try await ask(within: requestLimit) { (service, reply: Reply<Void>) in
            service.showNextQuestions { reply.finish(.success(())) }
        }
    }

    func items(countedAmong identifiers: [String]) async -> Set<String>? {
        do {
            return try await ask(within: requestLimit) { service, reply in
                service.getItemsCounted(among: identifiers) { counted in
                    reply.finish(counted.map { .success(Set($0)) } ?? .failure(EngineError.serviceUnavailable))
                }
            }
        } catch {
            logger.error("The engine did not tell which items are not synced: \(error.logCode, privacy: .public), \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    func setSyncPaused(_ paused: Bool) async throws {
        try await ask(within: requestLimit) { service, reply in
            service.setSyncPaused(paused) { reply.finish(.success(())) }
        }
    }

    func setServerHold(_ reason: String?) async throws {
        try await ask(within: requestLimit) { service, reply in
            service.setServerHold(reason) { reply.finish(.success(())) }
        }
    }

    func reportFacts() async throws -> EngineFacts {
        try await ask(within: requestLimit) { service, reply in
            service.getReportFacts { list, serverVersion in reply.finish(.success(EngineFacts(list, serverVersion: serverVersion))) }
        }
    }

    /// The downloads macOS waits for now.
    func runningDownloads() async throws -> [QueueItem] {
        try await pendingActions().operations.map(QueueItem.init).filter { $0.kind == .download }
    }

    /// Everything else in the queue: uploads, deletions and other changes.
    func changes() async throws -> [QueueItem] {
        try await pendingActions().operations.map(QueueItem.init).filter { $0.kind != .download }
    }

    /// The latest first.
    func onlyHere() async throws -> [OnlyHere] { try await pendingActions().cancelledUploads.map(OnlyHere.init) }

    /// The latest first. The engine cuts a long list.
    func questions() async throws -> [Question] { try await pendingActions().questions.map(Question.init) }

    private func pendingActions() async throws -> PendingActions {
        try await ask(within: requestLimit) { service, reply in
            service.getPendingActions { actions in
                reply.finish(actions.map { .success($0) } ?? .failure(EngineError.serviceUnavailable))
            }
        }
    }

    /// Throws for choices that change nothing in the engine. What is left to do for the others says `FileDecisions`.
    func answerQuestion(of identifier: String, revision: Int, with choice: Question.Choice) async throws -> AnswerResult {
        let choice: QuestionChoice = switch choice {
            case .tryAgain: .tryAgain
            case .cancel: .cancel
            case .keepBoth: .keepBoth
            case .keepMine: .keepMine
            case .keepServers: .keepServers
            case .keep: .keep
            case .deleteAnyway: .deleteAnyway
            case .uploadAgain: .uploadAgain
            case .discard: .discard
            case .saveACopy, .showInFinder: throw CocoaError(.featureUnsupported)
        }
        return try await answerQuestion(of: identifier, revision: revision, with: choice)
    }

    /// macOS then has to offer the item again.
    func upload(_ item: OnlyHere) async throws -> AnswerResult {
        try await answerQuestion(of: item.id, revision: item.revision, with: .upload)
    }

    /// The item was not replaced with the user's version after all.
    func askAgain(about identifier: String, revision: Int) async throws -> AnswerResult {
        try await answerQuestion(of: identifier, revision: revision, with: .askAgain)
    }

    private func answerQuestion(of identifier: String, revision: Int, with choice: QuestionChoice) async throws -> AnswerResult {
        let limit = switch choice {
            case .keepMine: Self.comparisonLimit
            case .keepServers, .deleteAnyway, .uploadAgain: Self.setupLimit
            default: requestLimit
        }
        return try await ask(within: limit) { service, reply in
            service.answerQuestion(withIdentifier: identifier, revision: revision, choice: choice) { result, error in
                switch result {
                    case .accepted: reply.finish(.success(.accepted))
                    case .changed: reply.finish(.success(.changed))
                    default: reply.finish(.failure(error ?? EngineError.serviceUnavailable))
                }
            }
        }
    }

    /// Why the engine cannot use its database; nil if it can or did not try yet.
    func databaseProblem() async throws -> DatabaseProblem? {
        try await ask(within: requestLimit) { (service, reply: Reply<DatabaseProblem?>) in
            service.getDatabaseFault { reply.finish(.success($0.map(DatabaseProblem.init))) }
        }
    }

    /// Returns what the answer lost, or nil if the problem is another one now and nothing happened.
    func answerDatabaseProblem(_ problem: DatabaseProblem, with choice: DatabaseProblem.Choice) async throws -> DatabaseProblem.Losses? {
        let kind: DatabaseFaultKind = switch problem.kind {
            case .damaged: .damaged
            case .newerVersion: .newerVersion
            case .missing: .missing
            case .cannotOpen: .cannotOpen
        }
        let choice: DatabaseFaultChoice = switch choice {
            case .repair: .repair
            case .rebuild: .rebuild
            case .tryAgain: .tryAgain
            case .notNow: throw CocoaError(.featureUnsupported)
        }
        // A repair reads the whole database.
        return try await ask(within: Self.comparisonLimit) { (service, reply: Reply<DatabaseProblem.Losses?>) in
            service.answerDatabaseFault(kind, choice: choice) { losses, error in
                reply.finish(error.map { .failure($0) } ?? .success(losses.map(DatabaseProblem.Losses.init)))
            }
        }
    }

    /// What repairs lost that was not acknowledged.
    func databaseLosses() async throws -> DatabaseProblem.Losses? {
        try await ask(within: requestLimit) { (service, reply: Reply<DatabaseProblem.Losses?>) in
            service.getDatabaseLosses { reply.finish(.success($0.map(DatabaseProblem.Losses.init))) }
        }
    }

    func acknowledgeDatabaseLosses(_ losses: DatabaseProblem.Losses) async throws {
        let shown = DatabaseLosses(
            items: losses.items ?? -1, exclusionMarks: losses.exclusions ?? -1, unfinishedUploads: losses.uploads ?? -1,
            failures: losses.failures ?? -1
        )
        try await ask(within: requestLimit) { (service, reply: Reply<Void>) in
            service.acknowledgeDatabaseLosses(shown) { reply.finish(.success(())) }
        }
    }

    func offerItemsAgain() async throws {
        try await ask(within: requestLimit) { (service, reply: Reply<Void>) in
            service.offerItemsAgain { error in reply.finish(error.map { .failure($0) } ?? .success(())) }
        }
    }

    /// Removes a waiting download from the engine's list. It does not stop a running one.
    func cancelDownload(of identifier: String) async throws -> CancelResult {
        try await cancel(.fetch, of: identifier, within: requestLimit)
    }

    /// An upload of which the server can have everything ends with the server's answer, which can take minutes.
    func cancel(_ change: QueueItem) async throws -> CancelResult {
        let operation: SyncOperationKind = change.kind == .deletion(toTrash: false) ? .delete : .modify
        return try await cancel(operation, of: change.id, within: change.kind == .upload ? Self.comparisonLimit : Self.setupLimit)
    }

    private func cancel(_ operation: SyncOperationKind, of identifier: String, within limit: Duration) async throws -> CancelResult {
        try await ask(within: limit) { service, reply in
            service.cancelOperation(withIdentifier: identifier, operation: operation) { result, error in
                switch result {
                    case .cancelled: reply.finish(.success(.cancelled))
                    case .alreadyFinished: reply.finish(.success(.alreadyFinished))
                    case .unconfirmed: reply.finish(.success(.unconfirmed))
                    default: reply.finish(.failure(error ?? EngineError.serviceUnavailable))
                }
            }
        }
    }

    func deletePassword() async -> Bool {
        let deleted = try? await ask(within: requestLimit) { service, reply in
            service.forgetSession { reply.finish(.success($0)) }
        }
        return deleted ?? false
    }

    func invalidate() {
        attempt += 1
        let ended = connection
        connection = nil
        isIdentified = false
        ended?.invalidate()
    }

    // MARK: - Connecting

    private func checkCurrent(_ attempt: Int) throws {
        try Task.checkCancellation()
        guard self.attempt == attempt else { throw EngineError.notConnected }
    }

    private func findService() async throws -> any EngineService {
        try await Reply.value(within: requestLimit) { reply in
            try lookUpService { service, error in
                reply.finish(service.map { .success($0) } ?? .failure(error ?? EngineError.serviceUnavailable))
            }
        }
    }

    private func openConnection(to service: any EngineService) async throws -> NSXPCConnection {
        try await Reply.value(within: requestLimit) { reply in
            service.getFileProviderConnection { @Sendable connection, error in
                guard let connection else {
                    reply.finish(.failure(error ?? EngineError.serviceUnavailable))
                    return
                }
                if !reply.finish(.success(connection)) { connection.invalidate() }
            }
        }
    }

    private func adopt(_ connection: NSXPCConnection) {
        self.connection = connection

        connection.exportedInterface = NSXPCInterface(with: AppProtocol.self)
        connection.exportedObject = receiver
        connection.remoteObjectInterface = NSXPCInterface(with: ClientCommunicationProtocol.self)

        let ended: @Sendable () -> Void = { [weak self, attempt] in
            Task { @MainActor in self?.connectionEnded(attempt) }
        }
        connection.interruptionHandler = ended
        connection.invalidationHandler = ended
        connection.resume()
    }

    private func connectionEnded(_ attempt: Int) {
        guard self.attempt == attempt else { return }
        // Before identification, connect() reports the failure itself.
        let wasConnected = isIdentified
        invalidate()
        if wasConnected { onInterruption?() }
    }

    // MARK: - Requests

    private func identifiedService(for request: StaticString) -> (any ClientCommunicationProtocol)? {
        guard isIdentified, let service = connection?.remoteObjectProxy as? any ClientCommunicationProtocol else {
            logger.notice("\(request, privacy: .public) needs a connection and was not sent")
            return nil
        }
        return service
    }

    private func identifier(within limit: Duration) async throws -> String? {
        try await ask(within: limit) { service, reply in
            service.getFileProviderDomainIdentifier { identifier, error in
                reply.finish(error.map { .failure($0) } ?? .success(identifier))
            }
        }
    }

    private func ask<Value: Sendable>(
        within limit: Duration, _ request: (any ClientCommunicationProtocol, Reply<Value>) -> Void
    ) async throws -> Value {
        guard let connection else { throw EngineError.notConnected }
        return try await Reply.value(within: limit) { reply in
            let service = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                reply.finish(.failure(error))
            }
            guard let service = service as? any ClientCommunicationProtocol else {
                reply.finish(.failure(EngineError.serviceUnavailable))
                return
            }
            request(service, reply)
        }
    }

    // MARK: - Values

    // The engine appends paths that start with a slash.
    private static func engineAddress(of server: URL) -> String {
        var address = server.absoluteString
        while address.hasSuffix("/") { address.removeLast() }
        return address
    }

    static let userAgent: String = {
        let info = Bundle.main.infoDictionary
        let name = info?["CFBundleName"] as? String ?? ""
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        return "\(name)/\(version) (macOS)"
    }()
}

extension DatabaseProblem.Losses {
    init(_ losses: DatabaseLosses) {
        func count(_ rows: Int) -> Int? { rows < 0 ? nil : rows }
        self.init(
            items: count(losses.items), exclusions: count(losses.exclusionMarks), uploads: count(losses.unfinishedUploads),
            failures: count(losses.failures)
        )
    }
}

extension DatabaseProblem {
    init(_ fault: DatabaseFault) {
        let kind: Kind = switch fault.kind {
            case .damaged: .damaged(fault.losses.map(Losses.init) ?? Losses(items: nil, exclusions: nil, uploads: nil, failures: nil))
            case .newerVersion: .newerVersion
            case .missing: .missing
            case .cannotOpen: .cannotOpen(reason: fault.reason ?? "")
            // From a newer engine.
            @unknown default: .cannotOpen(reason: fault.reason ?? "")
        }
        self.init(kind: kind)
    }
}

extension EngineReport {
    init(_ list: OpenFailureList, _ actions: PendingActions? = nil) {
        let waitingDownloads = list.failures.compactMap(QueueItem.init)
        let operations = actions?.operations ?? []
        // One item can wait for a download and a change.
        let sentWaiting = Set(operations.filter { $0.waitingSince != nil }.map(\.itemIdentifier) + waitingDownloads.map(\.id))
            .subtracting(operations.filter { $0.waitingSince == nil }.map(\.itemIdentifier))
        self.init(
            // The latest first; of several failures of one item the last one counts.
            problems: list.failures.reversed().map(SyncProblem.init),
            // The latest first: what the user opened last is wanted most.
            waitingDownloads: waitingDownloads,
            waitingUploads: Set((actions?.operations ?? []).filter { $0.purpose == .upload && $0.waitingSince != nil }.map(\.itemIdentifier)),
            questions: (actions?.questions ?? []).map(Question.init), onlyHere: (actions?.cancelledUploads ?? []).map(OnlyHere.init),
            total: list.totalCount,
            hasReadRemoteChanges: list.hasReadRemoteChanges, isAwaitingImport: list.isAwaitingImport,
            kept: !list.hasKeptItems ? nil : list.isListingKeptItems ? .checking : list.hasUnreadableKeptFolders ? .unreadable(list.missingKeptFiles)
                : list.missingKeptFiles > 0 ? .missing(list.missingKeptFiles) : .complete,
            itemCount: list.itemCount,
            unlistedQuestions: max(0, actions.map { $0.questionCount - $0.questions.count } ?? 0),
            unlistedWaiting: max(0, actions.map { $0.waitingItemCount - sentWaiting.count } ?? 0),
            unlistedWaitingForServer: Set(list.unlistedWaitingForServer)
        )
    }
}

extension EngineFacts {
    /// What a pause holds back is no failure.
    var withoutHeldFailures: EngineFacts { withoutFailures(Self.name(of: .serverUnreachable)) }
}

private extension EngineFacts {
    init(_ list: OpenFailureList?, serverVersion: String?) {
        self.init(
            failures: list?.failures.map { failure in
                EngineFacts.Failure(
                    itemIdentifier: failure.itemIdentifier, operation: Self.name(of: failure.operation), error: Self.name(of: failure.kind),
                    name: failure.name, path: failure.path, date: failure.date
                )
            },
            total: list?.totalCount ?? 0, serverVersion: serverVersion
        )
        unlistedWaitingForServer = list?.unlistedWaitingForServer.count ?? 0
    }

    static func name(of operation: SyncOperationKind) -> String {
        switch operation {
            case .create: "create"
            case .modify: "modify"
            case .delete: "delete"
            case .fetch: "download"
            case .enumerate: "list folder"
            case .scan: "look for changes"
            @unknown default: "unknown operation"
        }
    }

    static func name(of kind: SyncFailureKind) -> String {
        switch kind {
            case .serverUnreachable: "server unreachable"
            case .temporary: "temporary"
            case .diskFull: "disk full"
            case .signInRequired: "sign-in required"
            case .storageFull: "server storage full"
            case .notPermitted: "not permitted"
            case .permanent: "refused by the server"
            case .nameTaken: "name already taken"
            case .folderMissing: "folder missing"
            case .inTrash: "in the Trash"
            case .neverDownloaded: "never downloaded"
            case .unconfirmedUpload: "upload not confirmed"
            case .deletedOnServer: "deleted on the server"
            case .keptBackFolder: "folder not uploaded"
            case .lockedByOthers: "locked by someone else"
            case .lockedByApp: "open in an app"
            case .locked: "locked"
            @unknown default: "unknown error"
        }
    }
}

private extension QueueItem {
    init?(_ failure: OpenFailure) {
        guard failure.operation == .fetch, SyncFailure(failure).canEndByWaiting else { return nil }
        self.init(
            id: failure.itemIdentifier, name: failure.name, path: failure.path ?? failure.name,
            state: .waiting(since: failure.date)
        )
    }
}

private extension QueueItem {
    init(_ operation: QueuedOperation) {
        let kind: Kind = switch operation.purpose {
            case .download: .download
            case .upload: .upload
            case .deletion: .deletion(toTrash: operation.operation != .delete)
            default: .change
        }
        self.init(
            id: operation.itemIdentifier, name: operation.name, path: operation.path ?? operation.name,
            state: operation.waitingSince.map { .waiting(since: $0) } ?? .inProgress, kind: kind, canCancel: operation.canBeCancelled,
            transferred: operation.totalBytes > 0 ? TransferredBytes(completed: operation.completedBytes, total: operation.totalBytes) : nil
        )
        isNewFolder = kind == .change && operation.operation == .create
    }
}

private extension RecentTransfer {
    init?(_ record: TransferRecord) {
        let kind: Kind
        switch record.kind {
            case .uploaded: kind = .uploaded
            case .downloaded: kind = .downloaded
            case .deleted: kind = .deleted
            case .databaseRepaired: kind = .databaseRepaired
            @unknown default: return nil
        }
        self.init(id: record.itemIdentifier, kind: kind, name: record.name, path: record.path, date: record.date)
    }
}

private extension OnlyHere {
    init(_ upload: CancelledUpload) {
        self.init(
            id: upload.itemIdentifier, name: upload.name, path: upload.path ?? upload.name, revision: upload.revision, date: upload.date
        )
    }
}

private extension Question {
    init(_ question: PendingQuestion) {
        self.init(
            id: question.itemIdentifier, situation: Situation(question), name: question.name,
            path: question.path ?? question.name, revision: question.revision, date: question.date,
            heldDigest: question.heldDigest
        )
    }
}

private extension Question.Situation {
    init(_ question: PendingQuestion) {
        self = switch question.situation {
            case .notPermitted: .notPermitted
            case .unconfirmedUpload: .unconfirmedUpload
            case .permanent: .refused
            case .changedOnBothSides, .foundDifferent:
                question.keptCopy.map { .changedOnBothSides(Question.Copy($0, isFoundDifferent: question.situation == .foundDifferent)) } ?? .refused
            case .deletedHereChangedThere: .deletedHereChangedThere
            case .deletedHereKeptBack: .deletedHereKeptBack
            case .folderHoldsUnsentChanges: .folderHoldsUnsentChanges
            case .fileDeletedThere: .fileDeletedThere
            case .folderDeletedThere: .folderDeletedThere
            // From a newer engine.
            @unknown default: .refused
        }
    }
}

private extension Question.Copy {
    init(_ copy: KeptCopy, isFoundDifferent: Bool) {
        let progress: Progress = switch copy.progress {
            case .replacing: .replacing
            case .replaced: .replaced
            case .refused: .refused
            default: .asked
        }
        self.init(
            id: copy.itemIdentifier, name: copy.name, path: copy.path ?? copy.name, digest: copy.digest,
            replacedDigest: copy.replacedDigest, progress: progress, isFoundDifferent: isFoundDifferent
        )
    }
}

extension SyncProblem {
    init(_ failure: OpenFailure) {
        let isReading = failure.operation == .enumerate || failure.operation == .scan
        self.init(
            // A name alone tells more than no path.
            path: failure.path ?? failure.name, name: failure.name, failure: SyncFailure(failure), isReading: isReading,
            // The scan and the containers of macOS are no items.
            itemIdentifier: isReading && failure.name.isEmpty ? nil : failure.itemIdentifier
        )
    }
}

private extension SyncFailure {
    init(_ failure: OpenFailure) {
        self = switch failure.kind {
            case .serverUnreachable: .serverUnreachable
            case .diskFull: .diskFull
            case .signInRequired: .signInRequired
            case .storageFull: .storageFull
            case .notPermitted: .notPermitted
            // Only its folder is in the Trash as far as the engine knows.
            case .inTrash: failure.operation == .create ? .neverUploaded : .inTrash
            case .neverDownloaded: .neverDownloaded
            case .permanent: .refused
            case .unconfirmedUpload: .unconfirmedUpload
            case .deletedOnServer: .deletedOnServer
            case .keptBackFolder: .folderKeptBack
            case .nameTaken: .nameTaken
            case .folderMissing: .missing
            case .temporary: .temporary
            case .lockedByOthers: .lockedByOthers
            case .lockedByApp: .lockedByApp
            case .locked: .locked
            // From a newer engine.
            @unknown default: .temporary
        }
    }
}

extension EngineConnection {
    static func bundledIgnorePatterns() throws -> [String] {
        guard let url = Bundle.main.url(forResource: "IgnoredFiles", withExtension: "txt") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            // The file writes the carriage return of "Icon\r" as an escape; the engine expects the character.
            .map { $0.replacingOccurrences(of: "\\r", with: "\r") }
    }
}

/// Resumes its continuation once, with whichever comes first: the answer, an error, cancellation or the time limit.
final class Reply<Value>: Sendable {
    private let continuation = Mutex<CheckedContinuation<Value, any Error>?>(nil)

    private func wait(with continuation: CheckedContinuation<Value, any Error>) {
        self.continuation.withLock { $0 = continuation }
    }

    nonisolated(nonsending) static func value(
        within limit: Duration, _ request: (Reply) throws -> Void
    ) async throws -> Value {
        let reply = Reply()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reply.wait(with: continuation)
                // The handler does nothing if it ran before there was a continuation.
                if Task.isCancelled {
                    reply.finish(.failure(CancellationError()))
                    return
                }
                Task {
                    try? await Task.sleep(for: limit)
                    reply.finish(.failure(EngineError.timedOut))
                }
                do { try request(reply) } catch { reply.finish(.failure(error)) }
            }
        } onCancel: {
            reply.finish(.failure(CancellationError()))
        }
    }

    @discardableResult
    func finish(_ result: Result<Value, any Error>) -> Bool {
        // Safe because only the one waiting caller uses the value after a successful hand-over.
        nonisolated(unsafe) let result = result
        let waiting = continuation.withLock { continuation in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
        return waiting != nil
    }
}
