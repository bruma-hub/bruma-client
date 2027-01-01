//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider

extension FileProviderExtension {
    /// A folder counts files which its own version on the server does not change with, such as those of a folder listed for the first time.
    func refreshFolderCountsWhenTheyChange() {
        guard let dbManager, let manager else { return }
        dbManager.whenFolderCountsChange { [weak dbManager, domain = domain.identifier, logger] files in
            guard let dbManager else { return }
            // The same refresh of every folder above the files which their download state needs.
            refreshRemoveDownloadVisibility(forAncestorsOfFileOcIds: files, domain: domain, manager: manager, dbManager: dbManager, logger: logger)
        }
    }
    /// The working set does not report the top-level folders, whose limit the items directly in them inherit.
    func handOverTopFoldersAgain() {
        for container in [NSFileProviderItemIdentifier.rootContainer, .trashContainer] {
            manager?.requestModification(of: [.lastUsedDate], forItemWithIdentifier: container) { [logger] error in
                if let error {
                    logger.info("Could not hand over a top-level folder again.", [.item: container, .error: error])
                }
            }
        }
    }
}
