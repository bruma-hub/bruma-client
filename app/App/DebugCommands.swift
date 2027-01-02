// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

#if DEBUG
    import AppKit
    import ClientCore

    /// Command line for tests: `--status` and `--remove-account` act through the running app, if there is one, and
    /// `--pending`, `--cancel`, `--upload`, `--answer`, `--answer-database`, `--pause` and `--resume` need it.
    enum DebugCommand: Codable {
        case addAccount(server: String, login: String)
        case removeAccount(Account.ID)
        case status
        case pending
        case pause, resume
        case cancel(item: String, account: Account.ID)
        case upload(item: String, account: Account.ID)
        case answer(item: String, revision: Int, choice: Question.Choice, account: Account.ID)
        case answerDatabase(choice: DatabaseProblem.Choice, account: Account.ID)

        struct Failure: Error, CustomStringConvertible {
            let description: String
        }

        init?(arguments: [String]) {
            switch arguments.dropFirst().first {
                case "--add-account":
                    guard arguments.count == 4 else {
                        Self.exitWithUsage("--add-account <server> <login>, with the password in CLIENT_PASSWORD")
                    }
                    self = .addAccount(server: arguments[2], login: arguments[3])
                case "--remove-account":
                    guard arguments.count == 3, let id = UUID(uuidString: arguments[2]) else {
                        Self.exitWithUsage("--remove-account <account id>")
                    }
                    self = .removeAccount(id)
                case "--status":
                    self = .status
                case "--pending":
                    self = .pending
                case "--pause":
                    self = .pause
                case "--resume":
                    self = .resume
                case "--cancel":
                    guard arguments.count == 4, let id = UUID(uuidString: arguments[2]) else {
                        Self.exitWithUsage("--cancel <account id> <item id>, both from --pending")
                    }
                    self = .cancel(item: arguments[3], account: id)
                case "--upload":
                    guard arguments.count == 4, let id = UUID(uuidString: arguments[2]) else {
                        Self.exitWithUsage("--upload <account id> <item id>, both from --pending")
                    }
                    self = .upload(item: arguments[3], account: id)
                case "--answer":
                    guard arguments.count == 6, let id = UUID(uuidString: arguments[2]), let revision = Int(arguments[4]),
                          let choice = Question.Choice(rawValue: arguments[5]), ![.saveACopy, .showInFinder].contains(choice)
                    else {
                        Self.exitWithUsage("--answer <account id> <item id> <revision> <choice>, all from --pending")
                    }
                    self = .answer(item: arguments[3], revision: revision, choice: choice, account: id)
                case "--answer-database":
                    guard arguments.count == 4, let id = UUID(uuidString: arguments[2]),
                          let choice = DatabaseProblem.Choice(rawValue: arguments[3]), choice != .notNow
                    else {
                        Self.exitWithUsage("--answer-database <account id> <choice>, both from --pending")
                    }
                    self = .answerDatabase(choice: choice, account: id)
                default:
                    return nil
            }
        }

        private static func exitWithUsage(_ usage: String) -> Never {
            print("Usage: \(usage)")
            exit(64)
        }

        @MainActor func runAndExit() -> Never {
            Task {
                do {
                    print(try await run())
                    exit(0)
                } catch {
                    print("error: \(error)")
                    exit(1)
                }
            }
            while true { RunLoop.main.run() }
        }

        @MainActor private func run() async throws -> String {
            switch self {
                case let .addAccount(server, login):
                    guard let lock = try InstanceLock.forApp() else { throw Failure(description: "quit the app first") }
                    defer { withExtendedLifetime(lock) {} }
                    return try await Self.addAccount(server: server, login: login)
                case let .removeAccount(id):
                    guard let lock = try InstanceLock.forApp() else { return try await DebugRequests.send(self) }
                    defer { withExtendedLifetime(lock) {} }
                    let model = AppModel(services: .live())
                    await model.start()
                    return try await Self.removeAccount(id, from: model)
                case .status:
                    if Self.isAppRunning { return try await DebugRequests.send(self) }
                    return try await Self.savedStatus()
                case .pending, .pause, .resume, .cancel, .upload, .answer, .answerDatabase:
                    guard Self.isAppRunning else { throw Failure(description: "open the app first") }
                    return try await DebugRequests.send(self)
            }
        }

        private static var isAppRunning: Bool {
            NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                .contains { $0 != .current }
        }

        @MainActor private static func addAccount(server: String, login: String) async throws -> String {
            guard let password = ProcessInfo.processInfo.environment["CLIENT_PASSWORD"], !password.isEmpty else {
                throw Failure(description: "CLIENT_PASSWORD is not set")
            }
            let result = try LoginResult(server: ServerAddress.parse(server), loginName: login, appPassword: password)
            let model = AppModel(services: .live())
            await model.start()
            let session = try await model.addAccount(from: result)
            return session.id.uuidString
        }

        @MainActor static func removeAccount(_ id: Account.ID, from model: AppModel) async throws -> String {
            let preserved = try await model.removeAccount(session(id, of: model))
            return "removed; preserved files: \(preserved?.path(percentEncoded: false) ?? "none")"
        }

        @MainActor private static func session(_ id: Account.ID, of model: AppModel) throws -> AccountSession {
            guard let session = model.sessions.first(where: { $0.id == id }) else {
                throw Failure(description: model.startupProblem ?? "no account has this ID")
            }
            return session
        }

        /// `--status` says when the engines have answered.
        @MainActor static func setPaused(_ paused: Bool, of model: AppModel) -> String {
            model.setPaused(paused)
            return paused ? "pausing" : "resuming"
        }

        // MARK: - Queue

        private struct Queue: Encodable {
            struct Item: Encodable {
                let id, path, kind: String
                /// Nil while it is in progress.
                let waitingSince: Date?
                let canCancel: Bool
                /// Of a running transfer, if they are known.
                let completedBytes, totalBytes: Int64?

                init(_ item: QueueItem) {
                    id = item.id
                    path = item.path
                    kind = switch item.kind {
                        case .download: "download"
                        case .upload: "upload"
                        case .deletion: "deletion"
                        case .change: "change"
                    }
                    waitingSince = if case let .waiting(date) = item.state { date } else { nil }
                    canCancel = item.canCancel
                    completedBytes = item.transferred?.completed
                    totalBytes = item.transferred?.total
                }
            }

            struct Recent: Encodable {
                let id, kind, name: String
                let path: String?
                let date: Date

                init(_ transfer: RecentTransfer) {
                    (id, name, path, date) = (transfer.id, transfer.name, transfer.path, transfer.date)
                    kind = "\(transfer.kind)"
                }
            }

            struct OnlyHere: Encodable {
                let id, path: String
                let canceled: Date
            }

            struct Question: Encodable {
                let id, path, text: String
                /// The user's version, if it is another file.
                let copy: String?
                /// How far that got into the item.
                let progress: String?
                let choices: [ClientCore.Question.Choice]
                let revision: Int
                let date: Date
            }

            struct Database: Encodable {
                let text, consequence: String
                let choices: [DatabaseProblem.Choice]
            }

            struct Problem: Encodable {
                let id: String?
                let path, reason: String
            }

            let account: UUID
            var database: Database?
            var lostInRepair: [String]?
            var queue: [Item]?
            var recent: [Recent]?
            var onlyOnThisMac: [OnlyHere]?
            var questions: [Question]?
            /// The ones that are not held for a question.
            var otherProblems: [Problem]?
            var error: String?
        }

        @MainActor static func pending(of model: AppModel) async throws -> String {
            if let problem = model.startupProblem { throw Failure(description: problem) }
            var queues: [Queue] = []
            for session in model.sessions {
                var queue = Queue(account: session.id)
                if let problem = session.databaseProblem {
                    queue.database = Queue.Database(
                        text: problem.text(account: session.account.displayName), consequence: problem.consequence,
                        choices: problem.choices
                    )
                }
                queue.lostInRepair = session.databaseLosses?.phrases
                await session.readRecentTransfers()
                queue.recent = session.recentTransfers.map(Queue.Recent.init)
                do {
                    queue.queue = try await session.pendingActions.items().map(Queue.Item.init)
                    queue.onlyOnThisMac = try await session.pendingActions.onlyHere().map {
                        Queue.OnlyHere(id: $0.id, path: $0.path, canceled: $0.date)
                    }
                    let questions = try await session.pendingActions.questions()
                    queue.questions = questions.map {
                        Queue.Question(
                            id: $0.id, path: $0.path, text: $0.text, copy: $0.copy?.path, progress: $0.copy?.progress.rawValue,
                            choices: $0.choices, revision: $0.revision, date: $0.date
                        )
                    }
                    queue.otherProblems = session.status.problems.without(questions).map {
                        Queue.Problem(id: $0.itemIdentifier, path: $0.path, reason: $0.reason)
                    }
                } catch {
                    queue.error = "\(error)"
                }
                queues.append(queue)
            }
            return try json(queues)
        }

        @MainActor static func cancel(_ item: String, account: Account.ID, of model: AppModel) async throws -> String {
            try await session(account, of: model).pendingActions.cancel(item).rawValue
        }

        @MainActor static func upload(_ item: String, account: Account.ID, of model: AppModel) async throws -> String {
            try await session(account, of: model).pendingActions.upload(item).rawValue
        }

        @MainActor static func answer(
            _ item: String, revision: Int, choice: Question.Choice, account: Account.ID, of model: AppModel
        ) async throws -> String {
            try await session(account, of: model).pendingActions.answerQuestion(of: item, revision: revision, with: choice).rawValue
        }

        @MainActor static func answerDatabase(
            _ choice: DatabaseProblem.Choice, account: Account.ID, of model: AppModel
        ) async throws -> String {
            let session = try session(account, of: model)
            guard let lost = try await session.answerDatabaseProblem(with: choice) else { return "changed" }
            return "accepted; lost: \(lost.isEmpty ? "nothing" : lost.phrases.joined(separator: "; "))"
        }

        // MARK: - Status

        private struct Status: Encodable {
            let id: UUID
            let folder: String?
            let enabled, connected: Bool
            /// Nil without the app, which is the one that knows it.
            var state: String?
            /// The reason by path; nil without the app.
            var excluded: [String: String]?
            /// Nil without the app.
            var push: Bool?
            /// Whether the engine holds changes back; nil without the app.
            var paused: Bool?
        }

        @MainActor static func status(of model: AppModel) async throws -> String {
            if let problem = model.startupProblem { throw Failure(description: problem) }
            var statuses: [Status] = []
            for session in model.sessions {
                statuses.append(Status(
                    id: session.id, folder: await session.location()?.path(percentEncoded: false),
                    enabled: session.isFolderEnabled, connected: session.isConnected,
                    state: String(describing: SyncState.of(session.status)),
                    excluded: Dictionary(uniqueKeysWithValues: session.excludedItems.map { ($0.path, $0.reason) }),
                    push: await session.hasPush, paused: session.isPaused
                ))
            }
            return try json(statuses)
        }

        /// Without the app nothing is connected; reading the list starts and changes nothing.
        @MainActor private static func savedStatus() async throws -> String {
            let services = AccountServices.live()
            let folders = try await services.folders.folders()
            var statuses: [Status] = []
            for account in try services.store.load() {
                let folder = folders[account.id]
                var location: URL?
                if let folder { location = try? await services.folders.location(of: folder) }
                statuses.append(Status(
                    id: account.id, folder: location?.path(percentEncoded: false),
                    enabled: folder?.isEnabled ?? false, connected: false
                ))
            }
            return try json(statuses)
        }

        private static func json(_ answer: some Encodable) throws -> String {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(answer), as: UTF8.self)
        }
    }

    /// Carries commands to the running app. Everything travels in the notification's object: macOS removes the
    /// user info of notifications from sandboxed apps.
    @MainActor enum DebugRequests {
        private struct Request: Codable {
            let id: UUID
            let command: DebugCommand
        }

        private struct Answer: Codable {
            let id: UUID
            let output: String?
            let error: String?
        }

        private static let prefix = Bundle.main.bundleIdentifier ?? ""
        private static let requestName = Notification.Name("\(prefix).debug.request")
        private static let answerName = Notification.Name("\(prefix).debug.answer")
        // Longer than a removal without connection to the engine or the server.
        private static let limit = Duration.seconds(180)

        static func answer(with model: AppModel) {
            var received: Set<UUID> = []
            observe(requestName) { (request: Request) in
                guard received.insert(request.id).inserted else { return }
                Task {
                    // Before that, the accounts are not known.
                    await model.start()
                    let answer: Answer
                    do {
                        let output = switch request.command {
                            case .status: try await DebugCommand.status(of: model)
                            case let .removeAccount(id): try await DebugCommand.removeAccount(id, from: model)
                            case .pending: try await DebugCommand.pending(of: model)
                            case .pause: DebugCommand.setPaused(true, of: model)
                            case .resume: DebugCommand.setPaused(false, of: model)
                            case let .cancel(item, account): try await DebugCommand.cancel(item, account: account, of: model)
                            case let .upload(item, account): try await DebugCommand.upload(item, account: account, of: model)
                            case let .answer(item, revision, choice, account):
                                try await DebugCommand.answer(item, revision: revision, choice: choice, account: account, of: model)
                            case let .answerDatabase(choice, account):
                                try await DebugCommand.answerDatabase(choice, account: account, of: model)
                            case .addAccount: throw DebugCommand.Failure(description: "quit the app first")
                        }
                        answer = Answer(id: request.id, output: output, error: nil)
                    } catch {
                        answer = Answer(id: request.id, output: nil, error: "\(error)")
                    }
                    post(answer, as: answerName)
                }
            }
        }

        static func send(_ command: DebugCommand) async throws -> String {
            let request = Request(id: UUID(), command: command)
            let (answers, continuation) = AsyncStream.makeStream(of: Answer.self)
            observe(answerName) { (answer: Answer) in
                if answer.id == request.id { continuation.yield(answer) }
            }
            Task {
                let end = ContinuousClock.now + limit
                // Again and again, because an app that was just opened does not listen yet.
                while ContinuousClock.now < end {
                    post(request, as: requestName)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                continuation.finish()
            }

            for await answer in answers {
                if let output = answer.output { return output }
                throw DebugCommand.Failure(description: answer.error ?? "")
            }
            throw DebugCommand.Failure(description: "the app did not answer")
        }

        private static func observe<Message: Decodable & Sendable>(
            _ name: Notification.Name, _ receive: @escaping @MainActor (Message) -> Void
        ) {
            DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { notification in
                guard let text = notification.object as? String,
                      let message = try? JSONDecoder().decode(Message.self, from: Data(text.utf8))
                else { return }
                MainActor.assumeIsolated { receive(message) }
            }
        }

        private static func post(_ message: some Encodable, as name: Notification.Name) {
            guard let data = try? JSONEncoder().encode(message) else { return }
            DistributedNotificationCenter.default().postNotificationName(
                name, object: String(decoding: data, as: UTF8.self), userInfo: nil, deliverImmediately: true
            )
        }
    }
#endif
