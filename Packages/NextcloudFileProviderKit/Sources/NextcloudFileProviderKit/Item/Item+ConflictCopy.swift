//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

/// Keeping both versions of a file which was edited here and on the server.
extension Item {
    ///
    /// Whether an edit was refused because the server has another version than `baseVersion`, and macOS leaves the conflict to the extension.
    ///
    /// Only a listing after the refusal tells, because a moved file or a lost lock also refuses an edit.
    ///
    func hasConflict(withEditOf baseVersion: Data, options: NSFileProviderModifyItemOptions) -> Bool {
        guard metadata.holdsServerVersionOfRefusedEdit, !metadata.isAtHoldingPath, !Self.usesNativeConflictHandling(options) else { return false }
        // Without a recorded conflict, such an edit is based on whatever the server has.
        let isFirstSync = baseVersion == NSFileProviderItemVersion.beforeFirstSyncComponent && metadata.uploadRecovery == nil
        return !isFirstSync && !metadata.isServerVersion(baseVersion)
    }

    ///
    /// Upload the edit as a new file next to the server's version, which keeps the name.
    ///
    /// What the server has at the names of the copies says whether the edit is already there. So nothing has to be remembered between attempts, and a repeated edit makes no second copy.
    ///
    /// - Returns: The item in the server's version, which macOS must download, or the error of an edit which is not on the server yet. An edit in the Trash whose file is gone is answered by ``answerDiscardedEdit(of:contents:in:)``.
    ///
    func keepEditAsConflictCopy(
        contents: URL?,
        itemTarget: NSFileProviderItem,
        domain: NSFileProviderDomain?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?,
        locateItem: (@Sendable (NSFileProviderItemIdentifier) async throws -> URL)? = nil
    ) async -> (Item?, Error?) {
        guard let contents else { return (nil, ErrorPolicy.error(for: .missingContents)) }
        let ocId = itemIdentifier.rawValue
        guard dbManager.transfers.beginItemModification(ocId: ocId) else { return (nil, ErrorPolicy.error(for: .changedMeanwhile)) }
        defer { dbManager.transfers.endItemModification(ocId: ocId) }

        let context = ModificationContext(
            ignoredFiles: nil, domain: domain, forcedChunkSize: nil, progress: progress, dbManager: dbManager, appProxy: appProxy,
            locateItem: locateItem, requestContents: nil, requestItem: nil, exclusionMarkerWriter: nil
        )
        if let answer = await answerDiscardedEdit(of: itemTarget, contents: contents, in: context) { return answer }

        var keepsOtherContents = false
        do {
            let digest = try Self.editDigest(of: contents, progress: progress)
            if try await serverHasEdit(contents, digest: digest, progress: progress, dbManager: dbManager) {
                try storing { try dbManager.recordUpload(into: ocId) { digest } }
            } else {
                try await requireOnServer(for: itemTarget, in: context)
                try await uploadConflictCopyIfNeeded(of: contents, itemTarget: itemTarget, domain: domain, progress: progress, dbManager: dbManager, appProxy: appProxy)
                keepsOtherContents = true
            }
        } catch {
            logger.error("Could not keep an edit as a conflict copy.", [.item: itemIdentifier, .name: filename, .error: error])
            return (nil, error)
        }

        guard let current = dbManager.uploads.acceptServerVersionOfRefusedEdit(ocId: ocId, awaitsContents: keepsOtherContents) else {
            return (nil, ErrorPolicy.error(for: .changedMeanwhile))
        }
        // macOS learns about the copy from the working set.
        signalUploadReconciliation(for: domain)
        return (copy(with: current), nil)
    }

    ///
    /// Unless a copy on the server already has the contents. The question about the copy is stored before this returns.
    ///
    /// - Returns: The copy with the edit.
    ///
    @discardableResult func uploadConflictCopyIfNeeded(
        of contents: URL,
        itemTarget: NSFileProviderItem,
        domain: NSFileProviderDomain?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?,
        situation: QuestionSituation = .changedOnBothSides
    ) async throws -> SendableItemMetadata {
        let digest = try Self.editDigest(of: contents, progress: progress)
        if let copy = try await earlierConflictCopy(of: contents, digest: digest, progress: progress, dbManager: dbManager) { return copy }
        return try await uploadConflictCopy(of: contents, digest: digest, itemTarget: itemTarget, domain: domain, progress: progress, dbManager: dbManager, appProxy: appProxy, situation: situation)
    }

