//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import os

/// The versions on the server that were downloaded and are not the edit they were compared with, so that a repeated edit does not download them again. Losing it with the process costs only downloads.
final class ComparedVersions: Sendable {
    private struct Comparison: Hashable {
        let ocId: String
        let etag: String
        let digest: String
    }

    private static let limit = 1000
    private let different = OSAllocatedUnfairLock(initialState: Set<Comparison>())

    func isOther(_ version: SendableItemMetadata, than digest: String) -> Bool {
        different.withLock { $0.contains(.init(ocId: version.ocId, etag: version.etag, digest: digest)) }
    }

    func remember(_ version: SendableItemMetadata, isOtherThan digest: String) {
        different.withLock {
            if $0.count >= Self.limit {
                $0 = []
            }
            $0.insert(.init(ocId: version.ocId, etag: version.etag, digest: digest))
        }
    }
}
