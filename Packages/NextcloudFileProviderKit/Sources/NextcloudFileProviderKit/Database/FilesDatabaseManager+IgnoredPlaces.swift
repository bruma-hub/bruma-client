//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What keeps the ignore list from ending the synchronization of what the server has, across restarts of the extension.
extension FilesDatabaseManager {
    /// An app that saves fills a path within seconds, but a failed upload is offered again for much longer. Forgetting too late only uploads more.
    private static let vacatedLifetime: TimeInterval = 24 * 60 * 60
    /// A deletion that belongs to a save follows within seconds. Forgetting too late refuses one deletion, once.
    private static let keptBackLifetime: TimeInterval = 10 * 60

    /// An item of the server is about to leave its path, with what the folder holds.
    func noteVacated(_ item: SendableItemMetadata, ignoredFiles: IgnoredFilesMatcher?) {
        let paths = ignoredPaths(of: item, ignoredFiles: ignoredFiles)
        guard !paths.isEmpty else { return }
        domainDefaults.changeVacatedPaths { places in
            places = places.filter { $0.value > Date() }
            for path in paths {
                places[Self.key(path)] = Date() + Self.vacatedLifetime
            }
        }
    }

    /// Whether a new item at this path takes the place of one the server had.
    func wasVacated(_ relativePath: String) -> Bool {
        let key = Self.key(relativePath)
        return domainDefaults.changeVacatedPaths { places in
            guard let expiry = places[key], expiry > Date() else { return false }
            // A creation that fails is asked again.
            places[key] = Date() + Self.vacatedLifetime
            return true
        }
    }

    /// An ignored pattern has just kept an item from being uploaded.
    ///
    /// - Parameter date: For a creation, the date of what is offered. macOS offers an excluded item again after each connection, and only the first offer says anything about a save.
    func noteKeptBack(_ relativePath: String, ignoredFiles: IgnoredFilesMatcher?, offeredWithDate date: Date?? = nil) {
        let key = Self.key(relativePath)
        let name = (key as NSString).lastPathComponent
        // Apps and the Finder create hidden and owner files all the time, and their names say nothing about a save, unless the user names them in a pattern.
        guard ignoredFiles?.isOwn(relativePath) == true || !name.hasPrefix(".") && !name.hasPrefix("~$") else { return }
        if let date {
            let offer = key + "/" + String(Int(date?.timeIntervalSince1970 ?? 0))
            let isRepeated = domainDefaults.changeKeptBackOffers { offers in
                guard !offers.contains(offer) else { return true }
                offers = Array((offers + [offer]).suffix(2000))
                return false
            }
            guard !isRepeated else { return }
        }
        domainDefaults.changeKeptBackNames { names in
            names = names.filter { $0.value > Date() }
            names[name] = Date() + Self.keptBackLifetime
        }
    }

    /// The names of the item, or of what the folder holds, under which something was just kept back.
    func keptBackNames(for item: SendableItemMetadata, ignoredFiles: IgnoredFilesMatcher?) -> [String: Date] {
        let names = domainDefaults.keptBackNames.filter { $0.value > Date() }
        let own = ignoredPaths(of: item, ignoredFiles: ignoredFiles).map { (Self.key($0) as NSString).lastPathComponent }
        return names.filter { own.contains($0.key) }
    }

    /// Each name answers once, so that deleting again deletes. A name noted again meanwhile stays.
    func forgetKeptBack(_ answered: [String: Date]) {
        domainDefaults.changeKeptBackNames { names in
            for (name, expiry) in answered where names[name] == expiry {
                names[name] = nil
            }
        }
    }

    /// macOS asks for these by the identifiers of their folders, which the database does not have.
    func noteKeptBackFolder(_ identifier: String) {
        domainDefaults.changeKeptBackFolders { folders in
            folders.removeAll { $0 == identifier }
            folders = Array((folders + [identifier]).suffix(500))
        }
    }

    func isKeptBackFolder(_ identifier: String) -> Bool {
        domainDefaults.keptBackFolders.contains(identifier)
    }

    func forgetIgnoredPlaces() {
        domainDefaults.changeVacatedPaths { $0 = [:] }
        domainDefaults.changeKeptBackNames { $0 = [:] }
        domainDefaults.changeKeptBackFolders { $0 = [] }
        domainDefaults.changeKeptBackOffers { $0 = [] }
    }

    /// The paths of the item and of what the folder holds which the server has under an ignored name.
    private func ignoredPaths(of item: SendableItemMetadata, ignoredFiles: IgnoredFilesMatcher?) -> [String] {
        guard let ignoredFiles, item.isOnServer else { return [] }
        let items = [item] + (item.directory ? childItems(directoryMetadata: item).filter { !$0.deleted && $0.isOnServer } : [])
        return items.compactMap { account.filesRootRelativePath(for: $0.remotePath()) }.filter { ignoredFiles.isExcluded($0) }
    }

    private static func key(_ path: String) -> String {
        String(path.trimmingPrefix("/")).precomposedStringWithCanonicalMapping.lowercased()
    }
}

extension IgnoredFilesMatcher {
    /// Whether a new item at this path stays on this Mac: its name is ignored, and it does not take the place of an item of the server.
    func keepsBack(_ relativePath: String, in dbManager: FilesDatabaseManager) -> Bool {
        isExcluded(relativePath) && !dbManager.wasVacated(relativePath)
    }
}
