// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ClientCore
import OSLog
@preconcurrency import UserNotifications

enum AnnounceResult {
    /// Nothing is left to do, also when the person refuses notifications.
    case told
    /// macOS did not take it; to be tried again soon.
    case failed
    /// The question about notifications is open; to be found again by a later search.
    case unanswered
}

/// What notifications of new shares need from macOS; replaced in tests.
@MainActor protocol ShareNotifying: AnyObject, Sendable {
    /// Asks only if the person was never asked.
    func requestPermission() async
    func announce(_ notice: ShareNotice) async -> AnnounceResult
    /// Never asks for the permission: that is asked when an account is added, or for a first share.
    func notify(_ attention: Attention) async -> AnnounceResult
    /// Removes the account's notifications.
    func withdraw(account: UUID) async
    /// The folder's URL is security-scoped.
    func reveal(itemAt path: String, in folder: URL)
    /// By a notification: an alert would wait for somebody to close it.
    func sayNotThereYet(name: String, account: UUID, browser: URL?) async
}

// What a notification carries for "Show". macOS keeps it with the notification, and removes it with it.
private enum ShareKey {
    static let account = "account"
    static let path = "path"
    static let file = "file"
    static let browser = "browser"
}

private let shareCategory = "share"
private let missingCategory = "missing"
private let waitingCategory = "waiting"
private let signInCategory = "signIn"

enum NotificationPermission { case notDetermined, allowed, refused }

/// The part of macOS that decides whether a notification is shown; replaced in tests.
@MainActor protocol NotificationSystem: AnyObject, Sendable {
    func permission() async -> NotificationPermission
    /// Returns when the person has answered, or macOS gave up on an answer.
    func requestPermission() async throws
    func deliver(_ notice: ShareNotice) async throws
    func deliver(_ attention: Attention) async throws
}

@MainActor final class UserNotificationSystem: NotificationSystem {
    func permission() async -> NotificationPermission {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
            case .notDetermined: .notDetermined
            case .denied: .refused
            default: .allowed
        }
    }

    func requestPermission() async throws {
        _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func deliver(_ notice: ShareNotice) async throws {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body ?? ""
        content.sound = .default
        if notice.browser != nil {
            content.categoryIdentifier = missingCategory
        } else if !notice.shareIDs.isEmpty {
            content.categoryIdentifier = shareCategory
        }
        var info = [ShareKey.account: notice.target.account.uuidString, ShareKey.file: notice.target.fileID]
        info[ShareKey.path] = notice.target.path
        info[ShareKey.browser] = notice.browser?.absoluteString
        content.userInfo = info
        try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil))
    }

    func deliver(_ attention: Attention) async throws {
        let content = UNMutableNotificationContent()
        content.title = attention.title
        content.body = attention.body ?? ""
        content.sound = .default
        switch attention.action {
            case .show: content.categoryIdentifier = waitingCategory
            case .signIn: content.categoryIdentifier = signInCategory
            case .none: break
        }
        content.userInfo = attention.account.map { [ShareKey.account: $0.uuidString] } ?? [:]
        try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: attention.identifier, content: content, trigger: nil))
    }
}

