//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import OSLog
import Testing

///
/// The extension configures NextcloudKit's logger once per process, also when instances are created concurrently.
///
@Suite("Extension logging")
struct FileProviderExtensionLoggingTests {
    @Test func extensionsCreatedConcurrentlyShareOneLoggingConfiguration() async {
        let logFileURLs = await withTaskGroup(of: URL?.self) { group in
            for index in 0 ..< 16 {
                group.addTask {
                    let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("logging-\(index)"), displayName: "Logging \(index)")
                    _ = FileProviderExtension(domain: domain)
                    return NKLogFileManager.shared.currentLogFileURL()
                }
            }
            var urls: [URL?] = []
            for await url in group {
                urls.append(url)
            }
            return urls
        }

        #expect(logFileURLs.count == 16)
        #expect(Set(logFileURLs.map { $0?.path ?? "" }).count == 1, "Every instance logs through the one configuration.")
        #if DEBUG
            #expect(NKLogFileManager.shared.logLevel == .normal)
        #else
            #expect(NKLogFileManager.shared.logLevel == .disabled)
        #endif
    }

    /// The entries of this process that match, once there are enough of them.
    /// Reading the system log blocks its thread for seconds, so it must not be one every test runs on.
    private func readSystemLog(since start: Date) async throws -> [OSLogEntryLog] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result {
                    let store = try OSLogStore(scope: .currentProcessIdentifier)
                    return try store.getEntries(at: store.position(date: start)).compactMap { $0 as? OSLogEntryLog }
                })
            }
        }
    }

    private func systemLogEntries(
        since start: Date, atLeast count: Int, where matches: @escaping @Sendable (OSLogEntryLog) -> Bool
    ) async throws -> [OSLogEntryLog] {
        let deadline = ContinuousClock.now + asyncTestTimeout
        while ContinuousClock.now < deadline {
            let entries = try await readSystemLog(since: start).filter(matches)
            if entries.count >= count {
                return entries
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return []
    }

    // A process reads its own private values in clear, so these tests check how each value is marked.

    @Test(.timeLimit(.minutes(10))) func namesAndAddressesArePrivateInTheSystemLog() async throws {
        let category = "Privacy \(UUID().uuidString)"
        let logger = FileProviderLogger(category: category, log: FileProviderLogMock())
        let address = try #require(URL(string: "https://cloud.example/secret-detail.txt"))
        let start = Date()

        logger.error("Could not read secret-message.txt.")
        logger.error("Could not read secret-message.txt.", [.url: address])

        let entries = try await systemLogEntries(since: start, atLeast: 2) { $0.category == category }
        let secrets = entries.flatMap(\.components).filter { $0.argumentStringValue?.contains("secret") == true }
        #expect(secrets.count == 3)
        #expect(secrets.allSatisfy { $0.placeholder.contains("private") }, "\(secrets.map(\.placeholder))")
    }

    @Test(.timeLimit(.minutes(10))) func theSystemLogNamesTheSourceFileWithoutItsDirectory() async throws {
        let category = "Source \(UUID().uuidString)"
        let logger = FileProviderLogger(category: category, log: FileProviderLogMock())
        let start = Date()

        logger.info("One")
        logger.error("Two")
        logger.fault("Three")

        let entries = try await systemLogEntries(since: start, atLeast: 3) { $0.category == category }
        #expect(entries.count == 3)
        #expect(entries.allSatisfy { $0.composedMessage.contains("FileProviderExtensionLoggingTests.swift") })
        #expect(entries.allSatisfy { !$0.composedMessage.contains(#filePath) })
    }

    @Test(.timeLimit(.minutes(10))) func thePathOfAnUnwritableLogFileIsPrivateInTheSystemLog() async throws {
        let name = "secret-\(UUID().uuidString)"
        let notADirectory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try Data().write(to: notADirectory)
        defer { try? FileManager.default.removeItem(at: notADirectory) }
        let log = FileProviderLog(fileProviderDomainIdentifier: .init("privacy"), logsDirectory: notADirectory)
        let start = Date()

        await log.write(category: "Test", level: .error, message: "Message", details: [:], file: #fileID, function: #function, line: #line)

        let entries = try await systemLogEntries(since: start, atLeast: 1) { $0.composedMessage.contains(name) }
        let secrets = entries.flatMap(\.components).filter { $0.argumentStringValue?.contains(name) == true }
        #expect(!secrets.isEmpty)
        #expect(secrets.allSatisfy { $0.placeholder.contains("private") }, "\(secrets.map(\.placeholder))")
    }
}
