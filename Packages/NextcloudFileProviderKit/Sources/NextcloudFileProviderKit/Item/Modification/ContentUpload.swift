//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit
import os

extension Item {
    ///
    /// Upload an edit in place of the version it is based on. A pending conflict copy starts with a create-only write. A retry first verifies what an earlier attempt may have written.
    ///
    /// - Parameters:
    ///   - remotePath: Server path at which the edit should be applied.
    ///   - verifiedContents: Digest and size of the same edit if already read before a move.
    /// - Returns: The updated item when the upload is accepted, or an error when it fails or needs verification.
    ///
    func modifyContents(
        _ request: ModificationRequest,
        at remotePath: String,
        verifiedContents: UploadContents? = nil,
        in context: ModificationContext
    ) async -> (Item?, Error?) {
        do {
            var upload = try ContentUpload.start(for: self, to: remotePath, request: request, context: context)
            return try await (upload.run(verifiedContents: verifiedContents), nil)
        } catch {
            logger.error("Could not modify contents.", [.item: self, .error: error])
            return (nil, error)
        }
    }
}

/// One attempt to upload an edit. What it throws is the answer to macOS.
struct ContentUpload {
    /// The version of the edit which the server has, and what is known about it.
    private struct AcceptedVersion {
        let etag: String
        let size: Int64?
        let date: Date?
        let ocId: String?
        /// Whether an earlier attempt sent it, and this one only found it.
        let isFromEarlierAttempt: Bool
    }

    let item: Item
    let request: ModificationRequest
    let context: ModificationContext
    let contents: URL
    let remotePath: String
    let isConflictCopy: Bool

    /// The row as this attempt recorded it. A result is only recorded while the row still has the same session.
    var attempt: SendableItemMetadata
    /// Digest and size of the edit. Unknown for a conflict copy that was never sent.
    private(set) var local: Item.UploadContents?
    /// The lock token of this Mac, or that nothing may be replaced.
    private var headers: [String: String]
    /// The version the edit may replace.
    private(set) var ifMatch: String?
    /// The file of an accepted conflict copy.
    private var copyOcId: String?

    private let requiresSourceVerification: Bool
    private let hasUnknownBase: Bool
    private let editsUnfetchedContents: Bool
    private let editsStoredVersion: Bool
    let usesLockToken: Bool

    var dbManager: FilesDatabaseManager { context.dbManager }
    var ocId: String { item.itemIdentifier.rawValue }
    var retryError: CocoaError { Item.uploadVerificationRetryError(progress: context.progress) }
    var registerTask: @Sendable (URLSessionTask) -> Void { item.taskRegistration(with: context.domain) }

    // MARK: - Steps

    private init(
        _ attempt: SendableItemMetadata, of item: Item, contents: URL, to remotePath: String, requiresSourceVerification: Bool, request: ModificationRequest, context: ModificationContext
    ) {
        self.attempt = attempt
        self.item = item
        self.contents = contents
        self.remotePath = remotePath
        self.requiresSourceVerification = requiresSourceVerification
        self.request = request
        self.context = context

        let baseVersion = request.baseVersion.contentVersion
        isConflictCopy = attempt.isPendingConflictCopy
        copyOcId = isConflictCopy ? attempt.uploadRecovery?.conflictCopyReceipt?.ocId : nil

        hasUnknownBase = baseVersion == NSFileProviderItemVersion.beforeFirstSyncComponent
        let fallbackVersion = request.stored.fileProviderContentVersion ?? request.stored.etag
        let base = baseVersion.isEmpty ? Data(fallbackVersion.utf8) : baseVersion
        // The row can have a newer ETag for the contents macOS has, as after somebody locked the file or released the lock.
        editsUnfetchedContents = !isConflictCopy
            && (SendableItemMetadata.isUnfetchedContentVersion(base) || hasUnknownBase && attempt.awaitsContents)
        editsStoredVersion = !editsUnfetchedContents && base == Data((attempt.fileProviderContentVersion ?? attempt.etag).utf8)

        if isConflictCopy {
            headers = ["If-None-Match": "*"]
            usesLockToken = false
            ifMatch = nil
        } else {
            headers = lockTokenCondition(attempt.lockToken, for: remotePath).map { ["If": $0] } ?? [:]
            usesLockToken = !headers.isEmpty
            ifMatch = hasUnknownBase ? nil : etagForConditionalWrite(editsStoredVersion ? attempt.etag : String(data: base, encoding: .utf8))
        }
    }

