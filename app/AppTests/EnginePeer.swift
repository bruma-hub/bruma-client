// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import FileProvider
import NextcloudFileProviderXPC
import Synchronization

/// Stands in for the extension: an anonymous listener that answers like the engine.
final class EnginePeer: NSObject, NSXPCListenerDelegate, EngineService, ClientCommunicationProtocol, Sendable {
    struct State {
        var configuredUsers: [String] = []
        var ignoreLists: [[String]] = []
        var deletionWarningLimits: [Int] = []
        var setupReply: SetupReply = .answer(nil)
        var failures: OpenFailureList?
        var serverVersion: String?
        var countedItems: [String] = []
        var pagesShown = 0
        var recent = TransferRecordList(records: [])
        var pendingActions = PendingActions(operations: [], cancelledUploads: [], questions: [])
        var cancellation: (OperationCancellation, (any Error)?) = (.cancelled, nil)
        var cancelled: [String] = []
        var cancelledChanges: [(item: String, operation: SyncOperationKind)] = []
        var answer: (QuestionAnswer, (any Error)?) = (.accepted, nil)
        var answered: [(item: String, revision: Int, choice: QuestionChoice)] = []
        var endedConnections = 0
        var databaseFault: DatabaseFault?
        var databaseLosses: DatabaseLosses?
        var databaseChoices: [DatabaseFaultChoice] = []
        var unseenLosses: DatabaseLosses?
        var acknowledgedItems: [Int] = []
        var requestsForItems = 0
        nonisolated(unsafe) var connections: [NSXPCConnection] = []
    }

    enum SetupReply {
        case answer((any Error)?)
        case never
    }

    let state = Mutex(State())
    private let identifier: String
    private let identifierDelay: TimeInterval
    nonisolated(unsafe) private let listener = NSXPCListener.anonymous()

    init(identifier: String, identifierDelay: TimeInterval = 0) {
        self.identifier = identifier
        self.identifierDelay = identifierDelay
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    var configuredUsers: [String] { state.withLock { $0.configuredUsers } }
    var acceptedConnections: Int { state.withLock { $0.connections.count } }
    var endedConnections: Int { state.withLock { $0.endedConnections } }

    var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    /// Ends every connection from this side, as when the extension process exits.
    func dropConnections() {
        let connections = state.withLock { state in
            nonisolated(unsafe) let connections = state.connections
            return connections
        }
        connections.forEach { $0.invalidate() }
    }

    func getFileProviderConnection(
        completionHandler: @escaping @Sendable (NSXPCConnection?, (any Error)?) -> Void
    ) {
        completionHandler(NSXPCConnection(listenerEndpoint: endpoint), nil)
    }

    func listener(_: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ClientCommunicationProtocol.self)
        connection.exportedObject = self
        connection.remoteObjectInterface = NSXPCInterface(with: AppProtocol.self)
        connection.invalidationHandler = { [weak self] in
            self?.state.withLock { $0.endedConnections += 1 }
        }
        nonisolated(unsafe) let accepted = connection
        state.withLock { $0.connections.append(accepted) }
        connection.resume()
        return true
    }

    // MARK: - ClientCommunicationProtocol

    func getFileProviderDomainIdentifier(completionHandler: @escaping (String?, (any Error)?) -> Void) {
        nonisolated(unsafe) let completionHandler = completionHandler
        let identifier = identifier
        DispatchQueue.global().asyncAfter(deadline: .now() + identifierDelay) {
            completionHandler(identifier, nil)
        }
    }

    func configureAccount(
        withUser user: String, userId _: String, serverUrl _: String, password _: String, userAgent _: String,
        completionHandler: (@Sendable ((any Error)?) -> Void)?
    ) {
        let reply = state.withLock { state in
            state.configuredUsers.append(user)
            return state.setupReply
        }
        if case let .answer(error) = reply { completionHandler?(error) }
    }

