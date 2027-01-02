//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB
import NextcloudFileProviderXPC
import NextcloudKit
import os

///
/// "Keep everything downloaded" in the app: "Always Keep Downloaded" of the account's folder, except that what the user left out stays so.
///
extension FileProviderExtension {
    public func getKeepsEverythingDownloaded(completionHandler: (@Sendable (NSNumber?) -> Void)?) {
        completionHandler?(usableDatabase.map { NSNumber(value: $0.keepsEverythingDownloaded) })
    }

    /// The reply to keeping comes once everything is listed, which can take long.
    public func setKeepsEverythingDownloaded(_ keeps: Bool, completionHandler: (@Sendable (Error?) -> Void)?) {
        guard isActive, let account = ncAccount, let dbManager = usableDatabase else {
            completionHandler?(ErrorPolicy.error(for: .menuCommand))
            return
        }
        let request = keepEverythingRequests.withLock { count in
            count += 1
            return count
        }
        Task {
            do {
                try await setEverythingKept(keeps, request: request, account: account, dbManager: dbManager)
                completionHandler?(nil)
            } catch {
                logger.error("Could not change whether everything is kept downloaded.", [.error: error])
                completionHandler?(error)
            }
            app?.reportOpenFailuresChanged(forDomainIdentifier: domain.identifier.rawValue)
        }
    }

    private func setEverythingKept(_ keeps: Bool, request: Int, account: Account, dbManager: FilesDatabaseManager) async throws {
        // Before anything is marked: macOS downloads what is marked, and a restart from here on leaves nothing marked.
        if keeps {
            let directory = databaseDirectory ?? FileManager.default.fileProviderDomainSupportDirectory(for: domain.identifier)
            let free = try? directory?.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            if let reason = try await dbManager.refusalToKeepEverything(account: account, remoteInterface: remote, free: free) {
                throw reason
            }
            // A later request decides.
            guard keepEverythingRequests.withLock({ $0 }) == request else { return }
        }
        dbManager.addRootRowIfMissing()
        guard let item = await Item.storedItem(identifier: .rootContainer, account: account, remoteInterface: remote, dbManager: dbManager, log: log) else {
            throw ErrorPolicy.error(for: .database)
        }
        try await item.set(keepDownloaded: keeps, domain: domain, keepingChoices: true)
    }
}

enum KeptRoom {
    /// What stays free for the system and other apps.
    static let margin: Int64 = 1_000_000_000

    /// Why everything cannot be kept; nil if it fits, or nobody knows what is free.
    static func refusal(needed: Int64, free: Int64?) -> Error? {
        guard needed > 0, let free, needed > free - margin else { return nil }
        let format = String(localized: "This Mac does not have enough free space to keep everything downloaded. It needs about %@ more, and %@ are free, of which 1 GB stays free.", bundle: .module)
        // In English, like the sentence around them.
        let style = ByteCountFormatStyle(style: .file, locale: Locale(identifier: "en_US"))
        return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: [
            NSLocalizedDescriptionKey: String(format: format, needed.formatted(style), free.formatted(style)),
        ])
    }
}

extension FilesDatabaseManager {
    var keepsEverythingDownloaded: Bool {
        itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)?.keepDownloaded == true
    }

    /// Asks the server for the size of everything, which takes one request however much there is.
    func refusalToKeepEverything(account: Account, remoteInterface: any RemoteInterface, free: Int64?) async throws -> Error? {
        let (_, files, _, error) = await remoteInterface.enumerate(
            remotePath: account.davFilesUrl, depth: .target, showHiddenFiles: true, includeHiddenFiles: [],
            requestBody: nil, account: account, options: .init(), taskHandler: { _ in }
        )
        guard error == .success, let root = files.first else {
            throw error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: .rootContainer) ?? ErrorPolicy.error(for: .unexpectedReply)
        }
        return try KeptRoom.refusal(needed: bytesToKeepEverything(total: root.size), free: free)
    }

    /// The server's total without what is on this Mac already and what is left out.
    func bytesToKeepEverything(total: Int64) throws -> Int64 {
        let here = try database.reading { db -> Int64 in
            let rows = try Row.fetchAll(db, sql: """
            SELECT normalizedServerUrl, normalizedFileName, directory, size, keepChoice IN (1, 2) AS isLeftOut FROM \(ItemMetadataRecord.databaseTableName)
            WHERE NOT deleted AND instr(serverUrl, ?) != 1 AND ocId != ? AND (keepChoice IN (1, 2) OR (downloaded AND NOT contentsOutdated AND NOT directory))
            """, arguments: [account.trashUrl, NSFileProviderItemIdentifier.rootContainer.rawValue])
            let leftOutFolders = Set(rows.filter { $0["isLeftOut"] && $0["directory"] }.map { row -> String in
                let serverUrl: String = row["normalizedServerUrl"]
                let name: String = row["normalizedFileName"]
                return serverUrl + "/" + name
            })
            // What a left out folder holds is in the folder's size.
            func isInLeftOutFolder(_ serverUrl: String) -> Bool {
                var url = serverUrl[...]
                while !leftOutFolders.isEmpty, let slash = url.lastIndex(of: "/") {
                    if leftOutFolders.contains(String(url)) { return true }
                    url = url[..<slash]
                }
                return false
            }
            return rows.reduce(Int64(0)) { sum, row in
                let size: Int64 = row["size"]
                return isInLeftOutFolder(row["normalizedServerUrl"]) ? sum : sum + max(0, size)
            }
        }
        return max(0, total - here)
    }

    /// A choice is kept in a row, and the account's folder has none before it was listed.
    func addRootRowIfMissing() {
        let identifier = NSFileProviderItemIdentifier.rootContainer.rawValue
        guard itemMetadata(ocId: identifier) == nil else { return }
        var root = SendableItemMetadata(
            ocId: identifier, account: account.ncKitAccount, classFile: NKTypeClassFile.directory.rawValue, contentType: "",
            creationDate: Date(), date: Date(), directory: true, e2eEncrypted: false, etag: "", fileId: "",
            fileName: NextcloudKit.shared.nkCommonInstance.rootFileName, fileNameView: NextcloudKit.shared.nkCommonInstance.rootFileName,
            hasPreview: false, iconName: "", mountType: "", ownerId: "", ownerDisplayName: "", path: "", permissions: "RGDNVCK",
            serverUrl: account.davFilesUrl, size: 0, uploaded: true, urlBase: "", user: "", userId: ""
        )
        root.downloaded = true
        addItemMetadata(root)
    }
}
