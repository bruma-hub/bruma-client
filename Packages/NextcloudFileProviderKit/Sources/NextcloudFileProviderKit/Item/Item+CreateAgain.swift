//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import UniformTypeIdentifiers

/// Creating an item where somebody deleted something on the server.
extension Item {
    ///
    /// Create an item, unless that would bring back what was deleted on the server. Then it waits for the user.
    ///
    /// macOS offers a file as a new one, too, if the server deleted it while it was changed here.
    ///
    /// - Parameter isEdit: Whether macOS offered it as the change of a file the server no longer has.
    ///
    static func createUnlessDeletedOnServer(
        isEdit: Bool,
        basedOn itemTemplate: NSFileProviderItem,
        contents: URL?,
        options: NSFileProviderCreateItemOptions,
        domain: NSFileProviderDomain?,
        account: Account,
        remoteInterface: RemoteInterface,
        ignoredFiles: IgnoredFilesMatcher,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        var template = itemTemplate
        let isOfEditedFile = isEdit || options.contains(.deletionConflicted)
        let identifier = itemTemplate.itemIdentifier
        // The list only keeps new items from being uploaded. Excluded, an edit of a file the server had is in no list, and after a restart macOS offers it as any new file.
        let ignoredFiles = isOfEditedFile && hasFormOfServer(identifier) ? nil : ignoredFiles
        let destination = destination(of: itemTemplate, account: account, dbManager: dbManager)
        let look = ServerLook(account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log)
        func answer(to finding: ServerFinding) -> (any Error)? {
            guard case let .deleted(what) = finding else { return nil }
            logger.info("Asking what to do with an item that was deleted on the server, or whose folder was.", [.item: identifier, .name: itemTemplate.filename])
            return ErrorPolicy.error(for: .deletedOnServer(what))
        }

        do {
            if let destination {
                // An edit macOS did not offer as a new file was compared with an earlier upload before.
                if isOfEditedFile, !isEdit,
                   let uploaded = try await uploadOfRetiredItem(
                       itemTemplate, contents: contents, looksOnServer: false, account: account, remoteInterface: remoteInterface, domain: domain, dbManager: dbManager, appProxy: appProxy,
                       progress: progress, log: log
                   )
                {
                    return (uploaded, nil)
                }
                let isAllowed = try dbManager.mayUploadAgain(identifier.rawValue)
                if isAllowed || isOfEditedFile, !staysOnThisMac(itemTemplate, at: destination, account: account, ignoredFiles: ignoredFiles, dbManager: dbManager) {
                    let finding = await look.find(isOfEditedFile ? identifier.rawValue : nil, destination: destination)
                    if finding == .unknown { throw uploadVerificationRetryError(progress: progress) }
                    if !isAllowed, let answer = answer(to: finding) { throw answer }
                    if let contents, finding == .there || finding == .replaced {
                        let file = OfferedFile(template: itemTemplate, contents: contents, destination: destination, domain: domain, appProxy: appProxy, progress: progress, look: look)
                        let kept = finding == .replaced ? try await file.keptBesideReplacement() : isOfEditedFile ? try await file.keptBesideItself() : nil
                        if let kept { return (kept, nil) }
                    }
                }
                if isAllowed {
                    let folder = try await FolderCreation(account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, log: log)
                        .folder(destination.parent, at: destination.folderPath)
                    template = TemplateInFolder(itemTemplate, folder)
                }
            }
        } catch {
            return (nil, error)
        }

        let (item, failure) = await create(
            basedOn: template,
            contents: contents,
            options: options,
            domain: domain,
            account: account,
            remoteInterface: remoteInterface,
            ignoredFiles: ignoredFiles,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy,
            log: log
        )
        // Without contents there is nothing that could be lost.
        let holdsSomething = contents != nil || itemTemplate.contentType?.conforms(to: .directory) == true
        guard let failure, let destination, holdsSomething, canMeanMissingFolder(failure), !progress.isCancelled else { return (item, failure) }
        guard let question = await answer(to: look.find(nil, destination: destination)) else { return (item, failure) }
        guard !staysOnThisMac(itemTemplate, at: destination, account: account, ignoredFiles: ignoredFiles, dbManager: dbManager) else { return (nil, NSFileProviderError(.excludedFromSync)) }
        return (item, question)
    }

    /// Never uploaded, so nobody has to decide about it.
    private static func staysOnThisMac(_ template: NSFileProviderItem, at place: ModificationRequest.Destination, account: Account, ignoredFiles: IgnoredFilesMatcher?, dbManager: FilesDatabaseManager) -> Bool {
        let isIgnored = account.filesRootRelativePath(for: place.remotePath).map { ignoredFiles?.keepsBack("/" + $0, in: dbManager) ?? false } ?? false
        return isIgnored || isLockFileName(template.filename) || template.isBundleOrPackage || template.contentType == .symbolicLink
    }