    /// Record in the database that the edit is being uploaded, before anything is sent.
    static func start(for item: Item, to remotePath: String, request: ModificationRequest, context: ModificationContext) throws -> ContentUpload {
        guard let contents = request.contents else {
            item.logger.error("Cannot upload modified content because a nil URL was provided.", [.item: item.itemIdentifier])
            throw ErrorPolicy.error(for: .missingContents)
        }
        let requiresSourceVerification = context.dbManager.itemMetadata(ocId: item.itemIdentifier.rawValue)?.requiresSourceVerificationForMutation == true
        let started = try record(for: item, request: request, context: context) {
            try context.dbManager.uploads.beginContentUpload(
                ocId: item.itemIdentifier.rawValue,
                destinationURL: remotePath,
                baseVersion: request.baseVersion.contentVersion,
                allowsFirstSyncUpload: !request.failsOnConflict
            )
        }
        guard let started else { throw ErrorPolicy.error(for: .changedMeanwhile) }
        return ContentUpload(started, of: item, contents: contents, to: remotePath, requiresSourceVerification: requiresSourceVerification, request: request, context: context)
    }

    /// Record an attempt, or throw the answer to macOS.
    private static func record(
        for item: Item, request: ModificationRequest, context: ModificationContext, _ begin: () throws -> SendableItemMetadata?
    ) throws -> SendableItemMetadata? {
        do {
            return try begin()
        } catch let error as UploadReconciliationError {
            throw item.uploadReconciliationError(error, options: request.options, domain: context.domain, progress: context.progress)
        } catch {
            item.logger.error("Could not start content upload.", [.item: item.itemIdentifier, .error: error])
            throw ErrorPolicy.error(for: .database)
        }
    }

    mutating func run(verifiedContents: Item.UploadContents?) async throws -> Item {
        try refuseEditOfUnfetchedContents()
        try refuseUnverifiableConflictCopy()
        try await useVersionUnderLock()
        try readContents(verifiedContents: verifiedContents)

        if let version = try await versionFromEarlierAttempt() {
            return try await finish(version)
        }
        try await requireSourceVersion()
        guard !headers.isEmpty || ifMatch != nil else {
            recordFailure(awaitingReconciliation: true, recovery: attempt.uploadRecovery)
            throw reconciliationError(.awaitingListing)
        }
        let version = try await send()
        return try await finish(version)
    }

    /// The same state as after the server rejected the edit, without sending it, so that it waits for macOS and is kept as a copy.
    private func refuseEditOfUnfetchedContents() throws {
        guard editsUnfetchedContents else { return }
        recordFailure(awaitingReconciliation: true, recovery: .conflict(needsRefresh: true))
        throw reconciliationError(.awaitingListing)
    }

    /// The server may have the copy, and nothing can tell where or with which contents.
    private func refuseUnverifiableConflictCopy() throws {
        guard isConflictCopy else { return }
        if attempt.requiresExplicitConflictCopyRecovery || dbManager.uploads.conflictCopyWasPublishedAtAnotherPath(attempt) {
            throw context.isCancelled ? retryError : Item.unconfirmedConflictCopyUploadError
        }
        if let receipt = attempt.uploadRecovery?.conflictCopyReceipt, receipt.ocId == nil || receipt.digest == nil {
            throw retryError
        }
    }

