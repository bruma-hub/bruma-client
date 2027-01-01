//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation
import GRDB

///
/// What macOS last got from the server or brought to it, for each file.
///
/// Kept beside the database, one file per item, because after the database is replaced this is the only proof that a file was not changed on this Mac. An offer of contents forgets the entry, but a download or upload which ends later can write one again, of contents the server had.
///
extension FilesDatabaseManager {
    private static func syncedContentsFile(ofItem identifier: String, besideDatabaseAt databaseURL: URL?) -> URL? {
        // Identifiers of macOS contain slashes.
        let name = SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
        return databaseURL?.deletingPathExtension().appendingPathExtension("synced").appendingPathComponent(name)
    }

    func forgetSyncedContents(ofItem identifier: String) throws {
        try Self.forgetSyncedContents(ofItem: identifier, besideDatabaseAt: databaseURL)
    }

    static func forgetSyncedContents(ofItem identifier: String, besideDatabaseAt databaseURL: URL?) throws {
        guard let file = syncedContentsFile(ofItem: identifier, besideDatabaseAt: databaseURL) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {}
    }

    /// - Parameter digest: SHA-256 in Base64 of contents the server had.
    func noteSyncedContents(_ digest: String, ofItem identifier: String) {
        guard let file = Self.syncedContentsFile(ofItem: identifier, besideDatabaseAt: databaseURL) else { return }
        do {
            // First, so that a write which fails leaves no older entry.
            try forgetSyncedContents(ofItem: identifier)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(digest.utf8).write(to: file, options: .atomic)
        } catch {
            logger.error("Could not record the contents this Mac has of an item.", [.item: identifier, .error: error])
        }
    }

    func noteSyncedContents(at contents: URL, ofItem identifier: String) {
        guard let digest = try? Self.syncedDigest(of: contents) else {
            try? forgetSyncedContents(ofItem: identifier)
            return
        }
        noteSyncedContents(digest, ofItem: identifier)
    }

    /// Whether macOS offers what it last shared with the server, and nothing waits which says otherwise. Another version on the server is then only newer.
    func isUnchangedSinceSync(_ contents: URL, ofItem identifier: String) -> Bool {
        guard let file = Self.syncedContentsFile(ofItem: identifier, besideDatabaseAt: databaseURL),
              let synced = try? Data(contentsOf: file),
              !hasUnsentEdit(identifier),
              database.read("Could not find out whether something waits for an item.", [.item: identifier], { try !PendingDecisionRecord.exists($0, key: identifier) && VersionQuestionRecord.filter(VersionQuestionRecord.Columns.itemIdentifier == identifier).isEmpty($0) }) == true
        else { return false }
        return (try? Self.syncedDigest(of: contents)).map { Data($0.utf8) == synced } == true
    }

    /// - Returns: Whether it is recorded that macOS does or does not still wait for the contents of the item's version.
    func noteContents(areAwaited: Bool, ofItem ocId: String) -> Bool {
        database.write("Could not record which contents macOS has.", [.item: ocId]) { db in
            guard var item = try rows.itemMetadata(ocId: ocId, in: db) else { return false }
            try item.updateChanges(db) { $0.noteContents(areAwaited: areAwaited) }
            return true
        } ?? false
    }

    private static func syncedDigest(of contents: URL) throws -> String {
        try CreateUploadChecksum.digest(forFileAt: contents) { try Task.checkCancellation() }.digest.base64EncodedString()
    }
}
