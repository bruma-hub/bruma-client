//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit
import NextcloudShareWire
import OSLog

class FPUIExtensionServiceSource: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, FPUIExtensionService {
    let listener = NSXPCListener.anonymous()
    let logger: FileProviderLogger
    let serviceName = fpUiExtensionServiceName
    let fpExtension: FileProviderExtension
    /// Called when a request has to wait until the account is set up.
    var onWaitingForAccount: @Sendable () -> Void = {}

    var isRestricted: Bool {
        true
    }

    init(fpExtension: FileProviderExtension) {
        logger = FileProviderLogger(category: "FPUIExtensionServiceSource", log: fpExtension.log)
        logger.debug("Instantiating service source.")
        self.fpExtension = fpExtension
        super.init()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        try listener.setConnectionCodeSigningRequirement(fpExtension.clientCodeRequirement())
        listener.delegate = self
        listener.resume()
        return listener.endpoint
    }

    func listener(
        _: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: FPUIExtensionService.self)
        newConnection.exportedObject = self
        newConnection.resume()
        return true
    }

    // MARK: - FPUIExtensionService protocol methods

    func authenticate() async -> NSError? {
        logger.info("Authenticating.")

        guard let user = fpExtension.config.user, let userId = fpExtension.config.userId, let serverUrl = fpExtension.config.serverUrl, let password = fpExtension.keychain.getPassword(for: user) else {
            logger.error("Cannot authenticate because account information is missing.", [.domain: fpExtension.domain.identifier.rawValue])
            return NSError(.missingAccountInformation)
        }

        return await withCheckedContinuation { continuation in
            fpExtension.setupDomainAccount(user: user, userId: userId, serverUrl: serverUrl, password: password) { error in
                continuation.resume(returning: error)
            }
        }
    }

    func userAgent() async -> NSString? {
        guard let account = fpExtension.ncAccount?.ncKitAccount else {
            return nil
        }

        let nkSession = fpExtension.ncKit.nkCommonInstance.nksessions.session(forAccount: account)
        return nkSession?.userAgent as NSString?
    }

    func itemServerPath(identifier: NSFileProviderItemIdentifier) async -> NSString? {
        let rawIdentifier = identifier.rawValue
        logger.info("Fetching shares for item \(rawIdentifier)")

        guard let baseUrl = fpExtension.ncAccount?.davFilesUrl else {
            logger.error("Could not fetch shares as ncAccount on parent extension is nil")
            return nil
        }

        guard let account = fpExtension.ncAccount?.ncKitAccount else {
            logger.error("Could not fetch ncKitAccount on parent extension")
            return nil
        }
        guard let dbManager = fpExtension.dbManager else {
            logger.error("Could not get db manager for \(account)")
            return nil
        }
        guard let item = dbManager.itemMetadataForRemoteAction(identifier) else {
            logger.error("No item \(rawIdentifier) in db, no shares.")
            return nil
        }

        let completePath = item.serverUrl + "/" + item.fileName
        return completePath.replacingOccurrences(of: baseUrl, with: "") as NSString
    }

    /// Bruma shows its own sheet in every case.
    func presentUnifiedSharingDialog(identifier _: NSFileProviderItemIdentifier, localPath _: NSString) async -> Bool {
        false
    }

    // MARK: - Shares

    /// An item which may be shared, and what the requests about its shares need.
    private struct Shareable {
        var item: SendableItemMetadata
        var path: String
        var account: Account
        var requests: ShareRequests

        var permissions: Int { ShareRules.itemPermissions(item.permissions.uppercased()) }
    }

    /// Waits for the account, because the sheet can ask an extension that macOS has only just started.
    private func shareableItem(_ identifier: NSFileProviderItemIdentifier) async throws -> Shareable {
        // A blocked extension gets no account to wait for.
        guard !fpExtension.blockSync else { throw CommandRefusal.unreachable }

        let account = try await fpExtension.awaitAccount(onWaiting: onWaitingForAccount)

        guard let database = fpExtension.usableDatabase else {
            throw CommandRefusal.unreachable
        }

        guard identifier != .rootContainer, identifier != .trashContainer,
              let item = database.itemMetadataForRemoteAction(identifier), item.uploaded
        else {
            logger.error("A request about shares named an item which is not known as synced.")
            throw CommandRefusal.unknownItem
        }

        guard !item.isTrashed, !item.isLockFileOfLocalOrigin,
              item.permissions.uppercased().contains("R"),
              let path = account.filesRootRelativePath(for: item.remotePath(), sourceMetadata: item)
        else {
            throw CommandRefusal.refused
        }

        let requests = ShareRequests(remote: fpExtension.remote, account: account, log: fpExtension.log)
        return Shareable(item: item, path: "/" + path, account: account, requests: requests)
    }

    /// `nil` for a server without sharing.
    private func sharingCapabilities(_ account: Account) async throws -> FilesSharing? {
        let (_, capabilities, _, error) = await fpExtension.remote.currentCapabilities(account: account)

        // A refused sign-in must not read as an unreachable server.
        guard let capabilities else { throw CommandRefusal.of(error) }

        return capabilities.filesSharing
    }

    /// A share of the item which the account's user created.
    private func ownShare(_ id: String, of shareable: Shareable) async throws -> ListedShare {
        guard let share = try await shareable.requests.shares(of: shareable.path).managed.first(where: { $0.summary.id == id }), share.summary.isMine else {
            throw CommandRefusal.refused
        }

        return share
    }

    func sheetInfo(identifier: NSFileProviderItemIdentifier) async throws -> Data {
        let shareable = try await shareableItem(identifier)
        let sharing = try await sharingCapabilities(shareable.account)
        let link = sharing?.publicLink
        let canEdit = ShareRules.canEdit(shareable.permissions)
        let others = sharing?.apiEnabled == true ? try await shareable.requests.shares(of: shareable.path).others : 0

        return try JSONEncoder().encode(ShareSheetInfo(
            name: shareable.item.fileName,
            isFolder: shareable.item.directory,
            canShare: sharing?.apiEnabled == true,
            linkAllowed: link?.enabled == true,
            editingAllowed: canEdit,
            passwordEnforced: link?.passwordEnforced == true,
            expiryEnforced: link?.expireDateEnforced == true,
            expiryDays: link?.expireDateEnforced == true ? link?.expireDateDays : nil,
            minimumSearchLength: sharing?.sharee?.minSearchStringLength ?? 0,
            linkEditingAllowed: canEdit && (!shareable.item.directory || link?.allowUpload == true),
            otherShares: others,
            newShareAllowsEditing: canEdit && ShareRules.newSharesAllowEditing(defaults: sharing?.defaultPermissions ?? 0),
            browserLink: shareable.item.fileId.isEmpty ? nil : shareable.account.serverUrl + "/index.php/f/" + shareable.item.fileId
        ))
    }

    func shares(identifier: NSFileProviderItemIdentifier) async throws -> Data {
        let shareable = try await shareableItem(identifier)
        return try await JSONEncoder().encode(shareable.requests.shares(of: shareable.path).managed.map(\.summary))
    }

    func searchSharees(identifier: NSFileProviderItemIdentifier, text: String) async throws -> Data {
        let shareable = try await shareableItem(identifier)
        return try await JSONEncoder().encode(shareable.requests.sharees(matching: text, isFolder: shareable.item.directory))
    }

    func create(identifier: NSFileProviderItemIdentifier, draft: Data) async throws -> Data {
        let shareable = try await shareableItem(identifier)
        let wanted = try JSONDecoder().decode(ShareDraft.self, from: draft)

        let permissions = if wanted.kind == .link {
            ShareRules.linkPermissions(allowsEditing: wanted.allowsEditing, item: shareable.permissions, isFolder: shareable.item.directory)
        } else {
            try await ShareRules.newRecipientPermissions(
                defaults: sharingCapabilities(shareable.account)?.defaultPermissions ?? 0, allowsEditing: wanted.allowsEditing,
                item: shareable.permissions, isFolder: shareable.item.directory
            )
        }

        return try await JSONEncoder().encode(shareable.requests.create(wanted, of: shareable.path, permissions: permissions))
    }

    func update(identifier: NSFileProviderItemIdentifier, change: Data) async throws {
        let shareable = try await shareableItem(identifier)
        let wanted = try JSONDecoder().decode(ShareChange.self, from: change)
        let share = try await ownShare(wanted.id, of: shareable)
        guard wanted.allowsEditing == nil || share.summary.canChangeEditing else {
            throw CommandRefusal.refused
        }

        let permissions = wanted.allowsEditing.map {
            ShareRules.changedPermissions(share.permissions, allowsEditing: $0, item: shareable.permissions, isFolder: shareable.item.directory)
        }

        try await shareable.requests.update(wanted.id, permissions: permissions, password: wanted.password, expiry: wanted.expiry)
    }

    func delete(identifier: NSFileProviderItemIdentifier, shareID: String) async throws {
        let shareable = try await shareableItem(identifier)
        _ = try await ownShare(shareID, of: shareable)
        try await shareable.requests.delete(shareID)
    }
}
