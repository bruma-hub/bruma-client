//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// Why an edit cannot be uploaded, or its answer not be accepted, before a listing.
enum UploadReconciliationError: Error {
    case awaitingListing
    case versionConflict
}

/// Checks of an upload against the row of its item, and changes its result makes there. ``PendingUploads`` decides others in its transactions.
extension ItemMetadataRecord {
    enum ContentUploadStart: Equatable {
        case refused
        /// The server may have the contents of an earlier attempt, which must be verified first.
        case verifiesEarlierAttempt
        case attempt(session: String)
    }

    // MARK: - Checks

    /// A delayed result may only change the upload session that issued the request.
    func isCurrentAttempt(_ attempted: SendableItemMetadata) -> Bool {
        guard let attemptedSession = attempted.session, !attemptedSession.isEmpty else { return false }
        return !deleted
            && account == attempted.account
            && session == attemptedSession
            && (isUpload || awaitsUploadVerification)
    }

    func isWorkingSetUploadLocation(of account: Account) -> Bool {
        !isLockFileOfLocalOrigin
            && !isLockFileName(fileName)
            && account.filesRootRelativePath(for: remotePath(), sourceMetadata: metadata) != nil
    }

    func matchesUploadPath(_ path: String, of account: Account) -> Bool {
        hasSameRemotePath(as: path)
            || account.matchesDAVResponsePath(remotePath(), to: path, sourceMetadata: self)
    }

    /// Check the destination and the edit's base version. Recovery after a conflict requires a fresh server version.
    func validateContentUpload(
        at destinationURL: String,
        of account: Account,
        baseVersion: Data,
        allowsFirstSyncUpload: Bool
    ) throws {
        guard matchesUploadPath(destinationURL, of: account), !requiresUploadListing else {
            throw UploadReconciliationError.awaitingListing
        }
        let conflictNeedsRefresh = uploadRecovery?.conflictNeedsRefresh
        if let conflictNeedsRefresh {
            guard !conflictNeedsRefresh,
                  baseVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
                  !etag.isEmpty
            else { throw UploadReconciliationError.versionConflict }
        }
        if allowsFirstSyncUpload,
           baseVersion == NSFileProviderItemVersion.beforeFirstSyncComponent,
           uploadRecovery == nil
        {
            return
        }
        if conflictNeedsRefresh != nil || (status == Status.uploadError.rawValue && uploaded) {
            let serverVersion = (fileProviderContentVersion ?? etag).utf8
            guard !baseVersion.isEmpty, !serverVersion.isEmpty else {
                throw UploadReconciliationError.awaitingListing
            }
            if !isServerVersion(baseVersion) {
                throw UploadReconciliationError.versionConflict
            }
        }
    }

    /// The parameters are those of ``PendingUploads/beginContentUpload(ocId:destinationURL:baseVersion:allowsFirstSyncUpload:replacingVerificationSession:conflictCopyAttempt:)``.
    func contentUploadStart(
        replacingVerificationSession: String?,
        conflictCopyAttempt: (verifiedDigest: String, localDigest: String)?
    ) -> ContentUploadStart {
        if let replacingVerificationSession {
            guard awaitsUploadVerification,
                  session == replacingVerificationSession,
                  let conflictCopyAttempt,
                  let receipt = uploadRecovery?.conflictCopyReceipt,
                  let acceptedOcId = receipt.ocId,
                  conflictCopyAttempt.verifiedDigest == receipt.digest
                  || conflictCopyAttempt.verifiedDigest == receipt.attemptedDigest
            else { return .refused }

            return .attempt(session: UploadRecovery.conflictCopyVerification(
                digest: conflictCopyAttempt.verifiedDigest,
                ocId: acceptedOcId,
                attemptedDigest: conflictCopyAttempt.localDigest
            ).makeSessionIdentifier())
        } else if awaitsUploadVerification {
            return .verifiesEarlierAttempt
        } else if isPendingConflictCopy {
            if mayHaveCreatedConflictCopy {
                // An earlier attempt may already have created a file that has since moved.
                return .attempt(session: UploadRecovery.conflictCopyVerification(digest: nil, ocId: nil).makeSessionIdentifier())
            } else {
                return .attempt(session: UploadRecovery.conflictCopyStaging.makeSessionIdentifier())
            }
        } else {
            return .attempt(session: uploadRecovery?.makeSessionIdentifier() ?? UUID().uuidString)
        }
    }

