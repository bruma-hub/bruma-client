//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudKit
import os
import TestInterface
import Testing

/// Reports what the test says it has sent, and more of it by the time it is canceled.
private final class SendingTask: URLSessionTask, @unchecked Sendable {
    private let sent = OSAllocatedUnfairLock<Int64>(initialState: 0)
    private let sentWhenCancelled: Int64

    init(sentWhenCancelled: Int64) {
        self.sentWhenCancelled = sentWhenCancelled
        super.init()
    }

    override var countOfBytesSent: Int64 { sent.withLock { $0 } }
    override func cancel() { sent.withLock { $0 = sentWhenCancelled } }
}

struct ServerAccessTests {
    /// The count was low when the transfer was stopped. The server can have all of it all the same.
    @Test(arguments: [false, true])
    func whatLeftBeforeTheTransferEndedIsNotSaidToBeStopped(isAllSent: Bool) async throws {
        let size = 3 * 1024 * 1024
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(count: size).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let account = DatabaseTestSuites.account
        let remote = MockRemoteInterface(account: account)
        remote.uploadTask = SendingTask(sentWhenCancelled: isAllSent ? Int64(size) : 0)
        remote.uploadError = NKError(error: URLError(.cancelled))
        let server = ServerAccess(remote)
        remote.uploadHandler = { server.close() }

        let result = await server.upload(
            remotePath: account.davFilesUrl + "/file", localPath: file.path, creationDate: nil, modificationDate: nil, account: account, options: .init(),
            requestHandler: { _ in }, taskHandler: { _ in }, progressHandler: { _ in }
        )

        #expect(server.evidence.hasUnansweredWrite == isAllSent)
        #expect(server.evidence.stoppedSending != isAllSent)
        #expect(result.remoteError.isAmbiguousCreateResponse == isAllSent)
    }
}