    /// Nil in the Trash, and in a folder the database does not know. macOS creates such a folder again first, which asks about the folder.
    private static func destination(of template: NSFileProviderItem, account: Account, dbManager: FilesDatabaseManager) -> ModificationRequest.Destination? {
        let parent = template.parentItemIdentifier
        guard parent != .trashContainer else { return nil }
        guard parent != .rootContainer else { return .init(parent: parent, folderPath: account.davFilesUrl, name: template.filename) }
        guard let folder = dbManager.directoryMetadata(ocId: parent.rawValue), !folder.isTrashed, !folder.isAtHoldingPath else { return nil }
        return .init(parent: parent, folderPath: folder.remotePath(), name: template.filename)
    }

    private static func canMeanMissingFolder(_ failure: any Error) -> Bool {
        [.failed(.temporary), .failed(.folderMissing)].contains(ErrorPolicy.answer(with: failure, to: .init(kind: .create, item: .rootContainer)))
    }
}

/// A file macOS offered as a new one, while the server has something else in its place or the file itself.
private struct OfferedFile {
    let template: NSFileProviderItem
    let contents: URL
    let destination: ModificationRequest.Destination
    let domain: NSFileProviderDomain?
    let appProxy: (any AppProtocol)?
    let progress: Progress
    let look: ServerLook

    /// The file that was edited is back. Which version the edit was based on is not known, so both are kept.
    func keptBesideItself() async throws -> Item? {
        let identifier = template.itemIdentifier
        let lookup = try await Item.lookUpOnServer(identifier, account: look.account, remoteInterface: look.remoteInterface, dbManager: look.dbManager, progress: progress, log: look.log)
        var listed: SendableItemMetadata
        switch lookup {
            case let .found(file): listed = file
            // Deleted since the look that found it. The next one asks.
            case .missing: throw Item.uploadVerificationRetryError(progress: progress)
            // macOS made the identifier of a new file.
            case .notFromServer: return nil
        }
        try await Item.requireRecorded(.init(listed.ocId), includingDeleted: true, account: look.account, remoteInterface: look.remoteInterface, dbManager: look.dbManager, progress: progress, log: look.log)
        guard let folder = look.dbManager.parentItemIdentifierFromMetadata(listed) else { throw Item.uploadVerificationRetryError(progress: progress) }
        let kept = try await keep(beside: listed, in: folder, inPlaceOf: nil)
        // The edit waited in this row, and the server has it now, in this file or beside it.
        listed.downloaded = kept.itemIdentifier == identifier
        look.dbManager.addItemMetadata(listed)
        return kept
    }

    func keptBesideReplacement() async throws -> Item? {
        guard case let .success(found?) = await look.remoteInterface.uploadDestination(at: destination.remotePath, account: look.account, taskHandler: { _ in }) else {
            throw Item.uploadVerificationRetryError(progress: progress)
        }
        guard !found.metadata.directory else { return nil }
        return try await keep(beside: found.metadata, listing: found.responseBody, in: destination.parent, inPlaceOf: look.dbManager.itemMetadata(template.itemIdentifier))
    }

    private func keep(beside file: SendableItemMetadata, listing: Data? = nil, in folder: NSFileProviderItemIdentifier, inPlaceOf row: SendableItemMetadata?) async throws -> Item {
        guard let digest = try? Item.uploadDigest(at: contents, isCancelled: { progress.isCancelled || Task.isCancelled }).digest else { throw Item.uploadVerificationRetryError(progress: progress) }
        let context = ModificationContext(
            ignoredFiles: nil, domain: domain, forcedChunkSize: nil, progress: progress, dbManager: look.dbManager, appProxy: appProxy,
            locateItem: nil, requestContents: nil, requestItem: nil, exclusionMarkerWriter: nil
        )
        let item = await Item(
            metadata: file, parentItemIdentifier: folder, account: look.account, remoteInterface: look.remoteInterface, dbManager: look.dbManager,
            displayFileActions: Item.typeHasApplicableContextMenuItems(account: look.account, remoteInterface: look.remoteInterface, candidate: file.contentType),
            remoteSupportsTrash: look.dbManager.offersTrash(on: look.remoteInterface), log: look.log
        )
        return try await item.keepingBeside(contents, digest: digest, listing: listing, inPlaceOf: row, for: template, in: context)
    }
}

/// What macOS offered, in the folder that was created again for it.
private final class TemplateInFolder: NSObject, NSFileProviderItem {
    private let template: NSFileProviderItem
    let parentItemIdentifier: NSFileProviderItemIdentifier

    init(_ template: NSFileProviderItem, _ folder: NSFileProviderItemIdentifier) {
        self.template = template
        parentItemIdentifier = folder
    }

    var itemIdentifier: NSFileProviderItemIdentifier { template.itemIdentifier }
    var filename: String { template.filename }
    var contentType: UTType { template.contentType ?? .data }
    var creationDate: Date? { template.creationDate ?? nil }
    var contentModificationDate: Date? { template.contentModificationDate ?? nil }
    var documentSize: NSNumber? { template.documentSize ?? nil }
}
