//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// Finding out whether an earlier upload reached the server.
extension Item {
    typealias UploadContents = (digest: String, size: Int64)

    enum UploadVerification {
        /// A nil digest permits a conditional retry without accepting the edit.
        case version(etag: String, digest: String?)
        /// The server has a version which nothing proves to be the edit.
        case unproven
        case relocated
        case unavailable
    }

    static func uploadDigest(at url: URL, isCancelled: () -> Bool) throws -> UploadContents {
        let (digest, size) = try CreateUploadChecksum.digest(forFileAt: url) {
            if isCancelled() {
                throw CancellationError()
            }
        }
        return (digest.base64EncodedString(), size)
    }

    static func uploadDestination(_ item: NSFileProviderItem) -> String {
        "\(item.parentItemIdentifier.rawValue)\0\(item.filename)"
    }

    /// Verify the base before a new MOVE or PUT. Only an ordinary edit can become a version conflict.
    func verifiedUploadVersion(
        for pending: SendableItemMetadata,
        at remotePath: String,
        local: UploadContents,
        request: ModificationRequest,
        in context: ModificationContext,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async throws -> (etag: String, digest: String?) {
        let modificationDate = request.target.contentModificationDate ?? nil
        let dbManager = context.dbManager
        let verification = await NetworkOperationCancellation(log: logger.log).run(progress: context.progress) { [self] cancellation in
            await verifyUpload(of: pending, at: remotePath, local: local, modificationDate: modificationDate, dbManager: dbManager, cancellation: cancellation, taskHandler: taskHandler)
        }
        let retryError = Self.uploadVerificationRetryError(progress: context.progress)
        guard !context.isCancelled else { throw retryError }
        switch verification {
            case let .version(etag, digest):
                let copy = pending.uploadRecovery?.conflictCopyReceipt
                // Only the latest attempt counts: older contents of a copy do not show that the newer ones will not arrive.
                let sent = copy.flatMap { $0.attemptedDigest ?? $0.digest } ?? pending.uploadRecovery?.editReceipt?.digest
                if let digest, digest != local.digest, digest == sent {
                    (remoteInterface as? ServerAccess)?.noteEarlierContentsFound()
                }
                if digest == nil || digest == local.digest || digest == copy?.digest || digest == copy?.attemptedDigest {
                    return (etag, digest)
                }
            case .unproven:
                break
            case .relocated:
                signalUploadReconciliation(for: context.domain)
                throw retryError
            case .unavailable:
                throw retryError
        }
        if pending.isPendingConflictCopy {
            // Somebody changed the copy since it arrived. The next listing gives the edit a name of its own, and both are kept.
            _ = dbManager.uploads.recordUploadFailure(
                pending, errorDescription: ErrorPolicy.error(for: .changedMeanwhile).localizedDescription, staleLockToken: nil, verifiedRemotePath: remotePath
            )
            signalUploadReconciliation(for: context.domain)
            throw retryError
        }
        guard dbManager.uploads.recordUploadFailure(
                  pending,
                  errorDescription: ErrorPolicy.error(for: .changedMeanwhile).localizedDescription,
                  staleLockToken: pending.lockToken,
                  serverVersionConflict: true,
                  verifiedRemotePath: remotePath,
                  recovery: .conflict(needsRefresh: true)
              ) != nil
        else { throw retryError }
        throw uploadConflictError(domain: context.domain, nativeFailOnConflict: request.failsOnConflict)
    }

    private func verifyUpload(
        of pending: SendableItemMetadata,
        at remotePath: String,
        local: UploadContents,
        modificationDate: Date?,
        dbManager: FilesDatabaseManager,
        cancellation: NetworkOperationCancellation,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> UploadVerification {
        guard !cancellation.isCancelled else { return .unavailable }
        let edit = pending.uploadRecovery?.editReceipt
        let source = await readSourceFile(at: remotePath, cancellation: cancellation, taskHandler: taskHandler)
        if source.error.isNotFoundError {
            return .relocated
        }
        guard let file = source.file else { return .unavailable }
        let expectedOcId = pending.uploadRecovery?.conflictCopyReceipt?.ocId ?? pending.ocId
        guard !file.directory, file.ocId == expectedOcId else { return .relocated }
        guard let etag = etagForConditionalWrite(file.etag) else { return .unavailable }
        if let edit {
            let current = (etag, file, source.responseBody)
            if edit.digest != local.digest, CreateUploadChecksum.listed(metadata: file.toItemMetadata(), responseBody: source.responseBody)?.contains(digest: edit.digest) == true {
                (remoteInterface as? ServerAccess)?.noteEarlierContentsFound()
            }
            if let baseETag = edit.baseETag {
                return Self.outcomeOfUncertainWrite(edit: (edit.digest, baseETag), local: local, current: current)
            }
            if let version = Self.versionOfConfirmedWrite(editDigest: edit.digest, local: local, modificationDate: modificationDate, savedDate: pending.date, current: current) {
                return version
            }
        }
        return await downloadToCompare(file, etag: etag, at: remotePath, cancellation: cancellation, taskHandler: taskHandler)
    }

    /// What the listing of a file tells about a write the server confirmed, of which only the version is unknown. Nil when only the contents can tell.
    private static func versionOfConfirmedWrite(
        editDigest: String,
        local: UploadContents,
        modificationDate: Date?,
        savedDate: Date,
        current: (etag: String, file: NKFile, responseBody: Data?)
    ) -> UploadVerification? {
        guard let listed = CreateUploadChecksum.listed(metadata: current.file.toItemMetadata(), responseBody: current.responseBody) else { return nil }
        if listed.checksums.isEmpty {
            let isLastEdit = editDigest == local.digest && listed.matchesMetadata(size: local.size, modifiedAt: modificationDate, savedDate: savedDate)
            return isLastEdit ? .version(etag: current.etag, digest: local.digest) : nil
        }
        if editDigest != local.digest, listed.contains(digest: editDigest) {
            return .version(etag: current.etag, digest: nil)
        }
        if current.file.size == local.size, listed.contains(digest: local.digest) {
            return .version(etag: current.etag, digest: local.digest)
        }
        return nil
    }

    func downloadToCompare(
        _ file: NKFile,
        etag: String,
        at remotePath: String,
        cancellation: NetworkOperationCancellation,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> UploadVerification {
        let temporaryFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporaryFile) }
        let ifMatch = "\"\(etag)\""
        let (_, response, downloadError) = await remoteInterface.downloadAsync(
            serverUrlFileName: remotePath,
            fileNameLocalPath: temporaryFile.path,
            account: account.ncKitAccount,
            options: .init(customHeader: ["If-Match": ifMatch, "Cache-Control": "no-cache"]),
            requestHandler: { cancellation.register(request: $0) },
            taskHandler: { task in
                cancellation.register(task: task)
                taskHandler(task)
            },
            progressHandler: { _ in }
        )
        // Compression can change the ETag header, so a complete 200 answer to If-Match alone confirms the version.
        let completeDownloadStatus = 200
        guard !cancellation.isCancelled,
              downloadError == .success,
              let httpResponse = response?.response,
              httpResponse.statusCode == completeDownloadStatus,
              httpResponse.value(forHTTPHeaderField: "Content-Range") == nil
        else { return .unavailable }

        do {
            let contents = try Self.uploadDigest(at: temporaryFile, isCancelled: { cancellation.isCancelled })
            guard contents.size == file.size else { return .unavailable }
            return .version(etag: etag, digest: contents.digest)
        } catch {
            logger.error("Could not compare uploaded contents.", [.error: error, .item: file.ocId])
        }
        return .unavailable
    }

    ///
    /// Decide about a write nobody confirmed, as after a timeout or a reply without the file ID.
    ///
    /// Every write changes the ETag, so with the ETag of its base the edit never arrived and is sent again. With another one, only the checksum sent with the edit proves that it is there. Equal size and date do not, and the file is not downloaded to compare it: the edit becomes a conflict, which keeps both contents and ends the verification.
    ///
    private static func outcomeOfUncertainWrite(
        edit: (digest: String, baseETag: String),
        local: UploadContents,
        current: (etag: String, file: NKFile, responseBody: Data?)
    ) -> UploadVerification {
        guard let listed = CreateUploadChecksum.listed(metadata: current.file.toItemMetadata(), responseBody: current.responseBody) else { return .unavailable }
        if current.file.size == local.size, listed.contains(digest: local.digest) {
            return .version(etag: current.etag, digest: local.digest)
        }
        if edit.baseETag.utf8.elementsEqual(current.etag.utf8) || listed.contains(digest: edit.digest) {
            return .version(etag: current.etag, digest: nil)
        }
        return .unproven
    }
}
