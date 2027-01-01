//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

/// A creation or change as macOS offers it. If the server refuses it, it is held until the user decides, see ``PendingDecisionRecord``.
struct OfferedChange {
    var operation: SyncOperation
    /// Nil for a new item.
    let baseVersion: Data?
    let contents: URL?
    let progress: Progress
    let server: ServerAccess
    /// Whether macOS found the item on disk after it lost what it knew about it.
    var isImported = false
    /// Whether macOS may delete the item here if the server no longer has it, see ``ErrorPolicy/error(_:keepingItemOf:lacksEdit:)``.
    var canBeMissing = false
    /// The edit of the item that is not on the server and that this change does not bring, when it began.
    var unsentEdit: UnsentEditRecord?
    /// Whether this change puts the item in the Trash, and it was not there before.
    var putsInTrash = false

    var id: String { operation.offer }

    /// Nil without contents.
    func digest() throws -> String? {
        try contents.map { try Item.uploadDigest(at: $0, isCancelled: { progress.isCancelled || Task.isCancelled }).digest }
    }
}

extension PendingDecisionRecord {
    /// What macOS is told again while the question is open, or the upload canceled.
    var error: any Error {
        guard cancellation == nil else { return ErrorPolicy.cancelledUpload }
        return switch QuestionSituation(rawValue: situation) {
            case .notPermitted: ErrorPolicy.error(for: .needsAction(.askForPermission))
            case .unconfirmedUpload: Item.unconfirmedConflictCopyUploadError
            case .fileDeletedThere: ErrorPolicy.error(for: .deletedOnServer(.item))
            case .folderDeletedThere: ErrorPolicy.error(for: .deletedOnServer(.folder))
            default: ErrorPolicy.error(for: .permanent, userInfo: reason.map { [NSLocalizedDescriptionKey: $0] } ?? [:])
        }
    }
}

/// Finding out what became of an upload nobody confirmed.
extension Item {
    private enum EarlierUpload {
        case found(ocId: String)
        case missing
        case unknown
    }

    ///
    /// Look on the server for an upload nobody confirmed, and record what is certain. Then the permission of the user is used up.
    ///
    /// - Parameter missingIsProof: False while an earlier request can still be carried out.
    /// - Returns: The item, whose upload can go on: it is completed if the server has the contents, and sent if the server does not.
    /// - Throws: The answer to macOS if it stays unknown, or an error it repeats if the look did not get to its end.
    ///
    func findingUnconfirmedUpload(of contents: URL?, missingIsProof: Bool = true, progress: Progress, dbManager: FilesDatabaseManager) async throws -> Item {
        let ocId = itemIdentifier.rawValue
        guard dbManager.transfers.beginItemModification(ocId: ocId) else { throw Self.uploadVerificationRetryError(progress: progress) }
        defer { dbManager.transfers.endItemModification(ocId: ocId) }

        guard let row = dbManager.itemMetadata(ocId: ocId), !dbManager.uploads.conflictCopyWasPublishedAtAnotherPath(row) else { throw Self.unconfirmedConflictCopyUploadError }
        let settled = try await copy(with: row).settlingInterruptedUpload(of: contents, missingIsProof: missingIsProof, progress: progress, dbManager: dbManager)
        try usePermission(in: dbManager)
        logger.info("Found out what became of an unconfirmed upload.", [.item: itemIdentifier, .name: filename])
        return copy(with: settled)
    }

    ///
    /// Look for an upload of this item that may have arrived, also one the process did not live to see the end of, and record what is certain.
    ///
    /// - Returns: The row, whose upload can go on.
    /// - Throws: The answer to macOS if it stays unknown.
    ///
    func settlingInterruptedUpload(
        of contents: URL?, missingIsProof: Bool = true, progress: Progress, dbManager: FilesDatabaseManager
    ) async throws -> SendableItemMetadata {
        let hasReceipt = metadata.uploadRecovery?.conflictCopyReceipt != nil
        guard metadata.requiresExplicitConflictCopyRecovery || (metadata.mayHaveCreatedConflictCopy && !hasReceipt) else { return metadata }
        let (upload, digest) = try await findUpload(of: contents, progress: progress)
        let recovery: UploadRecovery = switch upload {
            case let .found(uploadedOcId): .conflictCopyVerification(digest: digest, ocId: uploadedOcId)
            case .missing where missingIsProof: .conflictCopyStaging
            case .missing: throw Self.uploadVerificationRetryError(progress: progress)
            case .unknown: throw Self.unconfirmedConflictCopyUploadError
        }
        guard let recorded = dbManager.uploads.recordUploadFailure(metadata, errorDescription: metadata.sessionError ?? "", staleLockToken: nil, recovery: recovery) else {
            throw Self.uploadVerificationRetryError(progress: progress)
        }
        return recorded
    }

