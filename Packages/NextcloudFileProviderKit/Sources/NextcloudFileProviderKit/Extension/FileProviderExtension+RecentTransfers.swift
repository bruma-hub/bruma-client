//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC

extension FileProviderExtension {
    static func recentTransfersFile(databaseDirectory: URL?, domain: NSFileProviderDomainIdentifier) -> URL? {
        (databaseDirectory ?? FileManager.default.fileProviderDomainSupportDirectory(for: domain))?.appendingPathComponent("recent.json")
    }

    /// The server as one call about an item uses it. What the server confirms is listed at once, however the call ends.
    func serverAccess(for item: NSFileProviderItemIdentifier, account: Account, dbManager: FilesDatabaseManager) -> ServerAccess {
        ServerAccess(remote) { [recentTransfers] change in
            switch change {
                case let .sent(identifier, remotePath):
                    // By the name on the server, which for a conflict copy is not that of the item.
                    recentTransfers.note(.uploaded, identifier ?? item.rawValue, name: Self.lastName(of: remotePath), path: account.filesRootRelativePath(for: remotePath))
                case let .deleted(remotePath):
                    // In the trash the server's name can end in the time of the deletion.
                    let name = dbManager.itemMetadata(ocId: item.rawValue)?.fileName ?? Self.lastName(of: remotePath)
                    recentTransfers.note(.deleted, item.rawValue, name: name, path: nil)
            }
        }
    }

    private static func lastName(of remotePath: String) -> String {
        String(remotePath.split(separator: "/").last ?? "")
    }

    func noteDownload(of item: Item, account: Account) {
        guard !item.metadata.isLockFile else { return }
        recentTransfers.note(.downloaded, item.itemIdentifier.rawValue, name: item.filename, path: account.filesRootRelativePath(for: item.metadata.remotePath()))
    }

    func noteRepairedDatabase() {
        recentTransfers.note(.databaseRepaired, "", name: "", path: nil)
    }
}

private extension RecentTransfers {
    func note(_ kind: TransferKind, _ identifier: String, name: String, path: String?) {
        note(TransferEntry(kind: kind.rawValue, itemIdentifier: identifier, name: name, path: path, date: Date()))
    }
}
