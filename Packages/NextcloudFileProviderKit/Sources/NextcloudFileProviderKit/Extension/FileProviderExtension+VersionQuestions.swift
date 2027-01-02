//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

/// Comparing the versions a question is about with the server.
struct VersionComparison {
    let account: Account
    let remoteInterface: any RemoteInterface
    let dbManager: FilesDatabaseManager
    let log: any FileProviderLogging

    private var root: Item {
        Item.rootContainer(account: account, remoteInterface: remoteInterface, dbManager: dbManager, remoteSupportsTrash: false, log: log)
    }

    /// The version of an item wherever it is in the account, by its identifier.
    ///
    /// - Returns: Nil if the server confirms that it does not have the item.
    /// - Throws: When that stays unknown.
    func serverVersion(of identifier: String) async throws -> VersionQuestionRecord.ServerVersion? {
        try await serverFile(identifier).map { .init(etag: $0.file.etag, digest: $0.digest) }
    }

    /// The digest of the contents the server has in this version. Downloads them if the server does not list it.
    ///
    /// - Throws: Also when the server has another version meanwhile.
    func digest(of identifier: String, version: String) async throws -> String {
        guard let (file, digest, path) = try await serverFile(identifier), file.etag == version, let etag = etagForConditionalWrite(version) else {
            throw ErrorPolicy.error(for: .changedMeanwhile)
        }
        if let digest {
            return digest
        }
        let download = await NetworkOperationCancellation(log: log).run(progress: Progress()) { cancellation in
            await root.downloadToCompare(file, etag: etag, at: path, cancellation: cancellation, taskHandler: { _ in })
        }
        guard case let .version(_, digest?) = download else { throw ErrorPolicy.error(for: .unexpectedReply) }
        return digest
    }

    /// - Returns: Nil if the server confirms that it does not have the item. The digest is nil if the server does not list it.
    func serverFile(_ identifier: String) async throws -> (file: NKFile, digest: String?, path: String)? {
        if let row = dbManager.itemMetadata(ocId: identifier), !row.isTrashed, let file = try await file(identifier, at: row.remotePath()) {
            return file
        }
        let lookup = try await Item.lookUpOnServer(
            .init(identifier), account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: Progress(), log: log
        )
        switch lookup {
            case .missing:
                return nil
            case let .found(metadata):
                guard let file = try await file(identifier, at: metadata.remotePath()) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
                return file
            case .notFromServer:
                throw ErrorPolicy.error(for: .unexpectedReply)
        }
    }

    /// Nil if it is not there.
    private func file(_ identifier: String, at path: String) async throws -> (file: NKFile, digest: String?, path: String)? {
        let (file, body, error) = await NetworkOperationCancellation(log: log).run(progress: Progress()) { cancellation in
            await root.readSourceFile(at: path, cancellation: cancellation, taskHandler: { _ in })
        }
        if error.isNotFoundError {
            return nil
        }
        guard let file, !file.etag.isEmpty else { throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply) }
        guard file.ocId == identifier else { return nil }
        return (file, CreateUploadChecksum.listed(metadata: file.toItemMetadata(), responseBody: body)?.sha256Digest, path)
    }
}

extension CreateUploadChecksum {
    /// In Base64.
    var sha256Digest: String? {
        let prefix = "sha256:"
        guard let hex = checksums.first(where: { $0.hasPrefix(prefix) })?.dropFirst(prefix.count) else { return nil }
        let bytes = stride(from: 0, to: hex.count - 1, by: 2).compactMap { UInt8(hex.dropFirst($0).prefix(2), radix: 16) }
        let digest = Data(bytes).base64EncodedString()
        return Self.header(forBase64Digest: digest)?.lowercased() == prefix + hex ? digest : nil
    }
}

extension FileProviderExtension {
    ///
    /// Answer a question about versions that are on the server. The app does the rest, see `QuestionChoice`.
    ///
    /// - Throws: If the server does not say what it has. Then nothing changed.
    ///
    func answer(_ question: VersionQuestionRecord, with choice: QuestionChoice, in dbManager: FilesDatabaseManager) async throws -> QuestionAnswer {
        switch question.reaction(to: choice) {
            case nil:
                throw CocoaError(.featureUnsupported)
            case .ignore:
                return .changed
            case .end:
                return try dbManager.replace(question, with: nil) ? .accepted : .changed
            case .askAgain:
                return try dbManager.replace(question, with: question.asked(again: question.version)) ? .accepted : .changed
            case .confirm:
                break
        }
        guard let ncAccount else { throw ErrorPolicy.error(for: .needsAction(.signIn)) }
        // A call that still runs can be about to change what is compared here.
        let items = [question.itemIdentifier, question.copyIdentifier].filter { !$0.isEmpty }
        let reserved = items.filter { dbManager.transfers.beginItemModification(ocId: $0) }
        defer { reserved.forEach { dbManager.transfers.endItemModification(ocId: $0) } }
        guard reserved == items else { throw ErrorPolicy.error(for: .changedMeanwhile) }

        let comparison = VersionComparison(account: ncAccount, remoteInterface: remote, dbManager: dbManager, log: log)
        let item = try await comparison.serverVersion(of: question.itemIdentifier)
        let isAboutUnsentChanges = question.situation == QuestionSituation.folderHoldsUnsentChanges.rawValue
        let holdsUnsentChanges = try choice == .deleteAnyway && dbManager.holdsUnsentChanges(inFolder: question.itemIdentifier)
        let copy = question.copyIdentifier.isEmpty ? nil : try await comparison.serverVersion(of: question.copyIdentifier)
        switch question.confirmation(item: item, copy: copy) {
            case .settled:
                logger.info("A question is over, because the server settled it.", [.item: question.itemIdentifier])
                _ = try dbManager.replace(question, with: nil)
            case .changed:
                var changedCopy: (version: String, digest: String)?
                if let copy, copy.etag != question.copyVersion {
                    changedCopy = try await (copy.etag, comparison.digest(of: question.copyIdentifier, version: copy.etag))
                }
                logger.info("Asking again, because the server has another version since.", [.item: question.itemIdentifier])
                var next = question.asked(again: item?.etag ?? question.version, copy: changedCopy)
                if choice == .deleteAnyway {
                    next.situation = (holdsUnsentChanges ? QuestionSituation.folderHoldsUnsentChanges : .deletedHereChangedThere).rawValue
                }
                _ = try dbManager.replace(question, with: next)
            case .unchanged where holdsUnsentChanges && !isAboutUnsentChanges:
                logger.info("Asking again, because something in the folder was not uploaded.", [.item: question.itemIdentifier])
                var next = question.asked(again: question.version)
                next.situation = QuestionSituation.folderHoldsUnsentChanges.rawValue
                _ = try dbManager.replace(question, with: next)
                return .changed
            case .unchanged:
                guard choice == .keepMine else { return try dbManager.versionQuestion(ofItem: question.itemIdentifier, revision: question.revision) == question ? .accepted : .changed }
                var replacing = question
                replacing.replacedDigest = try await comparison.digest(of: question.itemIdentifier, version: question.version)
                replacing.progress = QuestionProgress.replacing.rawValue
                return try dbManager.replace(question, with: replacing) ? .accepted : .changed
        }
        // macOS does not have that version yet.
        signalWorkingSet()
        return .changed
    }
}
