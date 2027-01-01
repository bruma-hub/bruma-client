//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

/// What somebody deleted on the server while an item was changed on this Mac.
enum DeletedOnServer: Int {
    case item = 1
    /// The folder of the item, and the item with it.
    case folder = 2

    var situation: QuestionSituation {
        switch self {
            case .item: .fileDeletedThere
            case .folder: .folderDeletedThere
        }
    }

    var description: String {
        switch self {
            case .item: String(localized: "This item was deleted on the server. Your changes are only on this Mac.", bundle: .module)
            case .folder: String(localized: "The folder of this item was deleted on the server. Your changes are only on this Mac.", bundle: .module)
        }
    }
}

/// What the server has in place of an item that could not be uploaded.
enum ServerFinding: Equatable {
    case deleted(DeletedOnServer)
    /// The item is gone, and another one has its name.
    case replaced
    /// The server has the item, at its path or in another place.
    case there
    /// The server never had the item, and its folder is there. It can be uploaded, and is never back.
    case available
    /// A request failed, or its answer does not tell. Nothing follows from it.
    case unknown

    enum Place: Equatable {
        case free
        case taken(byItem: Bool)
        case unknown
    }

    enum Search {
        case found, missing, unknown
        /// The server never had the item, so only its folder can be deleted.
        case new
    }

    ///
    /// Asks only for what is needed.
    ///
    /// - Parameters:
    ///   - place: What is at the path of the item.
    ///   - item: The search for the item in the whole account.
    ///   - folderPlace: What is at the path of its folder.
    ///   - folder: The search for the folder. One that was only moved is reported by the next search for changes.
    ///
    static func finding(place: Place, item: () async -> Search, folderPlace: () async -> Place, folder: () async -> Search) async -> ServerFinding {
        switch place {
            case .unknown: return .unknown
            case .taken(byItem: true): return .there
            case .free, .taken(byItem: false): break
        }
        let item = await item()
        switch item {
            case .unknown: return .unknown
            case .found: return .there
            case .missing, .new: break
        }
        guard place == .free else { return .replaced }
        switch await folderPlace() {
            case .unknown: return .unknown
            case .taken: return item == .new ? .available : .deleted(.item)
            case .free: return await folder() == .missing ? .deleted(.folder) : .unknown
        }
    }
}

/// Looks on the server for an item and its folder.
struct ServerLook {
    let account: Account
    let remoteInterface: any RemoteInterface
    let dbManager: FilesDatabaseManager
    let progress: Progress
    let log: any FileProviderLogging

    ///
    /// - Parameters:
    ///   - identifier: Nil if the server never had the item.
    ///   - fileId: The file ID, if it is known.
    ///   - path: Where the server had the item, if that is not where it belongs now.
    ///   - destination: Where it belongs now.
    ///
    func find(_ identifier: String?, fileId: String = "", at path: String? = nil, destination: ModificationRequest.Destination) async -> ServerFinding {
        var place = ServerFinding.Place.free
        if let path, path != destination.remotePath {
            place = await self.place(at: path, of: identifier)
        }
        if place == .free || place == .taken(byItem: false) {
            place = await self.place(at: destination.remotePath, of: identifier)
        }
        let folder = destination.parent
        return await ServerFinding.finding(
            place: place,
            item: { if let identifier { await search(for: identifier, fileId: fileId) } else { .new } },
            folderPlace: { folder == .rootContainer ? .taken(byItem: true) : await self.place(at: destination.folderPath, of: folder.rawValue) },
            folder: { await search(for: folder.rawValue) }
        )
    }

    private func place(at path: String, of identifier: String?) async -> ServerFinding.Place {
        guard !isCancelled else { return .unknown }
        return switch await remoteInterface.uploadDestination(at: path, account: account, taskHandler: { _ in }) {
            case .failure: .unknown
            case .success(nil): .free
            case let .success(existing?): .taken(byItem: existing.metadata.ocId == identifier)
        }
    }

    private func search(for identifier: String, fileId: String = "") async -> ServerFinding.Search {
        if !fileId.isEmpty {
            let root = Item.rootContainer(account: account, remoteInterface: remoteInterface, dbManager: dbManager, remoteSupportsTrash: false, log: log)
            let result = await NetworkOperationCancellation(log: log).run(progress: progress) { await root.searchServer(forFileId: fileId, cancellation: $0) }
            return switch result {
                case .found: .found
                case .missing: .missing
                case .undecided: .unknown
            }
        }
        let lookup = try? await Item.lookUpOnServer(.init(identifier), account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log)
        return switch lookup {
            case .found: .found
            case .missing: .missing
            case .notFromServer: Item.hasFormOfServer(.init(identifier)) ? .unknown : .new
            case nil: .unknown
        }
    }

    private var isCancelled: Bool { progress.isCancelled || Task.isCancelled }
}