    ///
    /// Find the ETag the server must still have when an edit of the stored version is sent with a lock token.
    ///
    /// The token only says that nobody else writes now, not that the stored version is the one which was locked. Taking the lock changes the ETag, so the row's one is replaced by the server's when the contents are the same.
    ///
    private mutating func useVersionUnderLock() async throws {
        guard usesLockToken, editsStoredVersion, attempt.uploadRecovery == nil else { return }
        let (server, error) = await item.readServerItem(at: remotePath, progress: context.progress, taskHandler: registerTask)
        // The server refuses the write to a file which is gone or another one, and the next listing tells.
        guard server != nil || error == .staleRemoteRead || error.isNotFoundError else {
            item.logger.error("Could not read the locked file before saving it.", [.item: ocId, .error: error])
            recordFailure(error.errorDescription, recovery: attempt.uploadRecovery)
            throw context.isCancelled ? retryError : error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }
        let lockedVersion = dbManager.ownLocks.lockedVersion(of: attempt.ocId)
        let unchanged = server.flatMap { attempt.hasSameContents(as: $0, lockedVersion: lockedVersion) ? $0 : nil }
        ifMatch = etagForConditionalWrite(unchanged?.etag ?? attempt.etag)
    }

    private mutating func readContents(verifiedContents: Item.UploadContents?) throws {
        if isConflictCopy, attempt.uploadRecovery?.conflictCopyReceipt == nil {
            return
        }
        do {
            local = try verifiedContents ?? Item.uploadDigest(at: contents, isCancelled: { context.isCancelled })
        } catch {
            if !attempt.awaitsUploadVerification {
                recordFailure(error.localizedDescription, recovery: attempt.uploadRecovery)
            }
            throw retryError
        }
    }

    ///
    /// Ask the server for the version an unconfirmed attempt was to replace or left behind.
    ///
    /// - Returns: The version that has this edit already. Without one, the edit is sent in place of the version that was found.
    ///
    private mutating func versionFromEarlierAttempt() async throws -> AcceptedVersion? {
        guard attempt.awaitsUploadVerification, let local else { return nil }
        let version = try await item.verifiedUploadVersion(for: attempt, at: remotePath, local: local, request: request, in: context, taskHandler: registerTask)
        guard version.digest != local.digest else {
            return AcceptedVersion(etag: version.etag, size: local.size, date: nil, ocId: isConflictCopy ? copyOcId : nil, isFromEarlierAttempt: true)
        }
        if isConflictCopy {
            attempt = try attemptToReplaceConflictCopy(withVerifiedDigest: version.digest, by: local.digest)
            headers = [:]
        }
        ifMatch = version.etag
        return nil
    }

    private func attemptToReplaceConflictCopy(withVerifiedDigest verifiedDigest: String?, by localDigest: String) throws -> SendableItemMetadata {
        guard let verifiedDigest, let session = attempt.session else { throw retryError }
        let started = try Self.record(for: item, request: request, context: context) {
            try dbManager.uploads.beginContentUpload(
                ocId: ocId,
                destinationURL: remotePath,
                baseVersion: request.baseVersion.contentVersion,
                replacingVerificationSession: session,
                conflictCopyAttempt: (verifiedDigest, localDigest)
            )
        }
        guard let started else { throw retryError }
        return started
    }

    /// An edit whose base is unknown or was refused before needs the version the server has now.
    private mutating func requireSourceVersion() async throws {
        let needsFirstSyncVersion = hasUnknownBase && attempt.uploadRecovery == nil
        guard !isConflictCopy, !attempt.awaitsUploadVerification, needsFirstSyncVersion || requiresSourceVerification else { return }
        guard let sourceVersion = await item.verifySourceETag(at: remotePath, progress: context.progress, taskHandler: registerTask).etag else {
            recordFailure(awaitingReconciliation: true)
            throw reconciliationError(.awaitingListing)
        }
        if ifMatch == nil, headers.isEmpty || requiresSourceVerification {
            ifMatch = sourceVersion
        }
    }