@MainActor final class SystemShareNotifier: ShareNotifying {
    private let system: any NotificationSystem
    // Saved, so that a question left open is not put again after a restart.
    private let hasAsked: () -> Bool
    private let saveHasAsked: (Bool) -> Void
    private var question: Task<Void, Never>?
    private var center: UNUserNotificationCenter { .current() }
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "ShareNotifier")

    init(system: any NotificationSystem, hasAsked: @escaping () -> Bool, saveHasAsked: @escaping (Bool) -> Void) {
        self.system = system
        self.hasAsked = hasAsked
        self.saveHasAsked = saveHasAsked
    }

    convenience init() {
        let key = "askedForNotifications"
        self.init(
            system: UserNotificationSystem(), hasAsked: { UserDefaults.standard.bool(forKey: key) },
            saveHasAsked: { UserDefaults.standard.set($0, forKey: key) }
        )
    }

    func requestPermission() async {
        if await system.permission() == .notDetermined { await askOnce() }
    }

    func announce(_ notice: ShareNotice) async -> AnnounceResult {
        // Still unasked where an account was added without the question.
        await requestPermission()
        switch await system.permission() {
            case .refused: return .told
            case .notDetermined: return .unanswered
            case .allowed: break
        }
        do {
            try await system.deliver(notice)
            return .told
        } catch {
            log(error)
            return .failed
        }
    }

    func notify(_ attention: Attention) async -> AnnounceResult {
        switch await system.permission() {
            // Not taken as said: what still waits is said once notifications are allowed.
            case .refused, .notDetermined: return .unanswered
            case .allowed: break
        }
        do {
            try await system.deliver(attention)
            return .told
        } catch {
            log(error)
            return .failed
        }
    }

    private func askOnce() async {
        if let question { return await question.value }
        guard !hasAsked() else { return }
        saveHasAsked(true)
        let asking = Task {
            do {
                try await system.requestPermission()
            } catch {
                log(error)
                // Nobody was asked.
                if await system.permission() == .notDetermined { saveHasAsked(false) }
            }
        }
        question = asking
        await asking.value
        question = nil
    }

    func withdraw(account: UUID) async {
        let prefix = ShareNotice.identifierPrefix(of: account)
        let delivered = await center.deliveredNotifications().map(\.request.identifier)
        let waiting = await center.pendingNotificationRequests().map(\.identifier)
        center.removeDeliveredNotifications(withIdentifiers: delivered.filter { $0.hasPrefix(prefix) })
        center.removePendingNotificationRequests(withIdentifiers: waiting.filter { $0.hasPrefix(prefix) })
    }

    func reveal(itemAt path: String, in folder: URL) {
        let isAccessing = folder.startAccessingSecurityScopedResource()
        defer { if isAccessing { folder.stopAccessingSecurityScopedResource() } }
        NSWorkspace.shared.activateFileViewerSelecting([folder.appending(path: path)])
    }

    func sayNotThereYet(name: String, account: UUID, browser: URL?) async {
        do {
            try await system.deliver(ShareNotice(notInFinder: name, account: account, browser: browser))
        } catch {
            log(error)
        }
    }

    // Only the code: a description of macOS can repeat what the notification says.
    private func log(_ error: any Error) {
        logger.error("macOS did not take a notification: \(error.logCode, privacy: .public)")
    }
}

/// Passes on a click on a notification, or on its "Show".
final class ShareResponses: NSObject, UNUserNotificationCenterDelegate, Sendable {
    private let show: @MainActor @Sendable (ShareTarget) async -> Void
    private let showWaiting: @MainActor @Sendable () -> Void
    private let signIn: @MainActor @Sendable (UUID) -> Void

    @MainActor init(
        show: @escaping @MainActor @Sendable (ShareTarget) async -> Void, showWaiting: @escaping @MainActor @Sendable () -> Void,
        signIn: @escaping @MainActor @Sendable (UUID) -> Void
    ) {
        self.show = show
        self.showWaiting = showWaiting
        self.signIn = signIn
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let showing = UNNotificationAction(identifier: "show", title: "Show", options: [.foreground])
        let open = UNNotificationAction(identifier: "open", title: "Open in Browser", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: shareCategory, actions: [showing], intentIdentifiers: []),
            UNNotificationCategory(identifier: missingCategory, actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: waitingCategory, actions: [showing], intentIdentifiers: []),
            UNNotificationCategory(
                identifier: signInCategory, actions: [UNNotificationAction(identifier: "signIn", title: "Sign In", options: [.foreground])],
                intentIdentifiers: []
            ),
        ])
    }

    // Shown also while a window of the app is in front.
    func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent _: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let info = content.userInfo
        if response.actionIdentifier == UNNotificationDismissActionIdentifier {
            // Nothing was asked for.
        } else if content.categoryIdentifier == waitingCategory {
            Task { [showWaiting] in await showWaiting() }
        } else if content.categoryIdentifier == signInCategory {
            if let account = (info[ShareKey.account] as? String).flatMap(UUID.init) {
                Task { [signIn] in await signIn(account) }
            }
        } else if content.categoryIdentifier == missingCategory {
            if let browser = (info[ShareKey.browser] as? String).flatMap(URL.init(string:)) {
                Task { @MainActor in _ = NSWorkspace.shared.open(browser) }
            }
        } else if content.categoryIdentifier == shareCategory,
                  let account = (info[ShareKey.account] as? String).flatMap(UUID.init) {
            let target = ShareTarget(account: account, path: info[ShareKey.path] as? String, fileID: info[ShareKey.file] as? String ?? "")
            Task { [show] in await show(target) }
        }
        completionHandler()
    }
}
