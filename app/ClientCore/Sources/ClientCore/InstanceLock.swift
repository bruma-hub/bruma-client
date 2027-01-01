// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Held by the one running copy of the app; the system releases it when the process ends, however it ends.
public final class InstanceLock: Sendable {
    private let descriptor: Int32

    /// Returns nil while another copy holds the lock.
    public init?(fileURL: URL) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(fileURL.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        // Last, so that a failed initializer has no deinit that closes the descriptor again.
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
}