    private mutating func send() async throws -> AcceptedVersion {
        let earlierRecovery = attempt.uploadRecovery
        // A token-only write has no If-Match. The lock response can still identify the unchanged version.
        let receipt = editReceipt(replacing: ifMatch ?? etagForConditionalWrite(attempt.etag))
        let destinationSession = OSAllocatedUnfairLock(initialState: String?.none)
        let response = await upload(
            fileLocatedAt: contents.path,
            toRemotePath: remotePath,
            sourceMetadata: attempt,
            usingRemoteInterface: item.remoteInterface,
            withAccount: item.account,
            inChunksSized: context.forcedChunkSize,
            forItemWithIdentifier: ocId,
            dbManager: dbManager,
            progress: context.progress,
            creationDate: request.target.creationDate ?? item.creationDate,
            modificationDate: requestedModificationDate,
            options: NKRequestOptions(customHeader: headers, queue: .global(qos: .utility)),
            destinationEtag: ifMatch,
            editChecksum: isConflictCopy ? nil : checksum,
            log: item.logger.log,
            taskHandler: registerTask,
            progressHandler: { [progress = context.progress] in $0.copyCurrentStateToProgress(progress) },
            destinationWriteStartHandler: { [attempt, dbManager, isConflictCopy, remotePath, parent = item.parentItemIdentifier] in
                // A listing can replace the parent while the chunks are in flight.
                if isConflictCopy, dbManager.parentItemIdentifierFromMetadata(attempt) != parent {
                    throw NKError.staleRemoteRead
                }
                let session = try dbManager.uploads.markUploadDestinationStarted(attempt, at: remotePath, editReceipt: receipt)
                destinationSession.withLock { $0 = session }
            }
        )
        let startedSession = destinationSession.withLock { $0 }
        if let startedSession {
            attempt.session = startedSession
        }

        if let error = response.failure?.underlyingError {
            let failure = FailedUpload(
                error: error,
                isConflictCopy: isConflictCopy,
                earlierRecovery: earlierRecovery,
                unconfirmedReceipt: receipt,
                confirmedReceipt: editReceipt(),
                startedDestinationWrite: startedSession != nil
            )
            throw await answer(to: failure)
        }
        if isConflictCopy {
            try recordFileOfCopy(response.ocId)
        } else {
            try checkFileOfEdit(response.ocId, earlierRecovery: earlierRecovery, receipt: receipt)
        }
        return try acceptedVersion(from: response)
    }

    // MARK: - The server's answer

    private mutating func recordFileOfCopy(_ receivedOcId: String?) throws {
        guard let receivedOcId, !receivedOcId.isEmpty, receivedOcId != attempt.ocId else { return }
        if let copyOcId, copyOcId != receivedOcId {
            item.signalUploadReconciliation(for: context.domain)
            throw retryError
        }
        copyOcId = receivedOcId
    }

    private func checkFileOfEdit(_ receivedOcId: String?, earlierRecovery: UploadRecovery?, receipt: UploadRecovery?) throws {
        guard let receivedOcId, !receivedOcId.isEmpty else {
            // Something on the way can answer in place of the server, so without the file ID it is unknown whether the edit arrived.
            item.logger.error("The upload response did not name the file.", [.item: ocId])
            recordFailure(awaitingReconciliation: true, recovery: receipt)
            item.signalUploadReconciliation(for: context.domain)
            throw retryError
        }
        guard receivedOcId == attempt.ocId else {
            item.logger.error("Completed upload response referred to a different file.", [.item: ocId])
            recordFailure(staleLockToken: attempt.lockToken, awaitingReconciliation: true, recovery: earlierRecovery)
            throw reconciliationError(.awaitingListing)
        }
    }

