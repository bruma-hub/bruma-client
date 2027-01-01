//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

extension Item {
    ///
    /// The answer to creating an item in the Trash, or in a folder there, that macOS has no contents of. Nil for anything else, also for a folder, a symbolic link and an empty file.
    ///
    /// It must never be `excludedFromSync`: macOS then downloads the file before anything else, and repeats that without a pause when nobody has the contents.
    ///
    static func answerInTrashWithoutContents(
        to itemTemplate: NSFileProviderItem, contents url: URL?, options: NSFileProviderCreateItemOptions
    ) -> (Item?, Error?)? {
        guard url == nil, itemTemplate.contentType != .symbolicLink, itemTemplate.contentType?.conforms(to: .directory) != true else { return nil }
        guard options.contains(.mayAlreadyExist), itemTemplate.contentType != nil else {
            // Only an offered file is known to have no contents here, and an item of unknown type can be a folder. macOS deletes what gets no item.
            return (nil, ErrorPolicy.error(for: .missingContents))
        }
        // macOS removes the empty entry. What the server has in its trash stays there.
        return (nil, nil)
    }
}
