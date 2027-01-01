//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit

/// What the server has now of a file an earlier attempt put an edit in.
enum FileWithEdit {
    case current(SendableItemMetadata)
    /// Somebody saved other contents over it. At this path.
    case savedOver(path: String)
    /// The server confirmed that it does not have the file anymore.
    case missing
}

/// Every repeated edit asks here whether it is in a file of the server, and in which. A name, a row or a question only says where to look.
extension Item {
    ///
    /// - Parameter version: The version that was recorded with the edit, if one was. Another one can have the same contents, as after a lock.
    /// - Throws: When that stays unknown.
    ///
    func findEdit(
        _ contents: URL, digest: String, inFile identifier: String, recordedAs version: String?, progress: Progress, dbManager: FilesDatabaseManager
    ) async throws -> FileWithEdit {
        let comparison = VersionComparison(account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: logger.log)
        guard let (file, listedDigest, path) = try await comparison.serverFile(identifier) else { return .missing }
        let metadata = file.toItemMetadata()
        let hasEdit = if let listedDigest {
            listedDigest == digest
        } else if file.etag == version {
            true
        } else {
            // Contents that may not be read count as others, or the edit would be repeated without end.
            try await copy(with: metadata).isEdit(contents, digest: digest, listing: nil, progress: progress, dbManager: dbManager)
        }
        return hasEdit ? .current(metadata) : .savedOver(path: path)
    }

    /// The first copy that has the edit now. An edit can have several, because each one somebody saved over is followed by another.
    func findEdit(
        _ contents: URL, digest: String, inCopiesOf questions: [VersionQuestionRecord], progress: Progress, dbManager: FilesDatabaseManager
    ) async throws -> (question: VersionQuestionRecord, copy: SendableItemMetadata)? {
        for question in questions where question.copyDigest == digest {
            let file = try await findEdit(contents, digest: digest, inFile: question.copyIdentifier, recordedAs: question.copyVersion, progress: progress, dbManager: dbManager)
            if case let .current(copy) = file { return (question, copy) }
        }
        return nil
    }
}
