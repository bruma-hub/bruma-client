//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudFileProviderXPC
import NextcloudKit
import OSLog

///
/// The file provider replicated extension implementation.
///
/// `public` so the runtime can locate this principal class via the package's module name
/// (referenced from `Info.plist`'s `NSExtensionPrincipalClass`).
///
@objc public final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    ///
    /// The file provider domain managed by this file provider extension implementation.
    ///
    let domain: NSFileProviderDomain

    ///
    /// The password of the account, cached for when the main app cannot hand it over.
    ///
    let keychain: Keychain
    let sessionStore: SessionStore
    let log: any FileProviderLogging
    let logger: FileProviderLogger

    ///
    /// The file provider manager for the domain managed by this extension implementation.
    ///
    let manager: NSFileProviderManager?
    let createUploadJournalCleanup: CreateUploadJournalCleanup
    let failureLog: FailureLog
    let runningOperations = RunningOperations()
    let recentTransfers: RecentTransfers
    /// How long canceling waits for a call, or for the server, before it answers with what it knows.
    var cancelPatience: Duration = .seconds(3)

    /// How long ``awaitAccount(timeoutNanoseconds:onWaiting:)`` waits unless its caller says otherwise. Tests without an account shorten it.
    var accountTimeoutNanoseconds: UInt64 = 10_000_000_000

    /// How the delay before another attempt to set up the account passes. Tests end it themselves.
    var waitBeforeRetry: @Sendable (_ nanoseconds: UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    /// Called once another attempt was made or dropped. Tests wait for it.
    var didHandleRetry: @Sendable () -> Void = {}
    let itemImport: ItemImport
    let deletedItemsCheck = SharedCheck()
    let deletionQuestionsCheck = SharedCheck()
    let keptFoldersCheck = SharedCheck()
    let keptDownloadRequests = KeptDownloadRequests()
    /// Counts the requests of the app to keep everything or to release it.
    let keepEverythingRequests = OSAllocatedUnfairLock(initialState: 0)
    /// The items macOS is asked for, and whether it asked this extension for them since. It does so for items it does not know.
    let itemsLookedUp = OSAllocatedUnfairLock<[NSFileProviderItemIdentifier: Bool]>(initialState: [:])

    /// Where macOS shows an item.
    var locateItem: @Sendable (NSFileProviderItemIdentifier) async throws -> URL
    /// Has macOS offer everything again that is excluded from sync.
    var requestExcludedItems: @Sendable () -> Void
    /// Has macOS ask what changed on the server.
    var signalWorkingSet: @Sendable () -> Void
    /// Has macOS send every change again that waits for the user or for a restore from the Trash.
    var repeatHeldChanges: @Sendable () async throws -> Void
    /// The failures macOS was already told about. A restart of the extension forgets them, because macOS can have missed the signal.
    let editsRepeatedAfterTrash = OSAllocatedUnfairLock<Set<OpenFailureRecord>>(initialState: [])
    let changesRepeatedAfterDeletion = OSAllocatedUnfairLock<Set<OpenFailureRecord>>(initialState: [])
    /// The edits that can be gone, because the user deleted their folder and macOS restores it.
    let editsToAskFor = OSAllocatedUnfairLock<[UnsentEditRecord]>(initialState: [])
    let questionWindow = OSAllocatedUnfairLock(initialState: QuestionWindow())
    /// Has macOS send the contents of a file as an edit.
    var requestContents: @Sendable (NSFileProviderItemIdentifier) async throws -> Void
    /// Has macOS send where an item is, with its contents if it is a file and this Mac has them.
    var requestItem: @Sendable (NSFileProviderItemIdentifier, _ isFolder: Bool) async throws -> Void
    /// Has macOS send again what it was told to repeat. See ``noteChangeAnswer(_:of:)``.
    var requestRepeat: @Sendable (NSFileProviderItemIdentifier) async throws -> Void
    var waitBeforeRepeat: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    let repeatedRequests = RepeatedRequests()
    /// Reads a file in the user's folder.
    var readContents: @Sendable (NSFileProviderItemIdentifier) async -> Void
    /// How far reading a file got whose contents macOS did not offer.
    enum ContentsRead {
        /// macOS can still bring the contents back.
        case running
        /// The server said meanwhile that it does not have the file.
        case confirmedMissing
        /// The file is not read again, because macOS sends the item after each read.
        case finished
    }

    let contentsReads = OSAllocatedUnfairLock<[NSFileProviderItemIdentifier: ContentsRead]>(initialState: [:])
    /// How long to wait after a read that says nothing. macOS sends the item again at once after each read.
    var contentsReadRetryDelay = Duration.seconds(10)

    ///
    /// Observation of the process-global `blockSync` user default, used only to notice when synchronization is unblocked.
    ///
    /// See ``observeBlockSync()`` for why the gates do not depend on this.
    ///
    var blockSyncObservation: NSKeyValueObservation?

    /// See ``setServerHold(_:)``.
    let serverHoldState = OSAllocatedUnfairLock(initialState: (reason: ServerHoldReason?.none, termsCheck: Task<Void, Never>?.none))
    /// Keeps one change of the hold or the pause, and what follows from it, apart from the next.
    let holdChanges = NSRecursiveLock()
    let termsQuestion = TermsQuestion()
    /// How the time between two looks at unaccepted terms passes. Tests end it themselves.
    var waitBeforeTermsCheck: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(60)) }

    // MARK: XPC

    ///
    /// The remote object proxy to interact with the app.
    ///
    /// This is updated by the `NSXPCListenerDelegate` implementation.
    ///
    var app: (any AppProtocol)?

    ///
    /// Connections established by the `NSXPCListenerDelegate` extension on this type.
    ///
    /// The individual interr
    ///
    private(set) var connections = Set<NSXPCConnection>()
    private let connectionsLock = NSLock()

    public var listener = NSXPCListener.anonymous()
    public let serviceName = NSFileProviderServiceName("com.nextcloud.desktopclient.ClientCommunicationService")

    ///
    /// NextcloudKit instance used by this file provider extension object.
    ///
    let ncKit: NextcloudKit
    /// For every request to the server. ``ncKit`` itself only keeps the sessions.
    var remote: RateLimitedRemote { RateLimitedRemote(ncKit, limit: rateLimit, requests: runningRequests, gate: serverGate) }
    let runningRequests = RunningRequests()
    let rateLimit: RateLimit
    let databaseDirectory: URL?
    /// Why the database cannot be used. It is kept in memory only, because the files tell it again.
    let databaseFault = OSAllocatedUnfairLock<DatabaseFault?>(initialState: nil)
    /// How many steps are opening or checking the database right now.
    let databaseChecks = OSAllocatedUnfairLock(initialState: 0)
    private let makeDAVValidationSession: (NextcloudKit, Account, String) -> String
    let clientCodeRequirement: () throws -> String
    var thumbnailFetcher = NextcloudFileProviderKit.fetchThumbnails

    var ncAccount: Account?
    /// For callers outside ``setupLock``.
    var ncKitAccount: String? { setupLock.withLock { ncAccount?.ncKitAccount } }
    var dbManager: FilesDatabaseManager? {
        didSet {
            failureLog.setDatabase(dbManager)
            refreshFolderCountsWhenTheyChange()
        }
    }

    var ignoredFiles: IgnoredFilesMatcher?

    var syncActions = Set<UUID>()
    var errorActions = Set<UUID>()
    var actionsLock = NSLock()

    // Serialization state for `setupDomainAccount(…)`. See the method for details.
    private let setupLock = NSLock()
    private var setupChain: Task<Void, Never> = Task {}

    ///
    /// The last setup request which was not refused. Only its retries continue. Used only within ``setupChain``.
    ///
    private var currentSetupIdentifier: UUID?

    ///
    /// Entered while the saved session is being restored.
    ///
    private let restoration = DispatchGroup()

    ///
    /// Set by ``invalidate()``. The system may already have created another instance for the domain, so this one must not change or report anything anymore.
    ///
    private var isInvalidated = false

    ///
    /// Whether the password of ``ncAccount`` is in the Keychain. Otherwise the account is lost with the process.
    ///
    private var isPasswordSaved = true

    ///
    /// Held while the saved account is changed, so that a removal and a setup do not mix. Taken before ``setupLock``, which is never held during a call to the Keychain.
    ///
    private let credentialLock = NSLock()

    ///
    /// Incremented by ``removeAccount(erasingSession:)``, so setups queued or running before it neither store nor publish their account.
    ///
    private(set) var setupGeneration = 0

    // Waiters parked in `awaitAccount(…)` until `ncAccount` and `dbManager` are published.
    let accountReadyLock = NSLock()
    private(set) var accountReadyWaiters = [UUID: CheckedContinuation<Void, Never>]()

    /// Whether or not we are going to recursively scan new folders when they are discovered.
    /// Apple's recommendation is that we should always scan the file hierarchy fully.
    /// This does lead to long load times when a file provider domain is initially configured.
    /// We can instead do a fast enumeration where we only scan folders as the user navigates through
    /// them, thereby avoiding this issue; the trade-off is that we will be unable to detect
    /// materialized file moves to unexplored folders, therefore deleting the item when we could have
    /// just moved it instead.
    ///
    /// Since it's not desirable to cancel a long recursive enumeration half-way through, we do the
    /// fast enumeration by default. We prompt the user on the client side to run a proper, full
    /// enumeration if they want for safety.
    /// Constant, because the observer of `blockSync` reads it while a setter of it is still running.
    let config: FileProviderDomainDefaults

    /// The HTTP cache and NextcloudKit's logger are configured once per process. A process hosts one extension per domain. The static initialiser runs once, before the first instance logs through it.
    ///
    /// Returns the HTTP cache it replaced, because only that object can erase what is on disk.
    private static let replacedHTTPCache: URLCache = {
        let replacedCache = URLCache.shared
        disableHTTPCache(replacing: replacedCache)
        #if DEBUG
            // The level stays below `.verbose`.
            NKLogFileManager.configure(logLevel: .normal)
        #else
            NKLogFileManager.configure(logLevel: .disabled)
        #endif
        return replacedCache
    }()

    /// No request is cached on disk.
    static func disableHTTPCache(replacing cache: URLCache) {
        // The previous cache is emptied before it is replaced.
        cache.removeAllCachedResponses()
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)
    }

    public required convenience init(domain: NSFileProviderDomain) {
        // The containing application must create a domain using
        // `NSFileProviderManager.add(_:, completionHandler:)`. The system will then launch the
        // application extension process, call `FileProviderExtension.init(domain:)` to instantiate
        // the extension for that domain, and call methods on the instance.
        // Here, before macOS has asked anything of this process.
        removeTemporaryFiles(in: FileManager.default.temporaryDirectory, createdBefore: TemporaryFilesUse.shared.oldestStart, everything: true)
        self.init(domain: domain, ncKit: .shared)
    }

    init(
        domain: NSFileProviderDomain,
        ncKit: NextcloudKit,
        databaseDirectory: URL? = nil,
        globalDefaults: UserDefaults = .standard,
        makeDAVValidationSession: @escaping (NextcloudKit, Account, String) -> String = {
            $0.makeDAVValidationSession(account: $1, userAgent: $2)
        },
        clientCodeRequirement: @escaping () throws -> String = ClientCodeRequirement.sameTeam,
        nextcloudKitLogDirectory: URL? = nil,
        httpCache: URLCache? = nil,
        keychainCalls: Keychain.Calls = Keychain.Calls(),
        itemImport: ItemImport? = nil,
        rateLimit: RateLimit = .shared
    ) {
        self.domain = domain
        let manager = NSFileProviderManager(for: domain)
        self.manager = manager
        createUploadJournalCleanup = CreateUploadJournalCleanup { completion in
            guard let manager else {
                completion(NSFileProviderError(.serverUnreachable))
                return
            }
            manager.waitForChanges(below: .rootContainer, completionHandler: completion)
        }

        // Set up logging.
        log = FileProviderLog(fileProviderDomainIdentifier: domain.identifier)
        logger = FileProviderLogger(category: "FileProviderExtension", log: log)
        failureLog = FailureLog(log: log)
        locateItem = ItemLocator { identifier in
            guard let manager else { throw NSFileProviderError(.providerNotFound) }
            return try await manager.getUserVisibleURL(for: identifier)
        }.locate
        requestExcludedItems = { [logger] in
            manager?.signalErrorResolved(NSFileProviderError(.excludedFromSync)) { error in
                if let error {
                    logger.error("Could not ask for the excluded items.", [.error: error])
                }
            }
        }
        signalWorkingSet = { [logger] in
            manager?.signalEnumerator(for: .workingSet) { error in
                if let error {
                    logger.error("Could not have macOS ask for changes.", [.error: error])
                }
            }
        }
        repeatHeldChanges = {
            guard let manager else { throw NSFileProviderError(.providerNotFound) }
            try await manager.signalErrorResolved(ErrorPolicy.error(for: .inTrash))
        }
        requestContents = { identifier in
            guard let manager else { throw NSFileProviderError(.providerNotFound) }
            try await manager.requestModification(of: .contents, forItemWithIdentifier: identifier)
        }
        requestItem = { identifier, isFolder in
            guard let manager else { throw NSFileProviderError(.providerNotFound) }
            do {
                try await manager.requestModification(of: isFolder ? .parentItemIdentifier : [.parentItemIdentifier, .contents], forItemWithIdentifier: identifier)
            } catch CocoaError.ubiquitousFileUnavailable {
                try await manager.requestModification(of: .parentItemIdentifier, forItemWithIdentifier: identifier)
            }
        }
        requestRepeat = { identifier in
            guard let manager else { throw NSFileProviderError(.providerNotFound) }
            // Changes nothing about the item: macOS sends the date with whatever still waits.
            try await manager.requestModification(of: .lastUsedDate, forItemWithIdentifier: identifier)
        }
        readContents = { [locateItem] identifier in
            guard let url = try? await locateItem(identifier) else { return }
            await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(with: [.readingIntent(with: url)], queue: OperationQueue()) { _ in continuation.resume() }
            }
        }
        self.itemImport = itemImport ?? ItemImport(backingStore: domain.backingStoreIdentity, request: {
            guard let manager else { throw NSFileProviderError(.providerNotFound) }
            try await manager.reimportItems(below: .rootContainer)
        }, requests: .ofProcess)
        config = FileProviderDomainDefaults(identifier: domain.identifier, log: log, globalDefaults: globalDefaults)
        logger.debug("Initializing with domain identifier.", [.domain: domain.identifier.rawValue])

        // Set up NextcloudKit.
        self.ncKit = ncKit
        self.rateLimit = rateLimit
        self.databaseDirectory = databaseDirectory
        recentTransfers = RecentTransfers(file: Self.recentTransfersFile(databaseDirectory: databaseDirectory, domain: domain.identifier), log: log)
        self.makeDAVValidationSession = makeDAVValidationSession
        self.clientCodeRequirement = clientCodeRequirement
        let replacedHTTPCache = Self.replacedHTTPCache
        logger.info("NextcloudKit logging configured.", [.url: NKLogFileManager.shared.currentLogFileURL()])
        keychain = Keychain(domain: domain, log: log, calls: keychainCalls)
        sessionStore = SessionStore(
            config: config,
            keychain: keychain,
            logDirectory: nextcloudKitLogDirectory ?? SessionStore.containerLogDirectory(),
            httpCache: httpCache ?? replacedHTTPCache
        )
        super.init()
        observeBlockSync()
        observeFailures()
        setServerHold(config.serverHold.flatMap(ServerHoldReason.init))
        restoreSession()
    }

    public func invalidate() {
        logger.debug("File provider extension process is being invalidated.")
        setupLock.withLock { isInvalidated = true }
        Task { [log] in await log.flushProblems() }
        // Connections keep this instance alive. The app must connect again, to the instance that replaces it.
        listener.invalidate()
        connectionsLock.withLock { connections }.forEach { $0.invalidate() }
        createUploadJournalCleanup.invalidate()
        repeatedRequests.endAll()
        serverHoldState.withLock { $0.termsCheck?.cancel() }
        blockSyncObservation?.invalidate()
        blockSyncObservation = nil
        failureLog.stopObserving()
        recentTransfers.close()
        // The running drain nudges through this instance's manager and database, so it stops; what is still pending waits for the next enqueue's drain.
        AncestorRefreshCoalescer.shared(for: domain.identifier).cancel()
        dbManager?.lockEndSignal.stop()
        dbManager?.database.checkpointForShutdown()
    }

    /// - Returns: `false` if this instance was invalidated and takes no more connections.
    func addConnection(_ connection: NSXPCConnection) -> Bool {
        connectionsLock.withLock {
            // Checked here, so that invalidate() either sees the connection or prevents it.
            guard isActive else {
                return false
            }

            connections.insert(connection)
            return true
        }
    }

    var hasConnections: Bool {
        connectionsLock.withLock { !connections.isEmpty }
    }

    func removeConnection(_ connection: NSXPCConnection) {
        connectionsLock.withLock { _ = connections.remove(connection) }
    }

    /// Whether ``invalidate()`` was not called yet.
    var isActive: Bool {
        setupLock.withLock { !isInvalidated }
    }

    func insertSyncAction(_ actionId: UUID) {
        logger.debug("Inserting synchronization action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.insert(actionId)
        actionsLock.unlock()
        updatedSyncStateReporting(oldActions: oldActions)
    }

    func insertErrorAction(_ actionId: UUID) {
        logger.debug("Inserting error action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.remove(actionId)
        errorActions.insert(actionId)
        actionsLock.unlock()
        updatedSyncStateReporting(oldActions: oldActions)
    }

    func removeSyncAction(_ actionId: UUID) {
        logger.debug("Removing synchronization action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.remove(actionId)
        errorActions.remove(actionId)
        actionsLock.unlock()
        updatedSyncStateReporting(oldActions: oldActions)
    }

    /// Before macOS gets the answer, so that the app never sees a list without this failure.
    private func failSyncAction(_ actionId: UUID, _ operation: SyncOperation, error: Error) {
        failureLog.record(error, of: operation)
        insertErrorAction(actionId)
    }

    func completeSyncAction(_ actionId: UUID, error: Error?, by server: ServerAccess? = nil) {
        // What a pause holds back is not a failure of the synchronization.
        let isHeld = server?.isHeld == true && (error as? NSFileProviderError)?.code == .serverUnreachable
        if error == nil || isHeld || (error as? CocoaError)?.code == .userCancelled || error.map(ErrorPolicy.isCancelledUpload) == true {
            removeSyncAction(actionId)
        } else {
            insertErrorAction(actionId)
            signalEnumerator(completionHandler: { _ in })
        }
    }

    // MARK: - NSFileProviderReplicatedExtension protocol methods

    public func item(for identifier: NSFileProviderItemIdentifier, request _: NSFileProviderRequest, completionHandler: @Sendable @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        logger.debug("Received request for item.", [.item: identifier])
        itemsLookedUp.withLock { $0[identifier]? = true }

        let progress = Progress(totalUnitCount: 1)

        Task {
            // Same startup race as `fetchContents`, where answering `notAuthenticated` would
            // make the framework treat the item as unreachable rather than not-ready-yet.
            let ncAccount: Account

            do {
                ncAccount = try await awaitAccount()
            } catch {
                logger.error("Not fetching item because account was never set up.", [.item: identifier])
                completionHandler(nil, unavailableError)
                return
            }

            guard let dbManager = usableDatabase else {
                logger.debug("Not fetching item because database is unavailable.", [.item: identifier])
                completionHandler(nil, unavailableError)
                return
            }

            do {
                try await Item.requireRecorded(identifier, account: ncAccount, remoteInterface: remote, dbManager: dbManager, progress: progress, log: log)
                let item = try await Item.resolveStoredItem(
                    identifier: identifier,
                    account: ncAccount,
                    remoteInterface: remote,
                    dbManager: dbManager,
                    includeDeleted: false,
                    log: log
                )
                progress.completedUnitCount = 1
                completionHandler(item, nil)
            } catch {
                completionHandler(nil, error)
            }
        }

        return progress
    }

    public func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?, request _: NSFileProviderRequest, completionHandler: @Sendable @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let operation = SyncOperation(kind: .fetch, item: itemIdentifier)
        guard !blockSync else {
            logger.info("Not fetching contents of item because synchronization is blocked.", [.item: itemIdentifier])
            // Not recorded: macOS does not ask again for a download, so it would stay listed.
            completionHandler(nil, nil, NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)
        logger.debug("Received request to fetch contents of item.", [.item: itemIdentifier])

        guard requestedVersion == nil else {
            // TODO: Add proper support for file versioning
            logger.error("Can't return contents for a specific version as this is not supported.", [.item: itemIdentifier])
            let error = NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
            failSyncAction(actionId, operation, error: error)
            completionHandler(nil, nil, error)
            return Progress()
        }

        let progress = Progress()
        runningOperations.begin(operation, progress: progress)

        Task {
            let (localUrl, updatedItem, error) = await NetworkOperationCancellation(log: log).run(progress: progress) { cancellation in
                await self.performFetchContents(for: itemIdentifier, progress: progress, cancellation: cancellation)
            }
            // A download which the pause canceled is not one the user canceled.
            let isHeld = runningOperations.wasHeld(operation) && error != nil
            let answer = isHeld ? NSFileProviderError(.serverUnreachable) : error
            if !isHeld { failureLog.record(error, of: operation) }
            runningOperations.end(operation)
            if error == nil, let updatedItem, let ncAccount {
                noteDownload(of: updatedItem, account: ncAccount)
            }
            if (error as? NSFileProviderError)?.code == .noSuchItem {
                contentsReads.withLock { if $0[itemIdentifier] == .running { $0[itemIdentifier] = .confirmedMissing } }
            }
            if error == nil || isHeld || (error as? CocoaError)?.code == .userCancelled {
                removeSyncAction(actionId)
            } else {
                insertErrorAction(actionId)
            }
            completionHandler(localUrl, updatedItem, answer)
        }

        return progress
    }

    private func performFetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        progress: Progress,
        cancellation: NetworkOperationCancellation
    ) async -> (URL?, Item?, Error?) {
        guard !cancellation.isCancelled else {
            return (nil, nil, CocoaError(.userCancelled))
        }
        // Wait for the account rather than failing outright: the system starts this process and
        // begins requesting content before the main app has handed the account over, and a
        // rejected fetch is a download the framework may never ask for again.
        let ncAccount: Account
        do {
            ncAccount = try await awaitAccount()
        } catch {
            if cancellation.isCancelled {
                return (nil, nil, CocoaError(.userCancelled))
            }
            logger.error("Not fetching contents for item because account was never set up.", [.item: itemIdentifier])
            return (nil, nil, unavailableError)
        }

        guard !cancellation.isCancelled else {
            return (nil, nil, CocoaError(.userCancelled))
        }
        guard let dbManager = usableDatabase else {
            logger.debug("Not fetching contents for item because database is unavailable.", [.item: itemIdentifier])
            return (nil, nil, unavailableError)
        }

        let item: Item
        do {
            // A progress of its own, because the caller's already belongs to the running fetch, which cancels this task.
            try await Item.requireRecorded(itemIdentifier, account: ncAccount, remoteInterface: remote, dbManager: dbManager, progress: Progress(), log: log)
            item = try await Item.resolveStoredItem(
                identifier: itemIdentifier,
                account: ncAccount,
                remoteInterface: remote,
                dbManager: dbManager,
                taskHandler: { cancellation.register(task: $0) },
                isCancelled: { cancellation.isCancelled },
                log: log
            )
        } catch {
            if cancellation.isCancelled {
                return (nil, nil, CocoaError(.userCancelled))
            }
            logger.error("Could not resolve the item for content fetch.", [.item: itemIdentifier, .error: error])
            return (nil, nil, error)
        }
        guard !cancellation.isCancelled else {
            return (nil, nil, CocoaError(.userCancelled))
        }

        return await item.performFetchContents(domain: domain, progress: progress, dbManager: dbManager, cancellation: cancellation)
    }

    public func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @Sendable @escaping (
            NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?
        ) -> Void
    ) -> Progress {
        let operation = SyncOperation(kind: .create, item: itemTemplate.itemIdentifier, parent: itemTemplate.parentItemIdentifier, name: itemTemplate.filename, bringsContents: url != nil)
        if url != nil {
            forgetSyncedContents(ofOffered: itemTemplate.itemIdentifier)
        }
        guard !blockSync else {
            logger.info("Not creating item because synchronization is blocked.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
            let error = NSFileProviderError(.serverUnreachable)
            failureLog.record(error, of: operation)
            completionHandler(itemTemplate, [], false, error)

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)
        logger.debug("Received request to create item.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
        waitForRestoration()

        guard let ncAccount else {
            logger.debug("Not creating item because account is not set up yet.", [.item: itemTemplate.itemIdentifier])
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(itemTemplate, [], false, error)
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not creating item because ignore list not set up yet.", [.item: itemTemplate.itemIdentifier])
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(itemTemplate, [], false, error)
            return Progress()
        }

        guard let dbManager = usableDatabase else {
            logger.debug("Not creating item because database is unavailable.", [.item: itemTemplate.itemIdentifier])
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(itemTemplate, [], false, error)
            return Progress()
        }

        let progress = Progress()
        createUploadJournalCleanup.createStarted()
        Task {
            defer { createUploadJournalCleanup.createFinished() }
            let change = OfferedChange(operation: operation, baseVersion: nil, contents: url, progress: progress, server: serverAccess(for: operation.item, account: ncAccount, dbManager: dbManager), isImported: options.contains(.mayAlreadyExist))
            do {
                _ = try await admit(change, in: dbManager)
            } catch {
                completeSyncAction(actionId, error: error)
                completionHandler(itemTemplate, [], false, error)
                return
            }
            await performCreation(
                basedOn: itemTemplate,
                options: options,
                account: ncAccount,
                ignoredFiles: ignoredFiles,
                dbManager: dbManager,
                actionId: actionId,
                change: change,
                completionHandler: completionHandler
            )
        }
        return progress
    }

    private func performCreation(
        basedOn itemTemplate: NSFileProviderItem,
        options: NSFileProviderCreateItemOptions = [],
        account: Account,
        ignoredFiles: IgnoredFilesMatcher,
        dbManager: FilesDatabaseManager,
        actionId: UUID,
        change: OfferedChange,
        completionHandler: @Sendable @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) async {
        let (item, creationError) = await Item.createUnlessDeletedOnServer(
            isEdit: change.operation.kind == .modify,
            basedOn: itemTemplate,
            contents: change.contents,
            options: options,
            domain: domain,
            account: account,
            remoteInterface: change.server,
            ignoredFiles: ignoredFiles,
            progress: change.progress,
            dbManager: dbManager,
            appProxy: app,
            log: log
        )
        let answer = change.operation.kind == .create ? creationError : ErrorPolicy.errorForExistingItem(creationError)
        let error = await conclude(change, with: answer, in: dbManager)
        if let fileProviderError = error as? NSFileProviderError, fileProviderError.code == .excludedFromSync {
            removeSyncAction(actionId)
        } else {
            completeSyncAction(actionId, error: error, by: change.server)
        }

        logger.debug("Calling item creation completion handler.", [.item: item?.itemIdentifier, .name: item?.filename, .error: error])
        let replacesContents = options.contains(.mayAlreadyExist) && change.contents != nil && error == nil && item?.isDownloaded == false

        await MainActor.run {
            completionHandler(
                error == nil ? item : item ?? itemTemplate,
                NSFileProviderItemFields(),
                replacesContents,
                error
            )
            Self.markReported(item, error: error, dbManager: dbManager)
        }
    }

    public func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler respond: @Sendable @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let completionHandler: @Sendable (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void = { [weak self, identifier = item.itemIdentifier] result, pending, fetches, error in
            self?.noteChangeAnswer(error, of: identifier)
            respond(result, pending, fetches, error)
        }
        // Only what macOS calls an edit is one.
        let offeredContents = changedFields.contains(.contents) ? newContents : nil
        // An item was modified on disk, process the item's modification
        // TODO: Handle finder things like tags, other possible item changed fields
        let operation = SyncOperation(
            kind: .modify, item: item.itemIdentifier, parent: item.parentItemIdentifier, name: item.filename, bringsContents: offeredContents != nil,
            putsInTrash: changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier == .trashContainer
        )
        if offeredContents != nil {
            forgetSyncedContents(ofOffered: item.itemIdentifier)
        }
        guard !blockSync else {
            // The server gets nothing of a date or a tag, nor anything of the folder itself or its Trash, so nothing waits.
            let isForTheServer = !changedFields.isDisjoint(with: [.contents, .filename, .parentItemIdentifier])
                && item.itemIdentifier != .rootContainer && item.itemIdentifier != .trashContainer
            if !changedFields.isEmpty, !isForTheServer {
                completionHandler(item, [], false, nil)
                return Progress()
            }
            logger.info("Not modifying item because synchronization is blocked.", [.item: item.itemIdentifier])
            let error = NSFileProviderError(.serverUnreachable)
            failureLog.record(error, of: operation)
            completionHandler(item, [], false, error)

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)

        let identifier = item.itemIdentifier
        logger.debug("Received request to modify item.", [.item: item.itemIdentifier])
        waitForRestoration()

        guard let ncAccount else {
            logger.debug("Not modifying item because account not set up yet.", [.item: identifier])
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(item, [], false, error)
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not modifying item because ignore list not set up yet.", [.item: identifier])
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(item, [], false, error)
            return Progress()
        }

        guard let dbManager = usableDatabase else {
            logger.debug("Not modifying item because the database is unavailable.")
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(item, [], false, error)
            return Progress()
        }

        let progress = Progress()

        Task {
            let unsentEdit = offeredContents == nil ? dbManager.unsentEdit(of: identifier.rawValue) : nil
            let change = OfferedChange(
                operation: operation, baseVersion: baseVersion.contentVersion, contents: offeredContents, progress: progress, server: serverAccess(for: identifier, account: ncAccount, dbManager: dbManager),
                canBeMissing: !changedFields.contains(.contents) && item.contentType?.conforms(to: .directory) != true, unsentEdit: unsentEdit,
                putsInTrash: changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier == .trashContainer && dbManager.itemMetadata(identifier)?.isTrashed != true
            )
            let reaction: PendingDecisionRecord.Reaction
            do {
                reaction = try await admit(change, in: dbManager)
            } catch {
                completeSyncAction(actionId, error: error)
                completionHandler(item, [], false, error)
                return
            }
            if let cancelled = await answerToCancelled(reaction, item, change, baseVersion: baseVersion, fields: changedFields, ignoredFiles: ignoredFiles, in: dbManager) {
                completeSyncAction(actionId, error: cancelled.error, by: change.server)
                completionHandler(cancelled.item ?? item, cancelled.pending, false, cancelled.error)
                if reaction == .giveBack, cancelled.error == nil { endCancelledDeletion(ofItem: identifier, in: dbManager) }
                return
            }
            let mustFindEarlierUpload = [.findEarlierUpload, .look].contains(reaction)
            // What arrived is where it was sent to. A new name or folder stays pending then.
            let offeredFields = changedFields
            let changedFields = reaction == .look ? .contents : offeredFields

            let existingItem: Item
            do {
                let source = try await Item.resolveItemToModify(
                    item,
                    baseVersion: baseVersion.contentVersion,
                    changesContents: changedFields.contains(.contents),
                    account: ncAccount,
                    remoteInterface: change.server,
                    dbManager: dbManager,
                    progress: progress,
                    log: log
                )
                guard case let .stored(storedItem) = source else {
                    if changedFields.contains(.contents),
                       let uploaded = try await Item.uploadOfRetiredItem(
                           item, contents: newContents, looksOnServer: mustFindEarlierUpload, account: ncAccount, remoteInterface: change.server, domain: domain, dbManager: dbManager, appProxy: app, progress: progress, log: log
                       )
                    {
                        logger.info("An earlier attempt uploaded the edit.", [.item: identifier])
                        let error = await conclude(change, with: nil, in: dbManager)
                        completeSyncAction(actionId, error: error, by: change.server)
                        let stillPendingFields = Self.locationFields(of: offeredFields, requestedFor: item, missingIn: uploaded)
                        await MainActor.run {
                            // The server can have another version since.
                            completionHandler(uploaded, stillPendingFields, error == nil, error)
                            Self.markReported(uploaded, changedFields: changedFields, error: error, dbManager: dbManager)
                        }
                        return
                    }
                    logger.info("Uploading the edit of an item the server no longer has as a new file.", [.item: identifier])
                    await performCreation(
                        basedOn: item,
                        account: ncAccount,
                        ignoredFiles: ignoredFiles,
                        dbManager: dbManager,
                        actionId: actionId,
                        change: change,
                        completionHandler: completionHandler
                    )
                    return
                }
                if mustFindEarlierUpload {
                    let isTooEarly = try reaction == .look && dbManager.mayStillArrive(identifier.rawValue)
                    existingItem = try await storedItem.findingUnconfirmedUpload(of: newContents, missingIsProof: !isTooEarly, progress: progress, dbManager: dbManager)
                } else {
                    existingItem = storedItem
                }
            } catch let resolutionError {
                logger.error("Could not resolve the item for modification.", [.item: identifier, .error: resolutionError])
                let error = await conclude(change, with: resolutionError, keepsPermission: mustFindEarlierUpload, in: dbManager)
                completeSyncAction(actionId, error: error, by: change.server)
                completionHandler(item, [], false, error)
                return
            }

            let keepsBothVersions = changedFields.contains(.contents) && existingItem.hasConflict(withEditOf: baseVersion.contentVersion, options: options)
            let (modifiedItem, modificationError) = if keepsBothVersions {
                await existingItem.keepEditAsConflictCopy(
                    contents: newContents,
                    itemTarget: item,
                    domain: domain,
                    progress: progress,
                    dbManager: dbManager,
                    appProxy: app,
                    locateItem: locateItem
                )
            } else {
                await existingItem.modify(
                    itemTarget: item,
                    baseVersion: baseVersion,
                    changedFields: changedFields,
                    contents: newContents,
                    options: options,
                    request: request,
                    ignoredFiles: ignoredFiles,
                    domain: domain,
                    progress: progress,
                    dbManager: dbManager,
                    appProxy: app,
                    locateItem: locateItem,
                    requestContents: { [weak self] in try await self?.requestContentsToCreateAgain($0) },
                    requestItem: requestItem
                )
            }

            let error = await conclude(change, with: modificationError, isInItem: !keepsBothVersions, in: dbManager)
            completeSyncAction(actionId, error: error, by: change.server)

            var stillPendingFields = Self.pendingConflictCopyLocationFields(
                changedFields: changedFields,
                requestedItem: item,
                previousItem: existingItem,
                modifiedItem: modifiedItem,
                error: error
            )
            if reaction == .look, error == nil, let modifiedItem {
                stillPendingFields.formUnion(Self.locationFields(of: offeredFields, requestedFor: item, missingIn: modifiedItem))
            }
            logger.debug("Calling item modification completion handler.", [.item: item.itemIdentifier, .name: item.filename, .error: error])
            let pendingFields = stillPendingFields
            await MainActor.run {
                if error == nil, existingItem.metadata.isTrashed, let modifiedItem, modifiedItem.itemIdentifier != identifier {
                    // macOS asks for the former item next, and puts it into the Trash again if there is one.
                    dbManager.deleteItemMetadata(ocId: identifier.rawValue)
                }
                completionHandler(modifiedItem ?? item, pendingFields, keepsBothVersions && error == nil, error)
                Self.markReported(modifiedItem, changedFields: changedFields, error: error, dbManager: dbManager)
                // What the restored folder holds was not reported from the Trash, and macOS does not offer it by itself.
                if error == nil, existingItem.metadata.directory, existingItem.metadata.isTrashed, modifiedItem?.metadata.isTrashed == false {
                    requestExcludedItems()
                }
                // The trash does not list what the server allows, and after an error a search finds the item where it is now.
                if existingItem.metadata.isTrashed, changedFields.contains(.parentItemIdentifier), item.parentItemIdentifier != .trashContainer {
                    signalWorkingSet()
                    Task { await repeatEditsTakenOutOfTrash() }
                }
            }
            if error == nil,
               existingItem.metadata.isPendingConflictCopy,
               let modifiedItem,
               modifiedItem.itemIdentifier != identifier
            {
                existingItem.signalUploadReconciliation(for: domain)
            }
        }

        return progress
    }

    /// Tell File Provider which location changes are still pending after a conflict copy uploads.
    ///
    /// - Parameters:
    ///   - changedFields: The fields File Provider requested to modify.
    ///   - requestedItem: The target filename and parent supplied by File Provider.
    ///   - previousItem: The item before modification, used to identify a pending conflict copy.
    ///   - modifiedItem: The resulting item with the location the upload confirmed.
    ///   - error: The modification error, if any.
    /// - Returns: Requested filename or parent changes that differ from the successful result. An
    ///   empty set indicates that no conflict-copy location fields need to be reported as pending.
    static func pendingConflictCopyLocationFields(
        changedFields: NSFileProviderItemFields,
        requestedItem: NSFileProviderItem,
        previousItem: Item,
        modifiedItem: Item?,
        error: Error?
    ) -> NSFileProviderItemFields {
        guard error == nil, previousItem.metadata.isPendingConflictCopy, let modifiedItem else { return [] }
        return locationFields(of: changedFields, requestedFor: requestedItem, missingIn: modifiedItem)
    }

    /// The requested filename and parent changes which the item does not have.
    private static func locationFields(
        of changedFields: NSFileProviderItemFields, requestedFor requestedItem: NSFileProviderItem, missingIn item: Item
    ) -> NSFileProviderItemFields {
        var pending: NSFileProviderItemFields = []
        if changedFields.contains(.filename), requestedItem.filename != item.filename {
            pending.insert(.filename)
        }
        if changedFields.contains(.parentItemIdentifier), requestedItem.parentItemIdentifier != item.parentItemIdentifier {
            pending.insert(.parentItemIdentifier)
        }
        return pending
    }

    public func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request _: NSFileProviderRequest,
        completionHandler: @Sendable @escaping (Error?) -> Void
    ) -> Progress {
        let operation = SyncOperation(kind: .delete, item: identifier)
        guard !blockSync else {
            logger.info("Not deleting item because synchronization is blocked.", [.item: identifier])
            let error = NSFileProviderError(.serverUnreachable)
            failureLog.record(error, of: operation)
            completionHandler(error)

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)

        logger.debug("Received request to delete item.", [.item: identifier])
        waitForRestoration()

        guard let ncAccount else {
            logger.debug("Not deleting item because account is not set up yet.", [.item: identifier])
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(error)
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not deleting item because ignore list not received.", [.item: identifier])
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(error)
            return Progress()
        }

        guard let dbManager = usableDatabase else {
            logger.debug("Not deleting item because database unavailable.", [.item: identifier])
            let error = unavailableError
            failSyncAction(actionId, operation, error: error)
            completionHandler(error)
            return Progress()
        }

        let progress = Progress(totalUnitCount: 1)
        let server = serverAccess(for: identifier, account: ncAccount, dbManager: dbManager)
        runningOperations.begin(operation, server: server)
        // macOS and the app can ask what runs as soon as there is an answer.
        let completionHandler: @Sendable ((any Error)?) -> Void = { [runningOperations] error in
            runningOperations.end(operation)
            completionHandler(error)
        }
        Task {
            let item: Item
            do {
                if let kept = try await itemOfCancelledDeletion(identifier, server: server, progress: progress, in: dbManager) {
                    logger.info("Refusing a deletion the user cancelled.", [.item: identifier])
                    let refusal = NSFileProviderError(.deletionRejected, userInfo: [NSFileProviderErrorItemKey: kept])
                    concludeDeletion(operation, with: refusal, in: dbManager)
                    removeSyncAction(actionId)
                    completionHandler(refusal)
                    endCancelledDeletion(ofItem: identifier, in: dbManager)
                    return
                }
                guard let resolved = try await Item.resolveItemToDelete(
                    identifier,
                    account: ncAccount,
                    remoteInterface: server,
                    dbManager: dbManager,
                    progress: progress,
                    log: log
                ) else {
                    logger.info("The item to delete is not on the server either.", [.item: identifier])
                    concludeDeletion(operation, with: nil, in: dbManager)
                    removeSyncAction(actionId)
                    progress.completedUnitCount = 1
                    completionHandler(nil)
                    endCancelledDeletion(ofItem: identifier, in: dbManager)
                    return
                }
                item = resolved
            } catch {
                logger.error("Could not resolve the item for deletion.", [.item: identifier, .error: error])
                failSyncAction(actionId, operation, error: error)
                completionHandler(error)
                return
            }

            logger.debug("Found item for identifier.", [.item: identifier, .name: item.filename])
            var error = await item.delete(options: options, domain: domain, deletedVersion: baseVersion.contentVersion, progress: progress, ignoredFiles: ignoredFiles, dbManager: dbManager, changeNotifier: self)
            let isHeld = isHeld(error, by: server)
            if isHeld { error = NSFileProviderError(.serverUnreachable) }

            var concluded = operation
            concluded.mayBeDone = server.evidence.hasUnansweredWrite
            concludeDeletion(concluded, with: error, in: dbManager)
            completeSyncAction(actionId, error: error, by: server)

            progress.completedUnitCount = 1
            logger.debug("Calling item deletion completion handler.", [.item: identifier, .name: item.filename, .error: error])
            completionHandler(error)
        }
        return progress
    }

    public func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request _: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        let operation = SyncOperation(kind: .enumerate, item: containerItemIdentifier)
        do {
            return try FailureRecordingEnumerator(makeEnumerator(for: containerItemIdentifier)) { [failureLog] in
                if !PausedRead.isRefusal($0) { failureLog.record($0, of: operation) }
            }
        } catch {
            if !PausedRead.isRefusal(error) { failureLog.record(error, of: operation) }
            throw PausedRead.forSystem(error)
        }
    }

    private func makeEnumerator(for containerItemIdentifier: NSFileProviderItemIdentifier) throws -> NSFileProviderEnumerator {
        logger.debug("System requested enumerator.", [.item: containerItemIdentifier])

        // Refusing here is what stops remote changes arriving: the app discovers them and signals the working set, but the signal carries no data and reaches this extension as a request for an enumerator, so declining it declines both the push and the polling path.
        //
        // It has to be an error rather than an enumerator which reports nothing. An empty but successful enumeration tells the framework that the container is empty, which for a replicated extension is an instruction to delete every child of it from disk. Failing loses nothing; succeeding emptily loses the user's files.
        guard !blockSync else {
            logger.info("Not providing enumerator for item because synchronization is blocked.", [.item: containerItemIdentifier])
            throw PausedRead.error
        }

        waitForRestoration()

        guard let ncAccount else {
            logger.debug("Not providing enumerator for item because account is not set up yet.", [.item: containerItemIdentifier])
            throw unavailableError
        }

        guard let dbManager = usableDatabase else {
            logger.debug("Not providing enumerator for item because database is unavailable.", [.item: containerItemIdentifier])
            throw unavailableError
        }

        let isPaused: @Sendable () -> Bool = { [weak self] in self?.blockSync ?? false }
        let makeEnumerator: @Sendable () throws -> Enumerator = { [remote, domain, log] in
            try Enumerator(
                enumeratedItemIdentifier: containerItemIdentifier,
                account: ncAccount,
                remoteInterface: remote,
                dbManager: dbManager,
                domain: domain,
                isPaused: isPaused,
                log: log
            )
        }
        guard try Item.isUnknown(containerItemIdentifier, dbManager: dbManager) else {
            return try makeEnumerator()
        }
        return UnrecordedItemEnumerator(storeIdentity: dbManager.storeIdentity) { [remote, log] in
            guard !isPaused() else { throw PausedRead.error }
            try await Item.requireRecorded(containerItemIdentifier, account: ncAccount, remoteInterface: remote, dbManager: dbManager, progress: Progress(), log: log)
            return try makeEnumerator()
        }
    }

    public func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        waitForRestoration()

        guard let ncAccount else {
            logger.debug("Not purging stale local file metadatas because account not set up.")
            completionHandler()
            return
        }

        guard let dbManager = usableDatabase else {
            logger.debug("Not purging stale local file metadatas because database is not available.")
            completionHandler()
            return
        }

        guard let manager else {
            logger.debug("Could not get file provider manager.")
            completionHandler()
            return
        }

        let materialisedEnumerator = manager.enumeratorForMaterializedItems()
        let materialisedObserver = MaterializedEnumerationObserver(account: ncAccount, dbManager: dbManager, log: log) { [weak self] materialized, evicted in
            // Ordinary fetches update the database before this enumeration runs.
            // A fetch that preserves pending upload recovery waits for this confirmation.
            let changed = materialized.union(evicted)
            if let self, !changed.isEmpty {
                refreshRemoveDownloadVisibility(forAncestorsOfFileOcIds: Set(changed.map(\.rawValue)), domain: domain.identifier, manager: manager, dbManager: dbManager, logger: logger)
            }
            completionHandler()
        }
        materialisedObserver.enumerateItems(using: materialisedEnumerator)
    }

    // MARK: - Helper functions

    func signalEnumerator(completionHandler: @Sendable @escaping (_ error: Error?) -> Void) {
        guard let manager else {
            logger.error("Cannot get file provider manager for domain. Cannot signal enumerator.")
            return
        }

        manager.signalEnumerator(for: .workingSet, completionHandler: completionHandler)
    }

    /// Lets the system retry the items it held back after `notAuthenticated`.
    private func signalAuthenticationResolved() {
        manager?.signalErrorResolved(NSFileProviderError(.notAuthenticated)) { error in
            if error != nil {
                self.logger.error("Cannot resolve .notAuthenticated error.", [.error: error?.localizedDescription])
            }
        }
    }

    private func signalEnumeratorAfterAccountSetup() {
        guard let manager else {
            logger.error("Could not get manager for domain. Cannot signal enumerator after account setup.")
            return
        }

        // The account can be removed right after it was published.
        guard ncAccount != nil else {
            return
        }

        signalAuthenticationResolved()
        followServerFeatures()
        // What was answered without a database can be tried again.
        manager.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { error in
            if error != nil {
                self.logger.error("Cannot resolve .serverUnreachable error.", [.error: error?.localizedDescription])
            }
        }

        logger.debug("Signalling enumerators.")
        notifyChange()

        // Also nudge the root container so its enumerator's `enumerateChanges(for:from:)` is
        // invoked shortly after the extension starts. Best-effort: when no enumerator is
        // active for the root container at signal time, the framework debounces the signal
        // and the call is effectively a no-op. The reliable refresh of cached
        // `NSFileProviderItem` snapshots after an extension version bump happens via
        // ``refreshFrameworkCacheIfExtensionVersionChanged`` below; this signal just shortens
        // the path on launches where Finder is already actively viewing the root.
        manager.signalEnumerator(for: .rootContainer) { error in
            if error != nil {
                self.logger.error("Failed to signal root container enumerator after account setup.", [.error: error?.localizedDescription])
            }
        }

        refreshFrameworkCacheIfExtensionVersionChanged()
        keptDownloadRequests.askForAll()
        Task { await completeKeptFolders() }
    }

    ///
    /// On the first launch after the extension bundle's `CFBundleShortVersionString` changes, walk every non-deleted item in the database and call `NSFileProviderManager.requestModification(of: [.lastUsedDate], forItemWithIdentifier:)` for each.
    ///
    /// Each `requestModification` schedules a `modifyItem(…)` call from the framework into this extension. Our `modifyItem` builds a fresh ``Item`` from the database row and returns it via the completion handler — and the fresh `Item`'s ``Item/itemVersion`` carries a `metadataVersion` that embeds the current extension version (see ``Item/itemVersion``). The framework compares that against its cached `metadataVersion` (which was derived under the previous extension version), detects the mismatch, and writes the fresh snapshot — including the freshly computed `userInfo` keys, `contentPolicy`, `fileSystemFlags`, etc. — into its cache.
    ///
    /// Without this iteration, only items in the working set get their cached snapshots refreshed after a version bump (via the version-tagged sync anchor in ``Enumerator``). Placeholder children of containers Finder isn't actively enumerating — the bulk of items in a fresh sync — would otherwise keep their pre-upgrade snapshots until the user actively interacts with them. The same `requestModification(of: [.lastUsedDate], …)` nudge is used by ``Item/signalKeepDownloaded`` for individual keep-downloaded toggles.
    ///
    /// The current bundle version is persisted to ``FileProviderDomainDefaults/lastSeenExtensionVersion`` only after the iteration has finished issuing every nudge, so an interrupted launch redoes the work on the next start rather than skipping items.
    ///
    ///
    private func refreshFrameworkCacheIfExtensionVersionChanged() {
        guard let manager else {
            logger.error("Cannot refresh framework cache because the file provider manager is not available.")
            return
        }

        guard let dbManager else {
            logger.error("Cannot refresh framework cache because the database manager is not available.")
            return
        }

        guard let ncAccount else {
            logger.error("Cannot refresh framework cache because the account is not set up.")
            return
        }

        let bundle = Bundle(for: type(of: self))

        guard let currentVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, currentVersion.isEmpty == false else {
            logger.error("Cannot refresh framework cache because the extension bundle has no CFBundleShortVersionString.")
            return
        }

        let lastSeenVersion = config.lastSeenExtensionVersion

        guard currentVersion != lastSeenVersion else {
            logger.debug("Extension version \"\(currentVersion)\" unchanged since last launch. Skipping framework cache refresh.")
            return
        }

        let items = dbManager
            .itemMetadatas(account: ncAccount.ncKitAccount)
            .filter { metadata in
                !metadata.deleted
                    && metadata.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                    && metadata.ocId != NSFileProviderItemIdentifier.trashContainer.rawValue
            }

        logger.info("Extension version changed from \"\(lastSeenVersion ?? "<nil>")\" to \"\(currentVersion)\". Requesting metadata refresh for \(items.count) item(s).")

        // Fire-and-forget: each `requestModification` returns quickly after scheduling the
        // framework's modifyItem call. Sequential awaits keep the request-queue throughput
        // predictable and avoid spawning one Swift `Task` per database row (which for large
        // synced sets would be wasteful even if the system-level queue would coalesce them).
        Task { [weak self] in
            guard let self else {
                return
            }

            for metadata in items {
                let identifier = NSFileProviderItemIdentifier(metadata.ocId)

                do {
                    try await manager.requestModification(of: [.lastUsedDate], forItemWithIdentifier: identifier)
                } catch {
                    logger.error("Failed to request modification on item for framework cache refresh after extension version bump.", [.item: identifier, .error: error.localizedDescription])
                }
            }

            // Persist the new version once every nudge has been issued — even if some of
            // them errored. The next launch under the same version will skip this work; the
            // small subset of items that errored will refresh through normal user-interaction
            // paths (item(for:), explicit enumeration) once Finder touches them, because the
            // `metadataVersion` comparison still detects the mismatch on those paths.
            config.lastSeenExtensionVersion = currentVersion
            logger.info("Framework cache refresh completed after extension version bump.", [.account: ncAccount])
        }
    }

    ///
    /// Concurrent invocations of this method are serialized: at most one `performSetup(…)` runs
    /// at a time. An account which is already set up — by value equality on ``Account`` — is only
    /// checked with the server again. This prevents concurrent XPC callers from each spinning up
    /// their own `FilesDatabaseManager` (and hence their own database) for the same credentials,
    /// and still tells each of them whether the server accepts the account.
    ///
    /// - Parameters:
    ///     - completionHandler: An optional completion handler which is called once, after the first attempt to authenticate, with an error, if any occurred. Omitting this completion handler is fine, but you won't get notified of errors.
    ///
    @objc func setupDomainAccount(
        user: String,
        userId: String,
        serverUrl: String,
        password: String,
        userAgent: String = "Nextcloud-macOS/FileProviderExt",
        completionHandler: (@Sendable (NSError?) -> Void)? = nil
    ) {
        let account = Account(user: user, id: userId, serverUrl: serverUrl, password: password)

        logger.info("Setting up domain account for user: \(user), userId: \(userId), serverUrl: \(serverUrl), password: \(password.isEmpty ? "<empty>" : "<not-empty>"), ncKitAccount: \(account.ncKitAccount)")

        guard password.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"password\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard serverUrl.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"serverUrl\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard user.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"user\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard userId.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"userId\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        enqueueSetup(
            SetupRequest(account: account, userAgent: userAgent, generation: setupLock.withLock { setupGeneration }),
            completionHandler: completionHandler
        )
    }

    private struct SetupRequest {
        let identifier = UUID()
        let account: Account
        let userAgent: String
        let generation: Int
        var retryCount = 0
    }

    private func enqueueSetup(_ request: SetupRequest, completionHandler: (@Sendable (NSError?) -> Void)? = nil) {
        setupLock.withLock {
            let previous = setupChain

            setupChain = Task { [weak self] in
                await previous.value

                guard let self else {
                    completionHandler?(NSError(.missingAccountInformation))
                    return
                }

                let error = await performSetup(request)
                completionHandler?(error)
                if request.retryCount > 0 {
                    didHandleRetry()
                }
            }
        }
    }

    private func scheduleRetry(of request: SetupRequest) {
        guard request.retryCount < AuthenticationTimeouts.count else {
            logger.error("Giving up on the account setup because the server stayed unreachable.")
            return
        }

        let delay = AuthenticationTimeouts[request.retryCount]
        var retry = request
        retry.retryCount += 1

        // Outside the chain, so that a new request does not wait for the delay.
        Task { [weak self, retry, waitBeforeRetry] in
            await waitBeforeRetry(delay)
            self?.enqueueSetup(retry)
        }
    }

    ///
    /// Store and publish the authenticated account, unless ``removeAccount(erasingSession:)`` superseded its setup.
    ///
    /// - Parameter isSaved: Whether the account was just loaded from ``sessionStore``.
    ///
    func publishAccount(_ account: Account, generation: Int, userAgent: String, isSaved: Bool = false) -> FileProviderErrorCode? {
        credentialLock.lock()
        defer { credentialLock.unlock() }

        let (refusal, passwordIsRequired) = setupLock.withLock {
            (
                reasonNotToPublish(account, generation: generation),
                // A failed write must not replace the account of another owner, nor leave the extension without any account.
                ncAccount.map { !$0.id.utf8.elementsEqual(account.id.utf8) || !$0.serverUrl.utf8.elementsEqual(account.serverUrl.utf8) } ?? false
            )
        }

        if let refusal {
            return refusal
        }

        // Outside `setupLock`, because the Keychain can wait for the user.
        let passwordWasSaved = isSaved || sessionStore.save(account, passwordIsRequired: passwordIsRequired)

        guard passwordWasSaved || !passwordIsRequired else {
            return .credentialStorageUnavailable
        }

        return setupLock.withLock {
            if let refusal = reasonNotToPublish(account, generation: generation) {
                return refusal
            }

            createUploadJournalCleanup.setDatabase(nil)
            ncKit.appendSession(account: account, userAgent: userAgent)
            ncAccount = account
            runningRequests.open()
            isPasswordSaved = passwordWasSaved

            return nil
        }
    }

    /// Must be called with ``setupLock`` held.
    private func reasonNotToPublish(_ account: Account, generation: Int) -> FileProviderErrorCode? {
        guard !isInvalidated, generation == setupGeneration else {
            logger.info("Not publishing the authenticated account because it was removed or the extension stopped meanwhile.")
            return .missingAccountInformation
        }

        // Two legacy domains can have the same login-derived key in the shared session store.
        if let session = ncKit.nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount) {
            guard session.userId.utf8.elementsEqual(account.id.utf8),
                  session.urlBase.utf8.elementsEqual(account.serverUrl.utf8)
            else {
                logger.error("The active session belongs to a different DAV account.")
                return .invalidCredentials
            }
        }

        return nil
    }

    ///
    /// Try again to save the password of the published account, if that failed before.
    ///
    private func savePasswordIfNeeded(of account: Account, generation: Int) -> FileProviderErrorCode? {
        credentialLock.lock()
        defer { credentialLock.unlock() }

        let (isCurrent, isSaved) = setupLock.withLock { (!isInvalidated && generation == setupGeneration, isPasswordSaved) }

        guard isCurrent else {
            return .missingAccountInformation
        }

        guard isSaved || sessionStore.save(account, passwordIsRequired: true) else {
            return .credentialStorageUnavailable
        }

        setupLock.withLock { isPasswordSaved = true }
        return nil
    }

    ///
    /// Forget the account and delete its stored password, superseding every setup queued or running until now.
    ///
    /// - Parameter erasingSession: Whether to also delete everything else saved for the domain. Otherwise it still belongs to the same server and user.
    /// - Parameter keepingFailures: Whether the list of failures stays, with its questions, because the domain may not be removed after all.
    /// - Returns: `true` if no password of the domain is left in the keychain and, with `erasingSession`, no list of failures; `false` also if this instance was invalidated and deleted nothing.
    ///
    @discardableResult
    func removeAccount(erasingSession: Bool = false, keepingFailures: Bool = false) -> Bool {
        credentialLock.lock()
        defer { credentialLock.unlock() }

        let removed: (key: String, account: Account?)? = setupLock.withLock {
            guard !isInvalidated else {
                return nil
            }

            setupGeneration += 1
            defer { ncAccount = nil }
            createUploadJournalCleanup.setDatabase(nil)
            return (ncAccount?.ncKitAccount ?? domain.identifier.rawValue, ncAccount)
        }

        guard let removed else {
            logger.error("Not removing the account because the extension was invalidated.")
            return false
        }

        // In this order: signed out first, so that what the session's end cuts off is told apart from what somebody cancels, and the hold last, because lifting it lets held work go, which must find no way to the server.
        if !erasingSession {
            runningRequests.signOut()
        }

        // While `credentialLock` is held no setup can install a session again.
        forgetLogin(of: removed.account, key: removed.key)

        // It belongs to the account, whose successor is to be set up and asked about anew.
        setServerHold(nil)

        guard erasingSession else {
            return keychain.deletePassword()
        }

        ignoredFiles = nil
        if !keepingFailures {
            recentTransfers.erase()
        }
        // A database which cannot be used is not written. The app deletes it with the directory of the account.
        let isUnusable = databaseFault.withLock { fault in
            defer { fault = nil }
            return fault != nil
        }
        let hasNoFailures = keepingFailures
            || failureLog.erase(databaseAt: isUnusable ? nil : MetadataDatabase.databaseLocation(in: databaseDirectory, for: domain.identifier))
        ncKit.clearAccountErrorState(for: removed.key)
        return sessionStore.erase() && hasNoFailures
    }

    /// Takes the password and the cookies of the login out of this process, and the cookies off the disk.
    private func forgetLogin(of account: Account?, key: String) {
        ncKit.removeSession(account: key)
        if let account {
            NextcloudKit.deleteCookies(user: account.username, serverUrl: account.serverUrl)
        }
        // An earlier process may have left cookies, and this one no account.
        if let user = config.user, let serverUrl = config.serverUrl {
            NextcloudKit.deleteCookies(user: user, serverUrl: serverUrl)
        }
    }

    /// Save the ignore list for the next launch and use it from now on.
    ///
    func setIgnoredFiles(patterns: [String]) {
        guard isActive else {
            logger.error("Not changing the ignore list because the extension was invalidated.")
            return
        }

        let isNarrowed = !Set(config.ignoreList ?? []).isSubset(of: patterns)
        config.ignoreList = patterns
        ignoredFiles = IgnoredFilesMatcher(ignoreList: patterns, log: log)
        // macOS does not offer by itself what it excluded under a pattern that is gone.
        if isNarrowed {
            requestExcludedItems()
        }
    }

    // MARK: - Restoring the saved session

    ///
    /// Publish the account and ignore list saved by an earlier process.
    ///
    /// The server is not asked first: it accepted this account when it was saved, and the folder must work while it is unreachable. If it rejects the password now, each request reports that.
    /// The work runs on a queue of its own because the Keychain can wait for the user and the database can need a migration.
    ///
    private func restoreSession() {
        if let patterns = config.ignoreList {
            ignoredFiles = IgnoredFilesMatcher(ignoreList: patterns, log: log)
        }

        guard sessionStore.hasAccount else {
            return
        }

        let restoration = restoration
        let generation = setupGeneration
        restoration.enter()

        // Setups wait, so that the older account cannot replace a newer one.
        setupChain = Task {
            await withCheckedContinuation { continuation in
                restoration.notify(queue: .global()) { continuation.resume() }
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let isRestored = self?.publishSavedAccount(generation: generation) ?? false
            restoration.leave()

            if isRestored {
                self?.resumeRequestsAfterAccountSetup()
            }
        }
    }

    private func publishSavedAccount(generation: Int) -> Bool {
        guard let account = sessionStore.loadAccount() else {
            logger.info("Not restoring the account because its password is not stored.")
            return false
        }

        do {
            let database = try openDatabase(for: account)

            if let error = activate(account, database: database, generation: generation, userAgent: Self.userAgent, isSaved: true) {
                logger.error("Could not restore the account.", [.error: NSError(error)])
                return false
            }
        } catch {
            logger.fault("Could not open the metadata database. The account is not restored.", [.error: error])
            return false
        }

        logger.info("Restored the account.")
        return true
    }

    ///
    /// Block a synchronous request of the system until the saved session is restored, at most as long as ``awaitAccount(timeoutNanoseconds:onWaiting:)`` waits.
    ///
    func waitForRestoration() {
        if restoration.wait(timeout: .now() + 10) == .timedOut {
            logger.error("The saved account is still not restored.")
        }
    }

    ///
    /// Identifies the extension to the server until the app sends its own user agent.
    ///
    private static let userAgent: String = {
        let info = Bundle.main.infoDictionary
        let name = info?["CFBundleName"] as? String ?? "FileProviderExt"
        let version = info?["CFBundleShortVersionString"] as? String ?? "0"
        return "\(name)/\(version) (macOS)"
    }()

    // MARK: - Setting up an account

    ///
    /// Runs the actual account setup work for one ``Account``.
    ///
    /// Must only be invoked from the ``setupChain`` serialization queue established by
    /// ``setupDomainAccount(user:userId:serverUrl:password:userAgent:completionHandler:)``.
    ///
    private func performSetup(_ request: SetupRequest) async -> NSError? {
        let account = request.account.preservingAccountKey(from: config)

        guard isCurrent(request.generation) else {
            logger.info("Cancelling domain account setup because the account was removed meanwhile.")
            return NSError(.missingAccountInformation)
        }

        guard request.retryCount == 0 || request.identifier == currentSetupIdentifier else {
            logger.info("Not trying the account setup again because of a newer one.")
            return nil
        }

        // Pending uploads belong to the saved account.
        guard sessionStore.accepts(account) else {
            logger.error("Refusing the account because the domain belongs to another server or user.")
            return NSError(.differentAccount)
        }

        currentSetupIdentifier = request.identifier

        let sessionKey = makeDAVValidationSession(ncKit, account, request.userAgent)
        defer { ncKit.removeDAVValidationSession(sessionKey) }

        // During the wait of a server that limits requests, as if it could not be reached, so that the setup is tried again. The same while paused. What is already set up needs no server to be confirmed while nothing is to be sent.
        var authAttemptState = AuthenticationAttemptResultState.connectionError
        if blockSync, setupLock.withLock({ account == ncAccount && dbManager != nil }) {
            authAttemptState = .success
        } else if config.blockSync != true, !remote.isWaiting(account) {
            // A hold for the server never refuses an account, without which its terms cannot be asked about.
            authAttemptState = await ncKit.tryAuthenticationAttempt(
                account: account,
                sessionKey: sessionKey,
                options: NKRequestOptions(checkInterceptor: false)
            )
        }

        // `nil` if the setup was superseded.
        let isSetUp: Bool? = setupLock.withLock {
            !isInvalidated && request.generation == setupGeneration ? account == ncAccount && dbManager != nil : nil
        }

        guard let isSetUp else {
            logger.info("Cancelling domain account setup because the account was removed meanwhile.")
            return NSError(.missingAccountInformation)
        }

        switch authAttemptState {
            case .authenticationError:
                logger.error("Authentication failed due to bad credentials.")
                return NSError(.invalidCredentials)
            case .connectionError:
                logger.error("Authentication failed due to a connection error.")

                if !isSetUp {
                    scheduleRetry(of: request)
                }

                return NSError(.connection)
            case .success:
                logger.info("Successfully authenticated.")
        }

        guard !isSetUp else {
            logger.info("The account is already set up.")
            ncKit.clearAccountErrorState(for: account.ncKitAccount)
            signalAuthenticationResolved()
            return savePasswordIfNeeded(of: account, generation: request.generation).map { NSError($0) }
        }

        // Not on the main actor: opening the database may import or migrate it, and the Keychain can wait for the user.
        let databaseManager: FilesDatabaseManager

        do {
            databaseManager = try openDatabase(for: account)
        } catch {
            // Without its database the domain stays unavailable; every request keeps failing until a later setup succeeds.
            logger.fault("Could not open the metadata database. The domain is not set up.", [.error: error])
            return NSError(.databaseUnavailable)
        }

        if let error = activate(account, database: databaseManager, generation: request.generation, userAgent: request.userAgent) {
            return NSError(error)
        }

        resumeRequestsAfterAccountSetup()
        return setupLock.withLock { isPasswordSaved } ? nil : NSError(.credentialStorageUnavailable)
    }

    private func isCurrent(_ generation: Int) -> Bool {
        setupLock.withLock { !isInvalidated && generation == setupGeneration }
    }

    /// Run `work` after what is being set up, and before anything set up later.
    func onSetupChain(_ work: @escaping @Sendable () async -> Void) async {
        let task = setupLock.withLock {
            let previous = setupChain
            let task = Task {
                await previous.value
                await work()
            }
            setupChain = task
            return task
        }
        await task.value
    }

    /// Open the database of the known account again, which needs no server.
    func reopenDatabase() throws {
        databaseChecks.withLock { $0 += 1 }
        defer { databaseChecks.withLock { $0 -= 1 } }
        let generation = setupLock.withLock { setupGeneration }

        guard let account = ncAccount ?? sessionStore.loadAccount() else {
            return
        }

        let database = try openDatabase(for: account)
        let isSaved = ncAccount == nil || setupLock.withLock { isPasswordSaved }

        if let error = activate(account, database: database, generation: generation, userAgent: Self.userAgent, isSaved: isSaved) {
            throw NSError(error)
        }

        resumeRequestsAfterAccountSetup()
    }

    /// Stop using a database which turned out to be damaged, and open it again: that repairs it or finds out what to ask.
    func stopUsingDamaged(_ database: FilesDatabaseManager) {
        guard dbManager === database else {
            return
        }

        logger.fault("The metadata database is damaged. Nothing more is sent to the server until it is checked.")
        databaseChecks.withLock { $0 += 1 }
        defer { databaseChecks.withLock { $0 -= 1 } }
        createUploadJournalCleanup.setDatabase(nil)
        credentialLock.withLock { dbManager = nil }
        failureLog.discard(database)
        runningOperations.closeAll()
        database.lockEndSignal.stop()
        try? database.database.writer.close()

        do {
            try reopenDatabase()
        } catch {
            logger.fault("The damaged metadata database cannot be used.", [.error: error])
        }
    }

    ///
    /// Publish an account together with its database and release the requests waiting for them.
    ///
    func activate(_ account: Account, database: FilesDatabaseManager, generation: Int, userAgent: String, isSaved: Bool = false) -> FileProviderErrorCode? {
        if let error = publishAccount(account, generation: generation, userAgent: userAgent, isSaved: isSaved) {
            return error
        }

        // With a database already in use, as for a new password, an upload can be running.
        if dbManager == nil {
            removeTemporaryFiles(in: database.temporaryDirectory, createdBefore: TemporaryFilesUse.shared.oldestStart)
            cleanupAbandonedChunkUploads(
                usingRemoteInterface: remote,
                dbManager: database,
                logger: logger
            )
        }
        if let backingStore = itemImport.backingStore {
            database.noteBackingStore(backingStore)
        }
        guard useDatabase(database, generation: generation) else { return .missingAccountInformation }
        setupLock.withLock {
            if generation == setupGeneration {
                createUploadJournalCleanup.setDatabase(database)
            }
        }

        // `setup` replaces the shared HTTP cache, so the capacities are given again.
        ncKit.setup(groupIdentifier: Bundle.main.bundleIdentifier, memoryCapacity: 0, diskCapacity: 0)
        signalAccountReady()
        return nil
    }

    /// - Returns: `false` if the account was removed meanwhile. Its removal must not be followed by anything stored for it.
    func useDatabase(_ database: FilesDatabaseManager, generation: Int) -> Bool {
        credentialLock.withLock {
            guard isCurrent(generation) else { return false }
            dbManager = database
            recentTransfers.resume()
            if database.wasRepaired {
                noteRepairedDatabase()
            }
            return true
        }
    }

    func resumeRequestsAfterAccountSetup() {
        // Also for a limit which arrived while there was no database.
        handOverTopFoldersAgain()
        signalEnumeratorAfterAccountSetup()
        requestImportIfNeeded()
        Task { await requestEditsLeftWaiting() }
        createUploadJournalCleanup.schedule()
    }

    ///
    /// The domain account, waiting up to `timeoutNanoseconds` for setup to publish it and its database.
    ///
    /// - Throws: `NSFileProviderError(.notAuthenticated)` when no account arrives within
    ///   `timeoutNanoseconds`, or `CancellationError` when the waiting task is cancelled.
    ///
    func awaitAccount(
        timeoutNanoseconds: UInt64? = nil,
        onWaiting: @Sendable () -> Void = {}
    ) async throws -> Account {
        try Task.checkCancellation()
        if let ncAccount, dbManager != nil {
            return ncAccount
        }

        let timeoutNanoseconds = timeoutNanoseconds ?? accountTimeoutNanoseconds
        let token = UUID()
        var timeoutTask: Task<Void, Never>?
        defer { timeoutTask?.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                accountReadyLock.lock()
                accountReadyWaiters[token] = continuation
                accountReadyLock.unlock()

                // Setup may have finished between the check above and the enqueue.
                if (ncAccount != nil && dbManager != nil) || Task.isCancelled {
                    resumeAccountWaiter(token)
                    return
                }

                timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    } catch {
                        return
                    }
                    self?.resumeAccountWaiter(token)
                }
                onWaiting()
            }
        } onCancel: {
            self.resumeAccountWaiter(token)
        }
        try Task.checkCancellation()

        // Read after the resume, not at the resume site: a timeout that races an account landing a
        // moment later should still hand back the account rather than fail the request.
        guard let account = ncAccount else {
            throw NSFileProviderError(.notAuthenticated)
        }

        return account
    }

    ///
    /// Resume one parked waiter, if it has not been resumed already.
    ///
    private func resumeAccountWaiter(_ token: UUID) {
        accountReadyLock.lock()
        let continuation = accountReadyWaiters.removeValue(forKey: token)
        accountReadyLock.unlock()
        continuation?.resume()
    }

    ///
    /// Release everything parked in ``awaitAccount(timeoutNanoseconds:)`` once setup has published
    /// ``ncAccount`` and ``dbManager``.
    ///
    func signalAccountReady() {
        accountReadyLock.lock()
        let waiters = accountReadyWaiters
        accountReadyWaiters.removeAll()
        accountReadyLock.unlock()

        if !waiters.isEmpty {
            logger.debug("Account is set up; releasing \(waiters.count) waiting request(s).")
        }

        for continuation in waiters.values {
            continuation.resume()
        }
    }

    func updatedSyncStateReporting(oldActions: Set<UUID>) {
        actionsLock.lock()

        guard oldActions.isEmpty != syncActions.isEmpty else {
            logger.debug("Cancelling synchronization state report due to lack of state change.")
            actionsLock.unlock()
            return
        }

        var argument: String?

        if oldActions.isEmpty, !syncActions.isEmpty {
            argument = "SYNC_STARTED"
        } else if !oldActions.isEmpty, syncActions.isEmpty {
            argument = errorActions.isEmpty ? "SYNC_FINISHED" : "SYNC_FAILED"
            errorActions = []
        }

        actionsLock.unlock()

        guard let argument else {
            logger.error("State argument is nil.")
            return
        }

        logger.debug("Reporting synchronization state.", [.name: argument])

        app?.reportSyncStatus(argument, forDomainIdentifier: domain.identifier.rawValue)
    }

    /// Reports the extension's current synchronization state to the app unconditionally.
    ///
    /// Unlike ``updatedSyncStateReporting(oldActions:)``, which is edge-triggered and deliberately
    /// bails when sync activity has not changed, this always emits a report. The main app opens an
    /// XPC connection to the extension on launch; at that point it needs the current resting state
    /// — typically idle, i.e. "all good".
    func reportCurrentSyncState() {
        actionsLock.lock()
        let syncing = !syncActions.isEmpty
        let failed = !errorActions.isEmpty
        actionsLock.unlock()

        let argument = if syncing {
            "SYNC_STARTED"
        } else if failed {
            "SYNC_FAILED"
        } else {
            "SYNC_FINISHED"
        }

        logger.debug("Reporting current synchronization state on request.", [.name: argument])

        app?.reportSyncStatus(argument, forDomainIdentifier: domain.identifier.rawValue)
    }
}