    func hasDirtyUserData(completionHandler: ((Bool) -> Void)?) { completionHandler?(false) }
    func removeAccountConfig() {}
    func deletePassword(completionHandler: ((Bool) -> Void)?) { completionHandler?(false) }
    func forgetSession(completionHandler: ((Bool) -> Void)?) { completionHandler?(true) }
    func setDeletionWarningLimit(_ limit: Int) { state.withLock { $0.deletionWarningLimits.append(limit) } }
    func setSyncPaused(_: Bool, completionHandler: (@Sendable () -> Void)?) { completionHandler?() }
    func setServerHold(_: String?, completionHandler: (@Sendable () -> Void)?) { completionHandler?() }
    func setIgnoreList(_ patterns: [String]) { state.withLock { $0.ignoreLists.append(patterns) } }
    func getOpenFailures(completionHandler: (@Sendable (OpenFailureList?, (any Error)?) -> Void)?) {
        let failures = state.withLock { $0.failures }
        completionHandler?(failures, failures == nil ? AccountSetupError(.databaseUnavailable) : nil)
    }

    func showNextQuestions(completionHandler: (@Sendable () -> Void)?) {
        state.withLock { $0.pagesShown += 1 }
        completionHandler?()
    }

    func getItemsCounted(among itemIdentifiers: [String], completionHandler: (@Sendable ([String]?) -> Void)?) {
        completionHandler?(state.withLock { $0.countedItems }.filter(itemIdentifiers.contains))
    }

    func getReportFacts(completionHandler: (@Sendable (OpenFailureList?, String?) -> Void)?) {
        let (failures, version) = state.withLock { ($0.failures, $0.serverVersion) }
        completionHandler?(failures, version)
    }

    func getPendingActions(completionHandler: (@Sendable (PendingActions?) -> Void)?) {
        completionHandler?(state.withLock { $0.pendingActions })
    }

    func getRecentTransfers(completionHandler: (@Sendable (TransferRecordList?) -> Void)?) {
        completionHandler?(state.withLock { $0.recent })
    }

    func cancelOperation(
        withIdentifier identifier: String, operation: SyncOperationKind,
        completionHandler: (@Sendable (OperationCancellation, (any Error)?) -> Void)?
    ) {
        let (result, error) = state.withLock { state in
            if operation == .fetch { state.cancelled.append(identifier) } else { state.cancelledChanges.append((identifier, operation)) }
            return state.cancellation
        }
        completionHandler?(result, error)
    }

    func answerQuestion(
        withIdentifier identifier: String, revision: Int, choice: QuestionChoice,
        completionHandler: (@Sendable (QuestionAnswer, (any Error)?) -> Void)?
    ) {
        let (result, error) = state.withLock { state in
            state.answered.append((identifier, revision, choice))
            return state.answer
        }
        completionHandler?(result, error)
    }

    /// Tells the app that the list changed.
    func announceFailures() {
        for connection in state.withLock({ state in
            nonisolated(unsafe) let connections = state.connections
            return connections
        }) {
            (connection.remoteObjectProxy as? any AppProtocol)?.reportOpenFailuresChanged(forDomainIdentifier: identifier)
        }
    }

    func getDatabaseFault(completionHandler: (@Sendable (DatabaseFault?) -> Void)?) {
        completionHandler?(state.withLock { $0.databaseFault })
    }

    func answerDatabaseFault(
        _: DatabaseFaultKind, choice: DatabaseFaultChoice, completionHandler: (@Sendable (DatabaseLosses?, (any Error)?) -> Void)?
    ) {
        let losses = state.withLock { state in
            state.databaseChoices.append(choice)
            return state.databaseLosses
        }
        completionHandler?(losses, nil)
    }

    func getDatabaseLosses(completionHandler: (@Sendable (DatabaseLosses?) -> Void)?) {
        completionHandler?(state.withLock { $0.unseenLosses })
    }

    func acknowledgeDatabaseLosses(_ losses: DatabaseLosses, completionHandler: (@Sendable () -> Void)?) {
        state.withLock { $0.acknowledgedItems.append(losses.items) }
        completionHandler?()
    }

    func getKeepsEverythingDownloaded(completionHandler: (@Sendable (NSNumber?) -> Void)?) {
        completionHandler?(false)
    }

    func setKeepsEverythingDownloaded(_: Bool, completionHandler: (@Sendable ((any Error)?) -> Void)?) {
        completionHandler?(nil)
    }

    func offerItemsAgain(completionHandler: (@Sendable ((any Error)?) -> Void)?) {
        state.withLock { $0.requestsForItems += 1 }
        completionHandler?(nil)
    }

    func processFileIdsChanged(_: [NSNumber], completionHandler: ((Bool) -> Void)?) { completionHandler?(true) }
}
