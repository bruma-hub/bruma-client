//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// What macOS is told about a request that needs another version or a listing first.
extension Item {
    static func usesNativeConflictHandling(_ options: NSFileProviderModifyItemOptions) -> Bool {
        if #available(macOS 26.0, *) {
            return options.contains(.failOnConflict)
        }
        return false
    }

    func uploadConflictError(domain: NSFileProviderDomain?, nativeFailOnConflict: Bool) -> Error {
        signalUploadReconciliation(for: domain)

        if nativeFailOnConflict, #available(macOS 26.0, *) {
            return NSFileProviderError(.localVersionConflictingWithServer)
        }

        return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
            NSLocalizedDescriptionKey: "Upload rejected: the file changed on the server since it was last synced."
        ])
    }

    /// Ask File Provider to retry while a listing is pending or report a conflict when the edit's base version cannot be used.
    func uploadReconciliationError(
        _ error: UploadReconciliationError,
        options: NSFileProviderModifyItemOptions,
        domain: NSFileProviderDomain?,
        progress: Progress
    ) -> Error {
        if error == .awaitingListing {
            signalUploadReconciliation(for: domain)
            return Self.uploadVerificationRetryError(progress: progress)
        }
        return uploadConflictError(domain: domain, nativeFailOnConflict: Self.usesNativeConflictHandling(options))
    }

    /// File Provider retries this error while the accepted upload still awaits verification.
    static func uploadVerificationRetryError(progress: Progress) -> CocoaError {
        CocoaError(progress.isCancelled || Task.isCancelled ? .userCancelled : .fileWriteUnknown)
    }

    /// Ask File Provider to enumerate working-set changes so a later retry can use fresh metadata.
    func signalUploadReconciliation(for domain: NSFileProviderDomain?) {
        if let domain, let manager = NSFileProviderManager(for: domain) {
            Task {
                try? await manager.signalEnumerator(for: .workingSet)
            }
        }
    }
}