    private func acceptedVersion(from response: UploadResult) throws -> AcceptedVersion {
        guard let etag = etagForConditionalWrite(response.etag) else {
            item.logger.error("The upload response did not include a usable ETag.", [.item: ocId])
            recordFailure(
                awaitingReconciliation: !isConflictCopy,
                recovery: isConflictCopy ? .conflictCopyVerification(digest: nil, ocId: copyOcId) : editReceipt()
            )
            item.signalUploadReconciliation(for: context.domain)
            throw isConflictCopy && !context.isCancelled ? Item.unconfirmedConflictCopyUploadError : retryError
        }
        return AcceptedVersion(etag: etag, size: response.size, date: response.date, ocId: response.ocId, isFromEarlierAttempt: false)
    }

    private func finish(_ version: AcceptedVersion) async throws -> Item {
        let size = version.size ?? (try? contents.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? attempt.size

        // Re-arm the per-domain dedup so a future quota event can surface a fresh summary.
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: context.domain?.identifier)

        if version.isFromEarlierAttempt, context.isCancelled {
            throw retryError
        }
        let digest = local?.digest ?? (isConflictCopy ? try? Item.uploadDigest(at: contents, isCancelled: { false }).digest : nil)
        guard let uploaded = dbManager.uploads.recordSuccessfulUpload(
            attempt,
            remotePath: remotePath,
            uploadedOcId: version.ocId,
            verifiedRemotePath: version.isFromEarlierAttempt ? remotePath : nil,
            etag: version.etag,
            // Preserve the mtime File Provider supplied at local precision.
            modificationDate: requestedModificationDate ?? version.date ?? attempt.date,
            size: size,
            checksum: checksum,
            digest: digest
        ) else {
            guard isConflictCopy else { throw ErrorPolicy.error(for: .changedMeanwhile) }
            if !version.isFromEarlierAttempt {
                // With the server's file ID and the local checksum a retry can verify the copy before writing again.
                recordFailure(recovery: .conflictCopyVerification(digest: digest, ocId: copyOcId))
            }
            item.signalUploadReconciliation(for: context.domain)
            throw retryError
        }
        item.logger.info("Recorded the completed upload.", [.item: ocId, .name: item.filename])
        if let digest {
            dbManager.noteSyncedContents(digest, ofItem: uploaded.ocId)
        }

        let parent = uploaded.serverUrl == attempt.serverUrl ? nil : dbManager.parentItemIdentifierFromMetadata(uploaded)
        return await Item(
            metadata: uploaded,
            parentItemIdentifier: parent ?? item.parentItemIdentifier,
            account: item.account,
            remoteInterface: item.remoteInterface,
            dbManager: dbManager,
            displayFileActions: Item.typeHasApplicableContextMenuItems(account: item.account, remoteInterface: item.remoteInterface, candidate: uploaded.contentType),
            remoteSupportsTrash: dbManager.offersTrash(on: item.remoteInterface),
            log: item.logger.log
        )
    }

    // MARK: - Helpers

    private var requestedModificationDate: Date? {
        request.target.contentModificationDate ?? item.contentModificationDate
    }

    private var checksum: String? { local.flatMap { CreateUploadChecksum.header(forBase64Digest: $0.digest) } }

    /// What a retry needs to recognize this edit on the server. The replaced version is only named while it is uncertain whether the edit arrived.
    private func editReceipt(replacing baseETag: String? = nil) -> UploadRecovery? {
        guard !isConflictCopy, let local else { return nil }
        return .editVerification(digest: local.digest, destination: Item.uploadDestination(item), baseETag: baseETag)
    }

    func reconciliationError(_ error: UploadReconciliationError) -> any Error {
        item.uploadReconciliationError(error, options: request.options, domain: context.domain, progress: context.progress)
    }

    private func recordFailure(
        _ description: String = ErrorPolicy.error(for: .changedMeanwhile).localizedDescription,
        staleLockToken: String? = nil,
        awaitingReconciliation: Bool = false,
        recovery: UploadRecovery? = nil
    ) {
        dbManager.uploads.recordUploadFailure(
            attempt, errorDescription: description, staleLockToken: staleLockToken, awaitingReconciliation: awaitingReconciliation, recovery: recovery
        )
    }
}