    /// Check that the server's answer belongs to this row, which can have moved since the attempt was sent.
    ///
    /// - Parameters:
    ///   - uploadedOcId: The identifier the server gave the file.
    ///   - verifiedRemotePath: If supplied, the path verified on the server, which the row must still have.
    ///   - destination: Where the attempt was sent.
    func validateAcceptedUpload(uploadedOcId: String?, verifiedRemotePath: String?, destination: String, of account: Account) throws {
        if isPendingConflictCopy {
            guard let uploadedOcId,
                  !uploadedOcId.isEmpty,
                  uploadedOcId != ocId
            else {
                throw CocoaError(.fileWriteUnknown)
            }
            if let receipt = uploadRecovery?.conflictCopyReceipt, receipt.ocId != uploadedOcId {
                throw CocoaError(.fileWriteUnknown)
            }
        } else if let uploadedOcId, !uploadedOcId.isEmpty, uploadedOcId != ocId {
            throw UploadReconciliationError.awaitingListing
        }
        if let verifiedRemotePath {
            guard matchesUploadPath(verifiedRemotePath, of: account) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
        } else if !matchesUploadPath(destination, of: account), uploadedOcId != ocId {
            throw ErrorPolicy.error(for: .changedMeanwhile)
        }
    }

    // MARK: - Changes

    mutating func acceptUpload(etag: String, modificationDate: Date, size: Int64, checksum: String?) {
        status = Status.normal.rawValue
        date = modificationDate
        self.etag = etag
        fileProviderContentVersion = etag
        self.size = size
        checksums = checksum ?? ""
        // The time of the upload is not known until the server lists it.
        uploadDate = modificationDate
        session = ""
        sessionError = ""
        sessionTaskIdentifier = 0
        downloaded = true
        uploaded = true
        syncTime = Date()
    }

    /// The parameters are those of ``PendingUploads/recordUploadFailure(_:errorDescription:staleLockToken:serverVersionConflict:verifiedRemotePath:awaitingReconciliation:recovery:)``.
    mutating func failUpload(errorDescription: String, staleLockToken: String?, serverVersionConflict: Bool, awaitingReconciliation: Bool, recovery: UploadRecovery?) {
        if !isPendingConflictCopy {
            status = awaitingReconciliation ? Status.uploadAwaitingReconciliation.rawValue : Status.uploadError.rawValue
        }
        session = recovery?.makeSessionIdentifier() ?? ""
        sessionError = errorDescription
        if awaitingReconciliation || serverVersionConflict || isPendingConflictCopy {
            syncTime = Date()
        }
        if serverVersionConflict, !awaitingReconciliation, !isPendingConflictCopy {
            // File Provider keeps the rejected edit. Enumeration can refresh the server copy.
            uploaded = true
        }
        if let staleLockToken, lockToken == staleLockToken {
            lockToken = nil
        }
    }

    /// Clear the upload state and retain a tombstone until File Provider receives the deletion.
    mutating func retirePendingUpload(at date: Date) {
        // If the original was moved, its next listing can restore its own metadata and content state.
        deleted = true
        status = Status.normal.rawValue
        downloaded = false
        uploaded = true
        fileProviderContentVersion = nil
        chunkUploadId = nil
        session = nil
        syncTime = date
    }

    /// Make the pending edit a local conflict copy named `name`, so that its next upload creates a new server file.
    mutating func becomeConflictCopy(named name: String, at date: Date) {
        updateLocation(serverUrl: serverUrl, fileName: name)
        fileNameView = name
        self.name = name
        lock = false
        lockToken = nil
        session = nil
        status = Status.uploadConflictCopy.rawValue
        uploaded = false
        syncTime = date
    }

    /// Whatever was sent before is gone with the file.
    mutating func waitForListing() {
        status = Status.uploadAwaitingReconciliation.rawValue
        uploaded = false
        session = ""
        lock = false
        lockToken = nil
        chunkUploadId = nil
        syncTime = Date()
    }

    mutating func settleUpload() {
        status = Status.normal.rawValue
        uploaded = true
        session = ""
        sessionError = ""
        chunkUploadId = nil
    }
}
