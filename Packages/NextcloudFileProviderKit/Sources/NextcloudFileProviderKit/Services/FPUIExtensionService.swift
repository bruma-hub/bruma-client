//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import NextcloudKit

///
/// The descriptive identifier for the service exposed at certain locations.
///
/// This does not need to be branded because it is scoped by the app-specific file provider domains in the file system already.
///
public let fpUiExtensionServiceName = NSFileProviderServiceName("com.nextcloud.desktopclient.FPUIExtensionService")

///
/// The requirements of the service exposed and dedicated to the file provider user interface extension.
///
@objc public protocol FPUIExtensionService {
    ///
    /// Request (re)authentication with the available credentials.
    ///
    /// - Returns: An error in case of failure, otherwise `nil`.
    ///
    func authenticate() async -> NSError?

    ///
    /// Fetch the user agent used by the underlying NextcloudKit.
    ///
    func userAgent() async -> NSString?

    ///
    /// Get a server URL for the given local file provider item.
    ///
    func itemServerPath(identifier: NSFileProviderItemIdentifier) async -> NSString?

    ///
    /// Present the unified sharing dialog for the given local file provider item when supported.
    ///
    /// - Returns: `true` when the request was handed to the main app, otherwise `false` so the caller can use the legacy sharing interface.
    ///
    func presentUnifiedSharingDialog(identifier: NSFileProviderItemIdentifier, localPath: NSString) async -> Bool

    /// What the Share sheet shows about the item, as a `ShareSheetInfo` of `NextcloudShareWire`.
    func sheetInfo(identifier: NSFileProviderItemIdentifier) async throws -> Data

    /// The shares of the item, as `[ShareSummary]`.
    func shares(identifier: NSFileProviderItemIdentifier) async throws -> Data

    /// The people and groups the item can be shared with, as `[Sharee]`.
    func searchSharees(identifier: NSFileProviderItemIdentifier, text: String) async throws -> Data

    /// Share the item as a `ShareDraft` says. Returns the new `ShareSummary`.
    func create(identifier: NSFileProviderItemIdentifier, draft: Data) async throws -> Data

    /// Change one of the account's shares of the item as a `ShareChange` says.
    func update(identifier: NSFileProviderItemIdentifier, change: Data) async throws

    func delete(identifier: NSFileProviderItemIdentifier, shareID: String) async throws
}
