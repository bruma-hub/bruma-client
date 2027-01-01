// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import OSLog

/// The app's own messages. The system gives a process only those since it started.
enum AppLog {
    private static let newest = 2000

    @concurrent static func entries() async -> [AppLogEntry]? {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let predicate = NSPredicate(format: "subsystem == %@", Bundle.main.bundleIdentifier ?? "")
            var messages: [OSLogEntryLog] = []
            for entry in try store.getEntries(matching: predicate) {
                try Task.checkCancellation()
                if let message = entry as? OSLogEntryLog { messages.append(message) }
            }
            return messages.suffix(newest).map { message in
                AppLogEntry(
                    date: message.date, level: name(of: message.level), category: message.category,
                    format: message.formatString, message: message.composedMessage
                )
            }
        } catch {
            return nil
        }
    }

    private static func name(of level: OSLogEntryLog.Level) -> String {
        switch level {
            case .debug: "debug"
            case .info: "info"
            case .notice: "notice"
            case .error: "error"
            case .fault: "fault"
            case .undefined: "default"
            @unknown default: "default"
        }
    }
}
