//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

/// What a failed attempt says about the edit, decided without a request to the server.
struct FailedUpload {
    let error: NKError
    let isConflictCopy: Bool
    /// What was recorded about attempts before this one.
    let earlierRecovery: UploadRecovery?
    /// How a retry recognizes the edit when it is unknown whether it arrived.
    let unconfirmedReceipt: UploadRecovery?
    /// How a retry recognizes the edit when the server confirmed it.
    let confirmedReceipt: UploadRecovery?
    let startedDestinationWrite: Bool

    /// What a retry still has to consider from earlier attempts. An interrupted preparation of a conflict copy can start again.
    var pendingRecovery: UploadRecovery? {
        earlierRecovery?.isConflictCopyStaging == true ? nil : earlierRecovery
    }

    /// Whether the refusal can mean that the server has another version than the one an earlier attempt met.
    var needsVersionCheck: Bool {
        !isConflictCopy && error.isPreconditionFailedError && pendingRecovery != nil
    }

    var awaitsListing: Bool {
        pendingRecovery == nil && (error.isPreconditionFailedError || error == .errorChunkCreateFolder)
    }

    var canRefuseLockToken: Bool {
        error.isPreconditionFailedError || error.isLockedError || error.hasNotFoundStatus
    }

    /// A server or gateway can fail after the destination write commits.
    private var isUnconfirmed: Bool {
        startedDestinationWrite && error.isAmbiguousCreateResponse
    }

    private var mayHaveArrived: Bool {
        error == .errorChunkMoveFile || isUnconfirmed
    }

    /// Without the server's file ID nothing can tell whether a new copy is there.
    var needsExplicitCopyRecovery: Bool {
        isConflictCopy && pendingRecovery == nil && mayHaveArrived
    }

    func recovery(serverHasAnotherVersion: Bool) -> UploadRecovery? {
        if serverHasAnotherVersion {
            return .conflict(needsRefresh: true)
        }
        if let unconfirmedReceipt, isUnconfirmed {
            // A failed readback follows a successful MOVE. Only an uncertain write may need resending.
            return error == .errorChunkMoveFile ? confirmedReceipt : unconfirmedReceipt
        }
        if needsExplicitCopyRecovery {
            return .conflictCopyVerification(digest: nil, ocId: nil)
        }
        let newerEditDidNotArrive = error.isPreconditionFailedError || (!startedDestinationWrite && !mayHaveArrived)
        if let receipt = pendingRecovery?.conflictCopyReceipt, receipt.attemptedDigest != nil, newerEditDidNotArrive {
            return .conflictCopyVerification(digest: receipt.digest, ocId: receipt.ocId)
        }
        return pendingRecovery
    }
}

extension ContentUpload {
    /// Record why the attempt failed and what a retry has to verify.
    ///
    /// - Returns: What macOS is told.
    func answer(to failure: FailedUpload) async -> any Error {
        let error = failure.error
        item.logger.error("Could not upload an edit.", [.item: ocId, .name: item.filename, .error: error])

        // An earlier attempt can have arrived only now, as when the server took long to put the chunks together. Under another name it would be a second copy.
        if isConflictCopy, error.isPreconditionFailedError, failure.pendingRecovery == nil {
            let recovery: UploadRecovery? = switch await item.compareFile(at: remotePath, with: contents, progress: context.progress) {
                // The next attempt reads and compares the file before anything is sent.
                case let .same(ocId, digest), let .unread(ocId, digest): .conflictCopyVerification(digest: digest, ocId: ocId)
                // As before this attempt, which created nothing. No listing gives the copy another name then.
                case .unknown: .conflictCopyStaging
                case .different: nil
            }
            if let recovery {
                _ = dbManager.uploads.recordUploadFailure(attempt, errorDescription: error.errorDescription, staleLockToken: nil, recovery: recovery)
                return retryError
            }
        }

        let refusesLockToken = await refusesLockToken(failure)
        var checkedPath: String?
        var serverHasAnotherVersion = false
        // A stale lock or a relocated file can also fail the write condition.
        if failure.needsVersionCheck, let ifMatch, let current = await versionOnServer() {
            serverHasAnotherVersion = !current.utf8.elementsEqual(ifMatch.utf8)
            checkedPath = remotePath
        }
        let isRecorded = dbManager.uploads.recordUploadFailure(
            attempt,
            errorDescription: error.errorDescription,
            staleLockToken: refusesLockToken ? attempt.lockToken : nil,
            serverVersionConflict: serverHasAnotherVersion,
            verifiedRemotePath: checkedPath,
            awaitingReconciliation: failure.awaitsListing,
            recovery: failure.recovery(serverHasAnotherVersion: serverHasAnotherVersion)
        ) != nil

        if checkedPath != nil, !isRecorded {
            item.signalUploadReconciliation(for: context.domain)
            return retryError
        }
        if failure.awaitsListing {
            return reconciliationError(.awaitingListing)
        }
        if isRecorded, failure.needsExplicitCopyRecovery, error.errorCode != NSURLErrorCancelled, !error.isRefusedLogin, !context.isCancelled {
            item.signalUploadReconciliation(for: context.domain)
            return Item.unconfirmedConflictCopyUploadError
        }
        // Enumeration can now publish the conflicting server version.
        if serverHasAnotherVersion {
            item.logger.error("Upload rejected: server version changed since last sync (If-Match precondition failed).", [.item: ocId, .name: item.filename])
            return item.uploadConflictError(domain: context.domain, nativeFailOnConflict: request.failsOnConflict)
        }
        if failure.canRefuseLockToken || error == .errorChunkCreateFolder {
            // The parent or the item can have moved. The working set check updates the path before the system retries.
            item.signalUploadReconciliation(for: context.domain)
            if failure.pendingRecovery != nil {
                return retryError
            }
            if error.hasNotFoundStatus {
                return ErrorPolicy.error(for: .changedMeanwhile)
            }
        }
        if error.isGoingOverQuotaError {
            await reportInsufficientQuota()
        }
        return error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
    }

    private func versionOnServer() async -> String? {
        await item.verifySourceETag(at: remotePath, progress: context.progress, taskHandler: registerTask).etag
    }

    private func refusesLockToken(_ failure: FailedUpload) async -> Bool {
        guard usesLockToken, failure.error.isPreconditionFailedError, let ifMatch else { return failure.canRefuseLockToken }
        // With another version on the server, the refusal says nothing against the lock, which the next save needs.
        return await versionOnServer()?.utf8.elementsEqual(ifMatch.utf8) == true
    }

    /// Surface the quota refusal in the main app's activity view (per-item entry +
    /// per-folder summary with a "Retry all uploads" button), matching the parity
    /// classic sync provides via `User::slotAddError(InsufficientRemoteStorage)` and
    /// `User::slotAddErrorToGui`.
    private func reportInsufficientQuota() async {
        let relativePath = remotePath.replacingOccurrences(of: item.account.davFilesUrl, with: "")
        let fileBytes = (try? FileManager.default.attributesOfItem(atPath: contents.path)[.size] as? Int64) ?? item.documentSize?.int64Value
        InsufficientQuotaReporter.reportItem(relativePath: relativePath, fileName: item.filename, fileBytes: fileBytes, availableBytes: nil, domainIdentifier: context.domain?.identifier, appProxy: context.appProxy, log: item.logger.log)
        await InsufficientQuotaReporter.reportSummary(domainIdentifier: context.domain?.identifier, appProxy: context.appProxy, log: item.logger.log)
    }
}
