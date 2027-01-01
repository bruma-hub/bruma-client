//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
import NextcloudKit
@testable import NextcloudFileProviderKit

/// Rows and listed items for rules which need no database.
enum RuleFixture {
    static let account = DatabaseTestSuites.account
    static let readStart = Date(timeIntervalSinceReferenceDate: 2000)
    static let beforeRead = Date(timeIntervalSinceReferenceDate: 1000)
    static let afterRead = Date(timeIntervalSinceReferenceDate: 3000)
    static let folderUrl = account.davFilesUrl + "/Folder"

    static func transfers() -> TransferOwnership {
        TransferOwnership(storeIdentity: UUID().uuidString)
    }

    static func rules(transfers: TransferOwnership = transfers()) -> ListingRules {
        ListingRules(transfers: transfers, ownLocks: OwnLocks())
    }

    static func item(
        _ ocId: String,
        name: String? = nil,
        in serverUrl: String = folderUrl,
        etag: String = "v1",
        directory: Bool = false,
        syncTime: Date = beforeRead,
        status: Status = .normal,
        uploaded: Bool = true,
        session: String? = nil
    ) -> SendableItemMetadata {
        var item = DatabaseTestSuites.makeFile(ocId: ocId, fileName: name ?? ocId, serverUrl: serverUrl)
        item.creationDate = beforeRead
        item.date = beforeRead
        item.etag = etag
        item.directory = directory
        item.syncTime = syncTime
        item.status = status.rawValue
        item.uploaded = uploaded
        item.session = session
        return item
    }

    static let folder = item("folder", name: "Folder", in: account.davFilesUrl, directory: true)

    static func row(_ item: SendableItemMetadata, _ change: (inout ItemMetadataRecord) -> Void = { _ in }) -> ItemMetadataRecord {
        var row = ItemMetadataRecord(item)
        change(&row)
        return row
    }
}
