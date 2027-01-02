//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit
import os

///
/// The servers which answered that there were too many requests, and until when none of them is asked again.
///
final class RateLimit: Sendable {
    static let shared = RateLimit()

    /// For a server which does not say how long.
    static let defaultWait: TimeInterval = 60
    static let longestWait: TimeInterval = 600

    private struct Pause {
        var end: Date
        var isStatedByServer: Bool
    }

    private let pauses = OSAllocatedUnfairLock(initialState: [String: Pause]())
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func isWaiting(for server: String) -> Bool {
        let key = Self.key(server)
        let now = now()
        return pauses.withLock { $0[key].map { Self.isRunning($0, at: now) } ?? false }
    }

    /// The server answered with the status 429. Its own time replaces the default, whichever is noted first.
    func note(_ server: String, retryAfter header: String?) {
        let key = Self.key(server)
        let now = now()
        let stated = Self.wait(retryAfter: header, now: now)
        pauses.withLock { pauses in
            let current = pauses[key].flatMap { Self.isRunning($0, at: now) ? $0 : nil }
            if let stated {
                let end = now.addingTimeInterval(stated)
                pauses[key] = Pause(end: current?.isStatedByServer == true ? max(end, current?.end ?? end) : end, isStatedByServer: true)
            } else if current == nil {
                pauses[key] = Pause(end: now.addingTimeInterval(Self.defaultWait), isStatedByServer: false)
            }
        }
    }

    // No wait is longer than this, so one that seems to be was noted before the clock was set back.
    private static func isRunning(_ pause: Pause, at now: Date) -> Bool {
        pause.end > now && pause.end.timeIntervalSince(now) <= longestWait
    }

    /// The value of a `Retry-After` header, which is a number of seconds or an HTTP date. Nil if it names no time to come.
    static func wait(retryAfter header: String?, now: Date) -> TimeInterval? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        let seconds: TimeInterval
        if value.allSatisfy(\.isNumber), let number = TimeInterval(value) {
            seconds = number
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            guard let date = formatter.date(from: value) else { return nil }
            seconds = date.timeIntervalSince(now)
        }
        // A date already past can come from a Mac whose clock is ahead.
        return seconds > 0 ? min(seconds, longestWait) : nil
    }

    private static func key(_ server: String) -> String {
        guard let url = URL(string: server), let host = url.host else { return server }
        return url.port.map { "\(host):\($0)" } ?? host
    }
}

extension NKError {
    /// The answer to a request which is not sent while the server limits them.
    static var rateLimited: NKError { NKError(statusCode: 429, fallbackDescription: "Too Many Requests") }
}