    private func uploadConflictCopy(
        of contents: URL,
        digest: String,
        itemTarget: NSFileProviderItem,
        domain: NSFileProviderDomain?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?,
        situation: QuestionSituation
    ) async throws -> SendableItemMetadata {
        let folder = dbManager.directoryMetadata(ocId: parentItemIdentifier.rawValue)
        var takenNames: Set<String> = []
        while true {
            guard !progress.isCancelled, !Task.isCancelled else { throw CocoaError(.userCancelled) }
            let name = ConflictCopyName.make(metadata.fileName, reserving: takenNames)
            let remotePath = metadata.serverUrl + "/" + name

            switch await remoteInterface.uploadDestination(at: remotePath, account: account, sourceMetadata: folder, taskHandler: { _ in }) {
                case let .failure(error):
                    throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
                case let .success(existing?):
                    guard let listed = CreateUploadChecksum.listed(metadata: existing.metadata, responseBody: existing.responseBody) else {
                        throw ErrorPolicy.error(for: .unexpectedReply)
                    }
                    // The server does not list a checksum for every file.
                    var hasEdit = listed.contains(digest: digest)
                    if !hasEdit {
                        hasEdit = try await copy(with: existing.metadata).isEdit(contents, digest: digest, listing: existing.responseBody, progress: progress, dbManager: dbManager)
                    }
                    if hasEdit {
                        try storing { try dbManager.askAboutConflict(of: metadata, keptAs: existing.metadata, digest: digest, situation: situation) }
                        return existing.metadata
                    }
                    takenNames.insert(ConflictCopyName.key(name))
                case .success(nil):
                    var template = metadata
                    template.apply(fileName: name)
                    template.creationDate = (itemTarget.creationDate as? Date) ?? metadata.creationDate
                    template.date = (itemTarget.contentModificationDate as? Date) ?? metadata.date
                    let (created, error) = await Self.createNewFile(
                        remotePath: remotePath,
                        localPath: contents.path,
                        itemTemplate: copy(with: template),
                        parentItemRemotePath: metadata.serverUrl,
                        sourceMetadata: folder,
                        parentKeepDownloaded: dbManager.inheritedKeepDownloaded(for: metadata),
                        domain: domain,
                        account: account,
                        remoteInterface: remoteInterface,
                        forcedChunkSize: nil,
                        progress: progress,
                        dbManager: dbManager,
                        appProxy: appProxy,
                        conflict: (metadata, digest, situation),
                        log: logger.log
                    )
                    guard let created, error == nil else {
                        // Somebody took the name meanwhile. Reported as such, macOS would rename the original.
                        let isNameTaken = (error as? NSFileProviderError)?.code == .filenameCollision
                        throw isNameTaken ? ErrorPolicy.error(for: .changedMeanwhile) : error ?? ErrorPolicy.error(for: .unexpectedReply)
                    }
                    // macOS did not create this item, so it has no contents for it.
                    dbManager.setMaterializationStates([(ocId: created.itemIdentifier.rawValue, downloaded: false, visitedDirectory: nil)])
                    logger.info("Kept an edit as a conflict copy.", [.item: itemIdentifier, .name: name])
                    return created.metadata
            }
        }
    }

    /// Whether an earlier attempt uploaded the edit, but macOS did not get that answer. The copy can have another name since.
    private func earlierConflictCopy(of contents: URL, digest: String, progress: Progress, dbManager: FilesDatabaseManager) async throws -> SendableItemMetadata? {
        let questions = try storing { try dbManager.versionQuestions(aboutCopiesOf: itemIdentifier.rawValue) }
        guard let (question, copy) = try await findEdit(contents, digest: digest, inCopiesOf: questions, progress: progress, dbManager: dbManager) else { return nil }
        // Both can have another version since, the item also because it changed before this edit replaced it.
        if question.version != metadata.etag || question.copyVersion != copy.etag || question.progress != QuestionProgress.asked.rawValue {
            let next = question.asked(again: metadata.etag, copy: (copy.etag, digest))
            guard try storing({ try dbManager.replace(question, with: next) }) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
        }
        return copy
    }

    /// Whether the server has the edit in this item now, as after an upload whose answer macOS did not get.
    private func serverHasEdit(_ contents: URL, digest: String, progress: Progress, dbManager: FilesDatabaseManager) async throws -> Bool {
        guard try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) == metadata.size else { return false }
        return try await isEdit(contents, digest: digest, listing: nil, progress: progress, dbManager: dbManager)
    }

    ///
    /// Whether the listed version of this item is the edit, and the server still has it.
    ///
    /// A version that may not be read counts as another one: a copy too many is better than an edit that is only on this Mac.
    ///
    func isEdit(_ contents: URL, digest: String, listing: Data?, progress: Progress, dbManager: FilesDatabaseManager) async throws -> Bool {
        guard !dbManager.comparedVersions.isOther(metadata, than: digest) else { return false }
        do {
            guard try await hasServerContents(contents, listing: listing, progress: progress) else {
                dbManager.comparedVersions.remember(metadata, isOtherThan: digest)
                return false
            }
            guard listing == nil else { return true }
            let comparison = VersionComparison(account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: logger.log)
            return try await comparison.serverVersion(of: itemIdentifier.rawValue)?.etag == metadata.etag
        } catch where QuestionSituation(ErrorPolicy.answer(with: error, to: SyncOperation(kind: .modify, item: itemIdentifier))) != nil {
            logger.error("Keeping an edit that cannot be compared with the server's version.", [.item: itemIdentifier, .error: error])
        }
        return false
    }

    private static func editDigest(of contents: URL, progress: Progress) throws -> String {
        try CreateUploadChecksum.digest(forFileAt: contents) {
            guard !progress.isCancelled, !Task.isCancelled else { throw CocoaError(.userCancelled) }
        }.digest.base64EncodedString()
    }

    /// macOS repeats the edit if the question about it cannot be read or stored.
    private func storing<Value>(_ work: () throws -> Value) throws -> Value {
        do {
            return try work()
        } catch {
            logger.error("Could not read or store the question about a conflict.", [.item: itemIdentifier, .error: error])
            throw ErrorPolicy.error(for: .database)
        }
    }

    func copy(with metadata: SendableItemMetadata) -> Item {
        Item(
            metadata: metadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteSupportsTrash,
            log: logger.log
        )
    }
}
