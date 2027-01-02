// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

#if DEBUG
    import AppKit
    import ClientCore
    import SwiftUI

    /// `--snapshots <directory>` draws the panel, Sync Activity, Add Account, Settings and the report window with sample values, in light and dark,
    /// and quits. It reads no account and starts nothing.
    @MainActor enum Snapshots {
        static func runIfRequested(arguments: [String]) {
            guard arguments.count == 3, arguments[1] == "--snapshots" else { return }
            let application = NSApplication.shared
            application.setActivationPolicy(.regular)
            Task {
                do {
                    try await render(into: directory(arguments[2]))
                    exit(0)
                } catch {
                    print("error: \(error)")
                    exit(1)
                }
            }
            application.run()
            exit(0)
        }

        /// The sandbox lets the app write only into its own container.
        private static func directory(_ path: String) throws -> URL {
            let requested = URL(filePath: path, directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: requested, withIntermediateDirectories: true)
                let probe = requested.appending(path: ".probe")
                try Data().write(to: probe)
                try FileManager.default.removeItem(at: probe)
                return requested
            } catch {
                let own = URL.temporaryDirectory.appending(path: "Snapshots", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
                return own
            }
        }

        private static func render(into directory: URL) async throws {
            for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                for (name, view) in views {
                    let window = NSWindow(contentViewController: NSHostingController(rootView: view))
                    window.title = name
                    window.appearance = NSAppearance(named: appearance)
                    window.isReleasedWhenClosed = false
                    window.makeKeyAndOrderFront(nil)
                    try await Task.sleep(for: .milliseconds(700))
                    guard let frame = window.contentView?.superview,
                          let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
                    else { throw CocoaError(.fileWriteUnknown) }
                    frame.cacheDisplay(in: frame.bounds, to: bitmap)
                    let file = directory.appending(path: "\(name)-\(suffix).png")
                    try bitmap.representation(using: .png, properties: [:])?.write(to: file)
                    print(file.path(percentEncoded: false), window.frame.size)
                    window.close()
                }
            }
        }

        // MARK: - Sample values

        private static let ana = StatusContent.Account(id: UUID(), name: "Ana Ruiz", server: "cloud.example.com", needsAttention: false)
        private static let team = StatusContent.Account(id: UUID(), name: "Team", server: "files.example.org", needsAttention: true)

        private static func content(
            _ state: SyncState, detail: String? = nil, accounts: [StatusContent.Account] = [ana]
        ) -> StatusContent {
            let progress = state == .syncing
                ? TransferProgress(completedBytes: 39_000_000, totalBytes: 121_000_000, fileCount: 2) : nil
            var context = StatusText.Context()
            context.server = "cloud.example.com"
            context.itemsWaitingForSpace = 1
            context.isEverythingElseSynced = true
            context.databaseText = DatabaseProblem(kind: .missing).text(account: ana.name)
            return StatusContent(
                accounts: state == .noAccount ? [] : accounts, state: state,
                detail: detail ?? StatusText.detail(state, progress: progress, context: context), progress: progress
            )
        }

        private static var rows: [ActivityRow] {
            let date = Date(timeIntervalSinceReferenceDate: 0)
            var account = AccountActivity(id: ana.id, name: ana.name)
            func question(_ id: String, _ name: String, _ situation: Question.Situation) -> Question {
                Question(id: id, situation: situation, name: name, path: name, revision: 1, date: date)
            }
            account.questions = [
                question("1", "Budget.numbers", .changedOnBothSides(Question.Copy(
                    id: "c", name: "Budget (conflicted copy).numbers", path: "c", digest: ""
                ))),
                question("2", "Plan.pdf", .folderDeletedThere),
                question("3", "Contract.pdf", .notPermitted),
            ]
            account.problems = [SyncProblem(path: "Site.mov", name: "Site.mov", reason: "There is not enough storage on the server.", isQuota: true, itemIdentifier: "4")]
            account.queue = [
                QueueItem(id: "4", name: "Site.mov", path: "Site.mov", state: .waiting(since: date), kind: .upload),
                QueueItem(
                    id: "5", name: "A drawing with a very long name, revision 14, final.zip", path: "a.zip", state: .inProgress,
                    transferred: TransferredBytes(completed: 34_000_000, total: 80_000_000)
                ),
                QueueItem(id: "6", name: "Minutes.txt", path: "Minutes.txt", state: .waiting(since: date)),
            ]
            account.onlyHere = [OnlyHere(id: "7", name: "Notes.txt", path: "Notes.txt", revision: 1, date: date)]
            account.excluded = [SyncProblem(path: "Old.app", name: "Old.app", reason: "Packages are not synced.")]
            account.recent = [
                RecentTransfer(id: "8", kind: .uploaded, name: "Report.pdf", path: "Report.pdf", date: .now.addingTimeInterval(-120)),
                RecentTransfer(id: "9", kind: .deleted, name: "Draft.txt", path: nil, date: .now.addingTimeInterval(-3600)),
            ]
            let preserved = PreservedFiles(
                accountName: "Former account", server: "old.example.com",
                location: URL(filePath: "/Users/ana/Library/CloudStorage/Former (12-31-26)")
            )
            return ActivityRow.rows(of: [account], preserved: [preserved])
        }

        private static var lowerRows: [ActivityRow] {
            let date = Date(timeIntervalSinceReferenceDate: 0)
            var account = AccountActivity(id: ana.id, name: ana.name)
            account.queue = [
                QueueItem(id: "1", name: "A drawing with a very long name, revision 14, final.zip", path: "a.zip", state: .inProgress),
                QueueItem(id: "2", name: "Site.mov", path: "Site.mov", state: .waiting(since: date), kind: .upload),
                QueueItem(id: "3", name: "Minutes.txt", path: "Minutes.txt", state: .waiting(since: date)),
            ]
            account.onlyHere = [OnlyHere(id: "4", name: "Notes.txt", path: "Notes.txt", revision: 1, date: date)]
            account.excluded = [SyncProblem(path: "Old.app", name: "Old.app", reason: "Packages are not synced.")]
            return ActivityRow.rows(of: [account])
        }

        private static let databaseKinds: [(String, DatabaseProblem.Kind)] = [
            ("damaged", .damaged(.init(items: 2, exclusions: 1, uploads: nil, failures: 3))), ("newer", .newerVersion),
            ("missing", .missing), ("cannot-open", .cannotOpen(reason: "There is not enough free space.")),
        ]

        private static func databaseRows(_ change: (inout AccountActivity) -> Void) -> [ActivityRow] {
            var account = AccountActivity(id: ana.id, name: ana.name)
            change(&account)
            return ActivityRow.rows(of: [account])
        }

        private static var views: [(String, AnyView)] {
            let states: [(String, SyncState)] = [
                ("no-account", .noAccount), ("folder-off", .folderOff), ("folder-missing", .folderMissing), ("sign-in", .signInRequired),
                ("storage-full", .storageFull), ("not-synced-1", .notSynced(1)), ("not-synced-2", .notSynced(2)),
                ("not-synced", .notSynced(nil)), ("offline", .offline), ("server-unavailable", .serverUnavailable),
                ("server-throttling", .serverThrottling), ("paused", .paused),
                ("waiting-for-macos", .waitingForMacOS), ("connecting", .connecting), ("syncing", .syncing), ("only-here", .onlyOnThisMac(2)),
                ("up-to-date", .upToDate), ("database", .databaseProblem), ("needs-attention", .needsAttention),
            ]
            var views = states.map { name, state in ("panel-\(name)", panel(content(state))) }
            for (name, kind) in databaseKinds {
                // The header has to say the same as the row.
                let stopped = content(.databaseProblem, detail: DatabaseProblem(kind: kind).text(account: ana.name))
                let rows = databaseRows { $0.databaseProblem = DatabaseProblem(kind: kind) }
                views.append(("panel-activity-database-\(name)", panel(stopped, rows: rows, showsActivity: true)))
                views.append(("window-database-\(name)", window(stopped, rows: rows)))
            }
            let repairing = databaseRows { $0.databaseProblem = DatabaseProblem(kind: .damaged(.init(items: 2))) }
            views.append(("panel-database-repairing", panel(content(.databaseProblem, detail: "Repairing…"))))
            views.append(("panel-activity-database-repairing", AnyView(StatusPanel(
                content: content(.databaseProblem, detail: "Repairing…"), actions: PanelActions(), showsActivity: true
            ) {
                SyncActivityList(
                    rows: repairing, state: .databaseProblem, busy: Set(repairing.map(\.id)),
                    messages: Dictionary(uniqueKeysWithValues: repairing.map { ($0.id, "Repairing…") })
                )
            })))
            let losses = databaseRows {
                $0.databaseLosses = .init(items: 2, uploads: nil, failures: 1)
                $0.isPasswordUnsaved = true
            }
            views.append(("panel-activity-losses", panel(content(.needsAttention), rows: losses, showsActivity: true)))
            views.append(("window-losses", window(content(.needsAttention), rows: losses)))
            // The sections below the fold of the full list.
            views.append(("window-activity-lower", window(content(.syncing), rows: lowerRows)))
            let halves: [(String, [ActivityRow.Section])] = [
                ("panel-activity-queue", [.inProgress, .waiting]),
                ("panel-activity-local", [.onlyOnThisMac, .staysOnThisMac]),
            ]
            for (name, sections) in halves {
                let part = lowerRows.filter { sections.contains($0.section) }
                views.append((name, panel(content(.syncing), rows: part, showsActivity: true)))
            }
            views.append(("panel-two-accounts", panel(content(.notSynced(2), accounts: [ana, team]))))
            let syncing = content(.syncing)
            views += [
                ("panel-activity", panel(syncing, rows: rows, showsActivity: true)),
                ("panel-activity-empty", panel(content(.upToDate), showsActivity: true)),
                ("window-activity", window(syncing, rows: rows)),
                ("window-activity-empty", window(content(.upToDate), rows: [])),
                ("add-account", addAccount(.server, address: "")),
                ("add-account-error", addAccount(.server, message: "The server could not be reached. Check the address and your connection.")),
                ("add-account-sign-in-again", addAccount(.server, isServerFixed: true)),
                ("add-account-browser", addAccount(.browser)),
                ("add-account-folder", addAccount(.turnOnFolder)),
                ("add-account-finished", addAccount(.finished)),
                ("settings-one-account", settings(AccountsContent(accounts: [anaSettings()]))),
                ("settings-two-accounts", settings(AccountsContent(accounts: [anaSettings(), teamSettings]))),
                ("settings-no-account", settings(AccountsContent())),
                ("settings-sign-in", settings(AccountsContent(accounts: [anaSettings(.signInRequired)]))),
                ("settings-folder-off", settings(AccountsContent(accounts: [anaSettings(.folderOff)]))),
                ("settings-folder-missing", settings(AccountsContent(accounts: [anaSettings(.folderMissing)]))),
                ("settings-database", settings(AccountsContent(accounts: [anaSettings(.databaseProblem)]))),
                ("settings-removing", settings(AccountsContent(accounts: [anaSettings()], removing: ana.id))),
                ("removal-result", AnyView(RemovalResultView(results: [
                    AccountRemoval.Result(
                        prompt: .preserved(in: URL(filePath: "/Users/ana/Library/CloudStorage/Former (12-31-26)")),
                        location: URL(filePath: "/Users/ana/Library/CloudStorage/Former (12-31-26)"),
                        account: "Former account — old.example.com"
                    ),
                    AccountRemoval.Result(
                        prompt: .failed("The account was not removed, because macOS did not say where its folder is. Try again later.", isRemoved: false, preserved: nil),
                        location: nil, account: "Ana Ruiz — cloud.example.com"
                    ),
                ]))),
                ("report", report()),
                ("report-problem", report(subject: "Plan.pdf", problem: "The report could not be saved: The disk is full.")),
                ("settings-unavailable", settings(AccountsContent(
                    problem: "The list of accounts could not be read. No folder was changed."
                ))),
            ]
            return views
        }

        private static func report(subject: String? = nil, problem: String? = nil) -> AnyView {
            AnyView(ReportView(text: .constant(""), includesNames: .constant(false), subject: subject, problem: problem))
        }

        private static func panel(_ content: StatusContent, rows: [ActivityRow] = [], showsActivity: Bool = false) -> AnyView {
            AnyView(StatusPanel(content: content, actions: PanelActions(), showsActivity: showsActivity) {
                SyncActivityList(rows: rows, state: content.state, hasAccount: content.state != .noAccount)
            })
        }

        private static func window(_ content: StatusContent, rows: [ActivityRow]) -> AnyView {
            AnyView(SyncStatusView(content: content) {
                SyncActivityList(rows: rows, state: content.state, hasAccount: content.state != .noAccount)
            }
                .frame(width: 520, height: 600))
        }

        private static func anaSettings(_ state: SyncState = .upToDate) -> AccountsContent.Account {
            AccountsContent.Account(
                id: ana.id, name: ana.name, server: ana.server, state: state,
                needsAttention: StatusText.tint(state) == .yellow
            )
        }

        private static var teamSettings: AccountsContent.Account {
            AccountsContent.Account(
                id: team.id, name: team.name, server: team.server, state: .notSynced(2),
                detail: "Other files are up to date", needsAttention: true
            )
        }

        private static func settings(_ content: AccountsContent) -> AnyView {
            AnyView(AccountsSettings(content: content, selection: .constant(nil)))
        }

        private static func addAccount(
            _ step: AddAccountView.Step, address: String = "cloud.example.com", message: String? = nil,
            isServerFixed: Bool = false
        ) -> AnyView {
            AnyView(AddAccountView(
                step: step, address: .constant(address), message: message, isServerFixed: isServerFixed,
                opensAtLogin: .constant(true), showsMenuBar: .constant(true)
            ))
        }
    }
#endif
