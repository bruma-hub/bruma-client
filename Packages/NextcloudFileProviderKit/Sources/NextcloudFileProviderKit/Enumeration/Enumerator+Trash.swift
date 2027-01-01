//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

extension Enumerator {
    ///
    /// Full enumeration of the trash container.
    ///
    /// The trash only ever lists items deleted on this device, which cannot exist before the initial
    /// content enumeration of a domain. The initial trash enumeration therefore finishes with an
    /// empty set once trash support has been confirmed in the server capabilities.
    ///
    func enumerateTrashItems(for observer: NSFileProviderEnumerationObserver) {
        logger.info("Enumerating items in trash.", [.account: account.ncKitAccount, .url: serverUrl])

        Task { [weak self] in
            guard let self else {
                return
            }

            let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account)

            guard let capabilities, error == .success else {
                logger.error("Could not acquire capabilities, cannot check trash.", [.error: error])
                observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
                return
            }

            guard capabilities.files?.undelete == true else {
                logger.error("Trash is unsupported on server, cannot enumerate items.")
                observer.finishEnumeratingWithError(NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
                return
            }

            // We only want to list items deleted on the local device.
            // That cannot happen before the initial content enumeration for a file provider domain because the latter does not exist yet.
            // Hence the initial trash content enumeration can be finished with an empty set.
            observer.finishEnumerating(upTo: nil)
        }
    }

    ///
    /// Change enumeration of the trash container. It reports nothing: what the server's trash no longer has can have its last contents on this Mac, and the database cannot tell. It stays in the Trash until the user deletes it.
    ///
    func enumerateTrashChanges(for observer: NSFileProviderChangeObserver, anchor: NSFileProviderSyncAnchor) {
        logger.debug("Enumerating changes in trash.", [.account: account.ncKitAccount])

        Task { [weak self] in
            guard let self else {
                return
            }

            let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account)

            guard let capabilities, error == .success else {
                logger.error("Could not acquire capabilities, cannot check trash.", [.error: error])
                observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
                return
            }

            guard capabilities.files?.undelete == true else {
                logger.error("Trash is unsupported on server. Cannot enumerate changes.")
                observer.finishEnumeratingWithError(NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
                return
            }

            // Deletions can still be left to report.
            changeBuffer.reset()
            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
        }
    }
}
