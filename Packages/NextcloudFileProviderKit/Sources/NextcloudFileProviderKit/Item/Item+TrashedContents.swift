//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider

extension Item {
    ///
    /// The files and packages in a folder of which the server has another version than the database knows.
    ///
    /// Read before the folder goes to the trash, which lists neither ETags nor checksums. What is not found here keeps its version there, so that macOS keeps the contents it has. That includes what could not be compared, because of an error or in more folders than are listed: a wrong version does no harm. The Trash of this Mac then shows what it showed before, and after a restore the ETag tells, before an edit can replace anything.
    ///
    /// Nothing is compared when the deletion names another version than the server's, or with external storage. The check of the deletion then compares everything itself.
    ///
    func contentsChangedOnServer(deletedVersion: Data, progress: Progress) async -> Set<String> {
        guard metadata.directory, let stored = dbManager.itemMetadata(ocId: metadata.ocId) else { return [] }
        // macOS has a package as one item.
        let rows = dbManager.childItems(directoryMetadata: stored).filter { !$0.deleted && !$0.isLockFileOfLocalOrigin && !$0.isInsidePackage(of: account) }
        let items = Dictionary(uniqueKeysWithValues: rows.filter { !$0.directory || $0.isPackage }.map { ($0.ocId, $0) })
        guard !items.isEmpty,
              let server = await readServerItem(at: metadata.remotePath(), progress: progress, taskHandler: { _ in }).item,
              deletedVersion == Data(server.etag.utf8), !server.lacksRightToDelete
        else { return [] }

        let folders = Dictionary(uniqueKeysWithValues: ([stored] + rows.filter { $0.directory && !$0.isPackage }).map { ($0.ocId, $0) })
        let pathsWithItems = Self.pathsHolding(items.values, below: stored.remotePath())
        var changed: Set<String> = []
        var remainingListings = Self.deletionCheckListingLimit
        do {
            guard try !holdsExternalStorage(stored) else { return [] }
            var level = [server]
            while !level.isEmpty, remainingListings > 0 {
                let unreconciled = try level.filter { folder in
                    guard let row = folders[folder.ocId], pathsWithItems.contains(row.remotePath()) else { return false }
                    return try !(row.visitedDirectory && isReconciled(row, at: folder.etag))
                }.prefix(remainingListings)
                remainingListings -= unreconciled.count
                let children = try await listChildren(of: Array(unreconciled), progress: progress, taskHandler: { _ in }).flatMap(\.children)
                changed.formUnion(children.filter { child in items[child.ocId].map { !hasServerContents($0, listed: child) } == true }.map(\.ocId))
                level = children.filter(\.directory)
            }
        } catch {
            logger.error("Could not compare everything in a folder before it goes to the trash.", [.item: metadata.ocId, .name: metadata.fileName, .error: error])
        }
        return changed
    }

    /// The folders with an item in them or anywhere below.
    private static func pathsHolding(_ items: some Sequence<SendableItemMetadata>, below folder: String) -> Set<String> {
        var paths: Set<String> = [folder]
        for item in items {
            var path = item.serverUrl
            while path.count > folder.count, paths.insert(path).inserted, let slash = path.lastIndex(of: "/") {
                path = String(path[..<slash])
            }
        }
        return paths
    }
}

extension ItemMetadata {
    var isPackage: Bool {
        directory && Item.isBundleOrPackage(contentType: Item.contentType(for: self), filename: fileName)
    }
}
