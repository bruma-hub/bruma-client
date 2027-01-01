//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

extension NKTrash {
    static let versionPrefix = "trash-"

    func isEntry(of item: some ItemMetadata) -> Bool {
        if !ocId.isEmpty, ocId == item.ocId {
            return true
        }
        return item.isNamed(byFileId: fileId) && (!item.fileId.isEmpty || item.trashbinOriginalLocation == trashbinOriginalLocation)
    }

    func toItemMetadata(account: Account) -> SendableItemMetadata {
        SendableItemMetadata(
            ocId: ocId,
            account: account.ncKitAccount,
            classFile: classFile,
            contentType: contentType,
            creationDate: Date(), // Default as not set in original code
            date: date,
            directory: directory,
            e2eEncrypted: false, // Default as not set in original code
            etag: "", // Placeholder as not set in original code
            // The trash lists no version. The deletion time tells this one from those before it.
            fileProviderContentVersion: Self.versionPrefix + "\(Int(trashbinDeletionTime.timeIntervalSince1970))",
            fileId: fileId,
            fileName: fileName,
            fileNameView: trashbinFileName,
            hasPreview: hasPreview,
            iconName: iconName,
            mountType: "", // Placeholder as not set in original code
            ownerId: "", // Placeholder as not set in original code
            ownerDisplayName: "", // Placeholder as not set in original code
            path: "", // Placeholder as not set in original code
            serverUrl: account.trashUrl,
            sharePermissionsCollaborationServices: 0, // Default as not set in original code
            sharePermissionsCloudMesh: [], // Default as not set in original code
            size: size,
            uploaded: true,
            trashbinFileName: trashbinFileName,
            trashbinOriginalLocation: trashbinOriginalLocation,
            trashbinDeletionTime: trashbinDeletionTime,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id
        )
    }
}
