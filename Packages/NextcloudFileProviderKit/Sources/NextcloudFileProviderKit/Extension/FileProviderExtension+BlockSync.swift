//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation

/// What a pause answers to macOS when it refuses to read: macOS asks again later, and there is no failure to keep.
enum PausedRead {
    private static let key = "PausedRead"

    static var error: NSFileProviderError { NSFileProviderError(.serverUnreachable, userInfo: [key: true]) }

    static func isRefusal(_ error: (any Error)?) -> Bool {
        (error as NSError?)?.userInfo[key] as? Bool == true
    }

    /// Without the mark, which means nothing outside this extension.
    static func forSystem(_ error: any Error) -> any Error {
        isRefusal(error) ? NSFileProviderError(.serverUnreachable) : error
    }
}

public extension FileProviderExtension {
    ///
    /// Whether synchronization with the server is currently blocked.
    ///
    /// A key which is absent, or set to something which is not a boolean, means synchronization is not blocked. A malformed value must never be a reason to stop synchronizing.
    ///
    var blockSync: Bool {
        config.blockSync == true || serverHold != nil
    }

    ///
    /// Hold every change back, or let them go again. Nothing is disconnected: what macOS asks for meanwhile is refused as if the server could not be reached, which macOS repeats later.
    ///
    internal func setSyncPaused(_ isPaused: Bool) {
        holdChanges.lock()
        defer { holdChanges.unlock() }

        // Before the running calls are stopped, so that none of them starts over.
        config.blockSync = isPaused ? true : nil
        if blockSync {
            runningOperations.hold()
        } else {
            runningOperations.release()
        }
    }

    ///
    /// Watch for synchronization being unblocked, and let the system retry what it held back.
    ///
    /// The gates deliberately do not depend on this observation. It exists so that recovery is prompt rather than waiting for whatever the system would have done next: items the framework throttled because of the errors returned while blocked are released with `signalErrorResolved(_:completionHandler:)`, so that the work refused while blocked is asked for again. Should the notification ever be missed, the only consequence is that recovery waits for the next natural signal, and the client can never be left blocked.
    ///
    /// The working set is deliberately **not** signalled here. Doing so enumerates the server before the released uploads are retried, and an item which changed on both sides then has its base version refreshed by that enumeration — so the upload which follows no longer looks like a conflict and quietly overwrites the newer version on the server. Remote changes are found soon enough anyway, because the app is still polling or listening and signals the working set itself. Releasing the throttle is this observation's whole job.
    ///
    internal func observeBlockSync() {
        blockSyncObservation = config.globalDefaults.observe(\.blockSync, options: [.new]) { [weak self] _, _ in
            guard let self else { return }
            // Another domain of this process, or `defaults`, can have set it.
            guard blockSync == false else {
                runningOperations.hold()
                return
            }
            resumeAfterBlock()
        }
    }

    internal func resumeAfterBlock() {
        runningOperations.release()

        logger.info("Synchronization is no longer blocked, releasing throttled items.")
        // Kept downloads which were refused are asked for again.
        keptDownloadRequests.askForAll()

        manager?.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { [weak self] error in
            guard let error else {
                return
            }

            self?.logger.error("Could not report that synchronization is no longer blocked.", [.error: error])
        }
    }
}
