//  SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation

/// Removes the downloads of many items, of which macOS can refuse some.
enum DownloadRemoval {
    struct Tally: Equatable {
        var removed = 0
        var kept = 0

        static func += (sum: inout Tally, other: Tally) {
            sum.removed += other.removed
            sum.kept += other.kept
        }
    }

    static func remove(_ identifiers: [NSFileProviderItemIdentifier], evict: (NSFileProviderItemIdentifier) async throws -> Void) async -> Tally {
        var tally = Tally()
        for identifier in identifiers {
            do {
                try await evict(identifier)
                tally.removed += 1
            } catch NSFileProviderError.noSuchItem {
                // macOS has nothing of it to remove.
            } catch {
                tally.kept += 1
            }
        }
        return tally
    }

    /// Remove the download of one selected item.
    ///
    /// - Throws: If it is the only item and stays, so that the user sees why.
    static func remove(_ identifier: NSFileProviderItemIdentifier, holdsUnsentEdit: Bool, isAlone: Bool, evict: (NSFileProviderItemIdentifier) async throws -> Void) async throws -> Tally {
        guard !holdsUnsentEdit else {
            guard !isAlone else { throw NSFileProviderError(.unsyncedEdits) }
            return Tally(kept: 1)
        }
        guard isAlone else { return await remove([identifier], evict: evict) }
        try await evict(identifier)
        return Tally(removed: 1)
    }

    static func error(for tally: Tally) -> NSError {
        let count = tally.kept
        var text = count == 1
            ? String(localized: "One download could not be removed and is still on this Mac.", bundle: .module)
            : String(localized: "\(count) downloads could not be removed and are still on this Mac.", bundle: .module, locale: Locale(identifier: "en_US"))
        if tally.removed > 0 {
            text += " " + String(localized: "The other downloads were removed.", bundle: .module)
        }
        return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
