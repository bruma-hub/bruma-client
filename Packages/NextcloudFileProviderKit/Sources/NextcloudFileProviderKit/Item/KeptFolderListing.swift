//  SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

///
/// Lists everything below the folders the user keeps downloaded, folder by folder.
///
/// What is left to list is in the database, so the listing goes on after a restart, and a folder which fails is tried again.
///
struct KeptFolderListing {
    let account: Account
    let remoteInterface: any RemoteInterface
    let dbManager: FilesDatabaseManager
    var domain: NSFileProviderDomain?
    let log: any FileProviderLogging

    /// Keep a folder and list what is below it.
    ///
    /// - Throws: If the folder itself cannot be listed. It is then kept only if it was before.
    func keep(_ folder: SendableItemMetadata) async throws {
        let wasKept = dbManager.itemMetadata(ocId: folder.ocId)?.keepDownloaded == true
        try dbManager.beginKeeping(folder)
        if let error = await list([folder.ocId], at: Date()).error(of: folder.ocId) {
            try dbManager.abandonKeeping(folder, wasKept: wasKept)
            let identifier = NSFileProviderItemIdentifier(folder.ocId)
            throw error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: identifier) ?? ErrorPolicy.error(for: .unexpectedReply)
        }
    }

    /// List the folders which are due, those never tried first.
    ///
    /// - Returns: Whether any folder was listed.
    @discardableResult
    func listDueFolders(at date: Date = Date(), while shouldContinue: () -> Bool = { true }) async -> Bool {
        do {
            try dbManager.endReportsOfGoneFolders()
            return try await !list(dbManager.keptFoldersDue(at: date), at: date, while: shouldContinue).listed.isEmpty
        } catch {
            logger.error("Could not read which kept folders are not listed.", [.error: error])
            return false
        }
    }

    private static let serverDownCodes = [NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet]
    private static let troubleCodes = [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, 429, 502, 503, 504]

    private struct Outcome {
        var listed = [String]()
        var failed = [String: NKError]()

        func error(of ocId: String) -> NKError? {
            failed[ocId]
        }
    }

    private var logger: FileProviderLogger {
        FileProviderLogger(category: "KeptFolderListing", log: log)
    }

    /// Each folder is tried once. A server which cannot be reached, or fails three times in a row, ends the run.
    private func list(_ folders: [String], at date: Date, while shouldContinue: () -> Bool = { true }) async -> Outcome {
        var queue = folders
        var seen = Set(folders)
        var next = 0
        var troubled = 0
        var outcome = Outcome()
        while next < queue.count, shouldContinue(), !Task.isCancelled {
            let ocId = queue[next]
            next += 1
            guard dbManager.claimListing(of: ocId) else { continue }
            defer { dbManager.endClaim(of: ocId) }
            do {
                guard let folder = try dbManager.keptFolder(ocId) else {
                    try dbManager.discardListing(of: ocId)
                    continue
                }
                let result = await Enumerator.readServerUrl(
                    folder.remotePath(),
                    account: account,
                    sourceMetadata: folder,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    domain: domain,
                    enumeratedItemIdentifier: NSFileProviderItemIdentifier(ocId),
                    log: log
                )
                if let error = result.error, error != .success {
                    logger.error("Could not list a folder which is kept downloaded.", [.url: folder.remotePath(), .error: error])
                    outcome.failed[ocId] = error
                    let isServerDown = Self.serverDownCodes.contains(error.errorCode) || error.isRefusedLogin
                    // One large or broken folder can cause these alone, so only several in a row end the run.
                    let isOutage = Self.troubleCodes.contains(error.errorCode)
                    troubled = isOutage ? troubled + 1 : 0
                    let kind: SyncFailureKind = error.isNotFoundError ? .folderMissing : ErrorPolicy.failureKind(of: .server(error))
                    if try dbManager.postponeListing(of: ocId, isFolderFailure: !isServerDown, isAnswer: !isServerDown && !isOutage, isRefused: kind == .notPermitted, at: date) {
                        try dbManager.record(.failed(kind), to: SyncOperation(kind: .enumerate, item: .init(ocId)), at: Date())
                    }
                    if isServerDown || troubled == 3 { break }
                    continue
                }
                troubled = 0
                for subfolder in try dbManager.finishListing(of: folder) where seen.insert(subfolder).inserted {
                    queue.append(subfolder)
                }
                outcome.listed.append(ocId)
            } catch {
                logger.error("Could not record the listing of a kept folder.", [.item: ocId, .error: error])
                break
            }
        }
        return outcome
    }
}
