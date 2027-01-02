//  SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudFileProviderXPC

extension FileProviderExtension {
    ///
    /// List the kept folders which are not listed to the end, and have macOS download what is missing then.
    ///
    /// Runs after the start and whenever the app asks for failures, which it does as long as it finds the server.
    ///
    func completeKeptFolders() async {
        await keptFoldersCheck.run { [self] in
            guard isActive, !blockSync, let account = ncAccount, let dbManager = usableDatabase else { return }
            let listing = KeptFolderListing(account: account, remoteInterface: remote, dbManager: dbManager, domain: domain, log: log)
            let listed = await listing.listDueFolders { self.isActive && !self.blockSync && self.ncAccount == account }
            if listed {
                app?.reportOpenFailuresChanged(forDomainIdentifier: domain.identifier.rawValue)
            }
            // Released, they are all asked for again.
            guard !blockSync else { return }
            await keptDownloadRequests.run(listed: listed, tell: signalWorkingSet, missing: { (try? dbManager.keptDownloads().missingFiles) ?? [] }) { ocId in
                // The user can have released it while others were asked for.
                guard isActive, dbManager.itemMetadata(ocId: ocId)?.keepDownloaded == true else { return }
                try await manager?.requestDownloadForItem(withIdentifier: NSFileProviderItemIdentifier(ocId))
            }
        }
    }
}
