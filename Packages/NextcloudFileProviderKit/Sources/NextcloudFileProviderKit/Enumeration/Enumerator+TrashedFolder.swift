//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

/// Listing a folder in the Trash. The server's trash names items by their file ID alone, and lists neither ETags nor versions.
extension Enumerator {
    ///
    /// Read a folder of the server's trash and add the items no row stands for yet.
    ///
    /// Nothing stored is changed or concluded deleted: the rows have the versions, the contents and the waiting edits of this Mac, and what the server's trash no longer has can have its last contents here. Only a folder whose name in the trash turned out to be another one is renamed in the database.
    ///
    /// - Returns: The folder followed by every stored item in it, also those the server no longer lists, and the added items as changes.
    ///
    static func readTrashedFolder(
        at path: String,
        expectedDirectoryOcId: String?,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
        logger: FileProviderLogger,
        searchesForItsName: Bool = true
    ) async -> RemoteReadResult {
        let stored = await dbManager.perform { $0.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: path) }
        guard let folder = stored, folder.directory, !folder.deleted, expectedDirectoryOcId.map({ $0 == folder.ocId }) != false,
              let trashedAs = path.dropFirst(account.trashUrl.count + 1).split(separator: "/").first.map(String.init),
              // What was deleted as a whole, which the folder is or is in.
              let trashed = await dbManager.perform({ $0.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: account.trashUrl + "/" + trashedAs) })
        else {
            logger.error("Not reading a path in the trash at which no folder is stored.", [.url: path])
            return RemoteReadResult(error: .invalidData)
        }

        func storedContents(added: [SendableItemMetadata]) -> RemoteReadResult {
            guard let current = dbManager.itemMetadata(ocId: folder.ocId), let children = dbManager.immediateChildItems(directoryMetadata: current) else {
                return RemoteReadResult(error: .metadataDatabaseWriteFailed)
            }
            return RemoteReadResult(metadatas: [current] + children.filter { !$0.deleted }, changes: ChangeSet(created: added))
        }

        let (_, files, response, error) = await remoteInterface.enumerate(
            remotePath: path,
            depth: .targetAndDirectChildren,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: taskHandler
        )

        if error.isNotFoundError {
            let entries: [NKTrash]
            switch await Item.listServerTrash(account: account, remoteInterface: remoteInterface, taskHandler: taskHandler) {
                case let .success(listed):
                    entries = listed
                case let .failure(trashError):
                    // An unusable answer says nothing about the folder, and passed on as a 404 it would report a deletion.
                    return RemoteReadResult(error: trashError == .invalidData || trashError.isNotFoundError ? .invalidResponseError : trashError)
            }
            let names = entries.filter { $0.isEntry(of: trashed) }.map(\.fileName)
            // Only a listing without the folder shows that the server no longer has it.
            guard !names.isEmpty else {
                logger.info("The server's trash no longer has this folder.", [.item: folder.ocId, .url: path])
                let contents = storedContents(added: [])
                // Empty would be a claim nothing supports, and the folder must not count as seen.
                if contents.metadatas?.count == 1, contents.metadatas?.first?.visitedDirectory == false {
                    return RemoteReadResult(error: .goneFromTrash)
                }
                return contents
            }
            // The database can have the name from before the deletion, which the trash extends.
            guard searchesForItsName, names.count == 1, let name = names.first, name != trashedAs else {
                logger.error("The server's trash does not say where this folder is.", [.item: folder.ocId, .url: path])
                return RemoteReadResult(error: .invalidResponseError)
            }
            _ = dbManager.renameDirectoryAndPropagateToChildren(ocId: trashed.ocId, newServerUrl: account.trashUrl, newFileName: name)
            return await readTrashedFolder(
                at: account.trashUrl + "/" + name + path.dropFirst(account.trashUrl.count + 1 + trashedAs.count),
                expectedDirectoryOcId: expectedDirectoryOcId,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                taskHandler: taskHandler,
                logger: logger,
                searchesForItsName: false
            )
        }

        guard error == .success else {
            logger.error("Could not read a folder in the trash.", [.item: folder.ocId, .url: path, .error: error])
            return RemoteReadResult(error: error)
        }
        guard isListing(files, of: path, response, account: account), isMultistatus(response?.data) else {
            return RemoteReadResult(error: .invalidResponseError)
        }

        let forms = account.davResponseForms(of: path)
        let isFolderItself = { (file: NKFile) in forms.contains { files.isDirectoryToRead(file, directoryToRead: $0) } }
        let fileId = { (file: NKFile) in file.fileId.isEmpty ? file.ocId : file.fileId }
        guard let target = files.first(where: isFolderItself),
              target.ocId == folder.ocId || folder.isNamed(byFileId: fileId(target))
        else {
            logger.error("Read folder in the trash is no longer the expected item.", [.item: folder.ocId, .url: path])
            return RemoteReadResult(error: .invalidData)
        }

        let version = NKTrash.versionPrefix + "\(Int(trashed.trashbinDeletionTime.timeIntervalSince1970))"
        var listed: [SendableItemMetadata] = []
        for file in files where !isFolderItself(file) {
            var item = file.toItemMetadata()
            item.fileId = fileId(file)
            if item.ocId.isEmpty || item.ocId == item.fileId {
                // Left out, the item would be missing from a listing that counts as complete.
                guard let identifier = identifier(forFileId: item.fileId, onTheServerOf: folder.ocId, namedBy: fileId(target)) else {
                    logger.error("Could not tell the identifier of an item in the trash.", [.name: item.fileName, .url: path])
                    return RemoteReadResult(error: .invalidData)
                }
                item.ocId = identifier
            }
            item.serverUrl = path
            item.fileProviderContentVersion = version
            item.trashbinDeletionTime = trashed.trashbinDeletionTime
            listed.append(item)
        }

        let written = await dbManager.perform { [listed] manager in Result { try manager.addUnknownItems(listed, toTrashedFolder: folder.ocId, at: path) } }
        let added: [SendableItemMetadata]
        switch written {
            case let .success(.some(items)):
                added = items
            case .success(.none):
                return RemoteReadResult(error: .staleRemoteRead)
            case let .failure(error):
                logger.error("Could not record what is in a folder of the trash.", [.item: folder.ocId, .url: path, .error: error])
                return RemoteReadResult(error: .metadataDatabaseWriteFailed)
        }
        await dbManager.perform { $0.setMaterializationStates([(ocId: folder.ocId, downloaded: nil, visitedDirectory: true)]) }
        return storedContents(added: added)
    }

    /// The server builds an identifier from the zero-padded file ID and its instance ID, which another identifier therefore gives.
    private static func identifier(forFileId fileId: String, onTheServerOf knownIdentifier: String, namedBy knownFileId: String) -> String? {
        func padded(_ id: String) -> String? {
            Int(id).map { String(format: "%08ld", $0) }
        }

        guard let prefix = padded(knownFileId), knownIdentifier.hasPrefix(prefix), let own = padded(fileId) else { return nil }
        let instanceId = knownIdentifier.dropFirst(prefix.count)
        return instanceId.isEmpty ? nil : own + instanceId
    }

    ///
    /// Enumerate a folder in the Trash. The first page reads it from the server, and all pages report the stored items: those the server no longer lists are still on this Mac.
    ///
    func enumerateTrashedFolderItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let offset = Self.itemPageOffset(from: page)

        Task {
            if offset == 0 {
                // Where the folder is stored now: an earlier read can have found its name. Restored, it is listed by a new enumerator.
                guard let current = dbManager.itemMetadata(enumeratedItemIdentifier), current.isTrashed, !current.deleted else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                    return
                }
                let read = await Self.readServerUrl(
                    current.remotePath(),
                    account: account,
                    sourceMetadata: enumeratedItemMetadata,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    domain: domain,
                    enumeratedItemIdentifier: enumeratedItemIdentifier,
                    expectedDirectoryOcId: enumeratedItemIdentifier.rawValue,
                    log: logger.log
                )
                if let error = read.error, error != .success {
                    observer.finishEnumeratingWithError(error.errorKeepingItem ?? ErrorPolicy.error(for: .unexpectedReply))
                    return
                }
            }

            guard let folder = dbManager.itemMetadata(enumeratedItemIdentifier), folder.isTrashed, !folder.deleted else {
                observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
                return
            }
            guard let stored = dbManager.immediateChildItems(directoryMetadata: folder) else {
                observer.finishEnumeratingWithError(ErrorPolicy.error(for: .database))
                return
            }

            let children = stored.filter { !$0.deleted }.sorted { $0.ocId < $1.ocId }
            let pageSize = min(pageItemCount, effectiveBatchSize(suggested: observer.suggestedPageSize))
            let start = min(offset, children.count)
            let end = min(start + pageSize, children.count)

            completeEnumerationObserver(
                observer,
                nextPage: end < children.count ? Self.itemPage(forOffset: end) : nil,
                itemMetadatas: Array(children[start ..< end]),
                expectedParentIdentifier: enumeratedItemIdentifier
            )
        }
    }
}
