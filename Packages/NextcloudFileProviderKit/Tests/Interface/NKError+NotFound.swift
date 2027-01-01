//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit

public extension NKError {
    /// The body of the server's reply about an item it does not have.
    static let notFoundBody = Data(#"<?xml version="1.0" encoding="utf-8"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>Sabre\DAV\Exception\NotFound</s:exception></d:error>"#.utf8)

    /// The server's own reply about an item it does not have. A 404 without its body could come from a proxy.
    static let notFoundOnServer = NKError(statusCode: 404, fallbackDescription: "Not Found", responseData: notFoundBody)
}