    ///
    /// The same for an item whose upload was recorded before the process ended, but macOS did not get that answer. The copy has another identifier since.
    ///
    /// - Parameters:
    ///   - target: The item as macOS sends it.
    ///   - looksOnServer: Whether the user allowed another attempt, if the row does not say what became of the upload.
    /// - Returns: The uploaded item. Nil if this edit was not uploaded, or was discarded and the server no longer has it.
    /// - Throws: Also that the edit waits for the user, because somebody deleted its file since.
    ///
    static func uploadOfRetiredItem(
        _ target: NSFileProviderItem, contents: URL?, looksOnServer: Bool, account: Account, remoteInterface: any RemoteInterface, domain: NSFileProviderDomain?, dbManager: FilesDatabaseManager, appProxy: (any AppProtocol)?, progress: Progress, log: any FileProviderLogging
    ) async throws -> Item? {
        let identifier = target.itemIdentifier
        guard let row = dbManager.itemMetadata(identifier), let parent = dbManager.parentItemIdentifierFromMetadata(row) else {
            guard looksOnServer else { return nil }
            throw unconfirmedConflictCopyUploadError
        }
        func item(_ metadata: SendableItemMetadata, in parent: NSFileProviderItemIdentifier) async -> Item {
            await Item(
                metadata: metadata, parentItemIdentifier: parent, account: account, remoteInterface: remoteInterface, dbManager: dbManager,
                displayFileActions: typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: metadata.contentType),
                remoteSupportsTrash: dbManager.offersTrash(on: remoteInterface), log: log
            )
        }
        func uploadedItem(_ ocId: String) async -> Item? {
            guard let uploaded = dbManager.itemMetadata(ocId: ocId), !uploaded.deleted, let parent = dbManager.parentItemIdentifierFromMetadata(uploaded) else { return nil }
            return await item(uploaded, in: parent)
        }
        let retired = await item(row, in: parent)
        if let upload = CompletedUpload(session: row.session) {
            guard let contents, let digest = try? uploadDigest(at: contents, isCancelled: { progress.isCancelled || Task.isCancelled }).digest else {
                throw uploadVerificationRetryError(progress: progress)
            }
            if digest == upload.digest {
                guard dbManager.transfers.beginItemModification(ocId: identifier.rawValue) else { throw uploadVerificationRetryError(progress: progress) }
                defer { dbManager.transfers.endItemModification(ocId: identifier.rawValue) }
                let retryError = uploadVerificationRetryError(progress: progress)
                let isDiscarded = target.parentItemIdentifier == .trashContainer
                let otherPath: String
                switch try await retired.stateOfUpload(upload, of: contents, progress: progress, dbManager: dbManager) {
                    case .intact:
                        // It can have come to a folder this Mac does not know, or its row can be deleted meanwhile.
                        try await requireRecorded(.init(upload.ocId), account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log)
                        guard let uploaded = await uploadedItem(upload.ocId) else { throw retryError }
                        return uploaded
                    case .replaced where isDiscarded, .deleted where isDiscarded:
                        // The edit stays in the Trash of this Mac, like any other the server does not have.
                        return nil
                    case let .deleted(what):
                        do {
                            try dbManager.uploads.forgetUploadWhileModifying(row)
                        } catch {
                            throw ErrorPolicy.error(for: .database)
                        }
                        throw ErrorPolicy.error(for: .deletedOnServer(what))
                    case let .replaced(path):
                        otherPath = path
                }
                retired.logger.info("Keeping an edit again, because its uploaded file has other contents since.", [.item: identifier])
                guard case let .success(found?) = await remoteInterface.uploadDestination(at: otherPath, account: account, taskHandler: { _ in }) else { throw retryError }
                guard !found.metadata.directory else { throw ErrorPolicy.error(for: .nameTaken) }
                try await requireRecorded(.init(found.metadata.ocId), account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log)
                guard let folder = dbManager.itemMetadata(ocId: found.metadata.ocId).flatMap(dbManager.parentItemIdentifierFromMetadata) else { throw retryError }
                let context = ModificationContext(
                    ignoredFiles: nil, domain: domain, forcedChunkSize: nil, progress: progress, dbManager: dbManager, appProxy: appProxy,
                    locateItem: nil, requestContents: nil, requestItem: nil, exclusionMarkerWriter: nil
                )
                return try await item(found.metadata, in: folder).keepingBeside(contents, digest: digest, listing: found.responseBody, inPlaceOf: row, for: target, in: context)
            }
        } else if looksOnServer {
            switch try await retired.findUpload(of: contents, progress: progress).upload {
                case let .found(ocId):
                    guard let uploaded = await uploadedItem(ocId) else { throw unconfirmedConflictCopyUploadError }
                    return uploaded
                case .missing: break
                case .unknown: throw unconfirmedConflictCopyUploadError
            }
        }
        if looksOnServer {
            try retired.usePermission(in: dbManager)
        }
        return nil
    }

    private enum UploadState {
        /// The server has the contents in it.
        case intact
        /// It has other contents, or another file has its name. At this path.
        case replaced(at: String)
        case deleted(DeletedOnServer)
    }

    /// What the server has now of an upload that arrived.
    ///
    /// - Throws: When that stays unknown.
    private func stateOfUpload(_ upload: CompletedUpload, of contents: URL, progress: Progress, dbManager: FilesDatabaseManager) async throws -> UploadState {
        switch try await findEdit(contents, digest: upload.digest, inFile: upload.ocId, recordedAs: upload.etag, progress: progress, dbManager: dbManager) {
            case .current: return .intact
            case let .savedOver(path): return .replaced(at: path)
            case .missing: break
        }
        let destination = ModificationRequest.Destination(parent: parentItemIdentifier, folderPath: metadata.serverUrl, name: metadata.fileName)
        let look = ServerLook(account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: logger.log)
        switch await look.find(upload.ocId, destination: destination) {
            case let .deleted(what): return .deleted(what)
            case .replaced: return .replaced(at: destination.remotePath)
            case .there, .available, .unknown: throw Self.uploadVerificationRetryError(progress: progress)
        }
    }

    /// Before anything is sent, so that the user's answer counts once.
    private func usePermission(in dbManager: FilesDatabaseManager) throws {
        do {
            try dbManager.usePermission(ofItem: itemIdentifier.rawValue)
        } catch {
            logger.error("Could not use up the permission to upload.", [.item: itemIdentifier, .error: error])
            throw ErrorPolicy.error(for: .database)
        }
    }

    private func findUpload(of contents: URL?, progress: Progress) async throws -> (upload: EarlierUpload, digest: String) {
        guard let contents, let local = try? Self.uploadDigest(at: contents, isCancelled: { progress.isCancelled || Task.isCancelled }) else {
            throw Self.uploadVerificationRetryError(progress: progress)
        }
        let upload = await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            await findUpload(of: local, cancellation: cancellation)
        }
        guard !progress.isCancelled, !Task.isCancelled else { throw Self.uploadVerificationRetryError(progress: progress) }
        return (upload, local.digest)
    }

    /// Somebody can have renamed it meanwhile, so the whole folder must not have the contents. Moved elsewhere it is only found if the server named it when it arrived.
    private func findUpload(of local: UploadContents, cancellation: NetworkOperationCancellation) async -> EarlierUpload {
        let (_, files, _, error) = await remoteInterface.enumerate(
            remotePath: metadata.serverUrl,
            depth: .targetAndDirectChildren,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(customHeader: ["Cache-Control": "no-cache"]),
            taskHandler: { cancellation.register(task: $0) }
        )
        let uploadedOcId = metadata.uploadRecovery?.conflictCopyReceipt?.ocId
        // The folder was deleted, with whatever arrived in it.
        let folderIsGone = if error.isNotFoundError, let folder = dbManager.directoryMetadata(ocId: parentItemIdentifier.rawValue) {
            await copy(with: folder).searchConfirmsDeletion(cancellation: cancellation)
        } else {
            false
        }
        let folderIsListed = error == .success && files.first?.directory == true
            && (parentItemIdentifier == .rootContainer || files.first?.ocId == parentItemIdentifier.rawValue)
        guard !cancellation.isCancelled, folderIsGone || folderIsListed else { return .unknown }

        for file in files.dropFirst() where file.fileName == metadata.fileName || file.ocId == uploadedOcId || (!file.directory && file.size == local.size) {
            let isInPlace = file.fileName == metadata.fileName
            guard !file.directory, let etag = etagForConditionalWrite(file.etag) else { return .unknown }
            // The server lists no checksum of a copy that was sent in one piece.
            let contents = await downloadToCompare(file, etag: etag, at: metadata.serverUrl + "/" + file.fileName, cancellation: cancellation, taskHandler: { _ in })
            guard case let .version(_, digest) = contents else { return .unknown }
            if digest == local.digest, isInPlace, uploadedOcId == nil || uploadedOcId == file.ocId {
                return .found(ocId: file.ocId)
            }
            guard digest != local.digest, !isInPlace, file.ocId != uploadedOcId else { return .unknown }
        }
        guard let uploadedOcId else { return .missing }
        var uploaded = metadata
        uploaded.ocId = uploadedOcId
        uploaded.fileId = ""
        return await copy(with: uploaded).searchConfirmsDeletion(cancellation: cancellation) ? .missing : .unknown
    }

    enum ContentsComparison {
        case same(ocId: String, digest: String)
        /// The path has another file, or none.
        case different
        /// The file is there, but its contents could not be read.
        case unread(ocId: String, digest: String)
        /// Nothing could be read.
        case unknown
    }

    /// Whether the server's file at a path has these contents.
    func compareFile(at path: String, with contents: URL, progress: Progress) async -> ContentsComparison {
        guard let local = try? Self.uploadDigest(at: contents, isCancelled: { progress.isCancelled || Task.isCancelled }) else { return .unknown }
        return await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            let source = await readSourceFile(at: path, cancellation: cancellation, taskHandler: { _ in })
            if source.error.isNotFoundError {
                return .different
            }
            guard let file = source.file else { return .unknown }
            guard !file.directory, file.size == local.size else { return .different }
            guard let etag = etagForConditionalWrite(file.etag),
                  case let .version(_, digest) = await downloadToCompare(file, etag: etag, at: path, cancellation: cancellation, taskHandler: { _ in })
            else { return .unread(ocId: file.ocId, digest: local.digest) }
            return digest == local.digest ? .same(ocId: file.ocId, digest: local.digest) : .different
        }
    }
}
