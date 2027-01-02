//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC

/// Questions about items that somebody deleted on the server while they were changed here.
extension FileProviderExtension {
    ///
    /// Store that the item may be created on the server again. That happens when macOS offers it the next time, which the app asks for.
    ///
    /// - Throws: If the server does not answer, or a call of macOS uses the item. The question stays.
    ///
    func allowUploadAgain(ofItem identifier: String, revision: Int, in dbManager: FilesDatabaseManager) async throws -> QuestionAnswer {
        guard let question = dbManager.questionsAboutDeletions().first(where: { $0.question.itemIdentifier == identifier && $0.question.revision == revision }) else {
            return .changed
        }
        guard dbManager.transfers.beginItemModification(ocId: identifier) else { throw ErrorPolicy.error(for: .changedMeanwhile) }
        defer { dbManager.transfers.endItemModification(ocId: identifier) }
        if let path = question.question.path, case let .failure(error) = await remote.uploadDestination(at: dbManager.account.davFilesUrl + "/" + path, account: dbManager.account, taskHandler: { _ in }) {
            throw error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply)
        }
        return try dbManager.answerQuestion(ofItem: identifier, revision: revision, choice: .uploadAgain)
    }

    ///
    /// End the questions the server's state settled, because the file or the folder came back, and have macOS offer those items again.
    ///
    /// macOS then offers every item it holds, and the others are answered from their questions. Until it does, the failure stays without a question, so that macOS is told again after an error or a restart.
    ///
    func settleQuestionsAboutDeletions() async {
        await deletionQuestionsCheck.run { [weak self] in
            guard let self, !blockSync, let dbManager else { return }
            for (question, row) in dbManager.questionsAboutDeletions() where !question.allowsUploadAgain {
                // A row of a file the server never had stays as it is when the folder comes back.
                let isOver = if let row, !row.isNeverUploaded || row.isTrashed {
                    PendingDecisionRecord.isSettled(row)
                } else if await folderIsBack(question, in: dbManager) {
                    true
                } else if await fileIsBack(question, in: dbManager) {
                    true
                } else {
                    (try? await locateItem(.init(question.itemIdentifier)))?.isInTrash == true
                }
                guard isOver else { continue }
                do {
                    try dbManager.endQuestion(question)
                } catch {
                    logger.error("Could not end a question the server settled.", [.item: question.itemIdentifier, .error: error])
                }
            }
            await repeatOnce(Set(dbManager.settledDeletions()), remembering: changesRepeatedAfterDeletion)
        }
    }

    /// Whether the server has a file again that macOS offered as a new one, wherever it is now.
    private func fileIsBack(_ question: PendingDecisionRecord, in dbManager: FilesDatabaseManager) async -> Bool {
        let lookup = try? await Item.lookUpOnServer(
            .init(question.itemIdentifier), account: dbManager.account, remoteInterface: remote, dbManager: dbManager, progress: Progress(), log: log
        )
        guard case .found = lookup else { return false }
        return true
    }

    /// Whether the server has a folder again where the question is about a missing one.
    private func folderIsBack(_ question: PendingDecisionRecord, in dbManager: FilesDatabaseManager) async -> Bool {
        guard question.situation == QuestionSituation.folderDeletedThere.rawValue, let path = question.path, let end = path.lastIndex(of: "/"),
              case .success(_?) = await remote.uploadDestination(at: dbManager.account.davFilesUrl + "/" + path[..<end], account: dbManager.account, taskHandler: { _ in })
        else { return false }
        return true
    }
}
