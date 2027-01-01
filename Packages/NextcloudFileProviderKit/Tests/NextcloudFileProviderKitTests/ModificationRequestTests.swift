//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import Testing
import UniformTypeIdentifiers

/// What a request is, without a database or a server.
@Suite("Modification requests")
struct ModificationRequestTests {
    private static let account = RuleFixture.account
    private static let folderID = NSFileProviderItemIdentifier("folder")
    private static let otherFolderID = NSFileProviderItemIdentifier("other")
    private static let edit = URL(filePath: "/edit")
    private static let trashedFolder = folder("other", in: account.trashUrl)

    private static func folder(_ name: String, in serverUrl: String = RuleFixture.folderUrl) -> SendableItemMetadata {
        var folder = RuleFixture.item(name, in: serverUrl, directory: true)
        folder.contentType = "httpd/unix-directory"
        return folder
    }

    private func request(
        for stored: SendableItemMetadata,
        in storedParent: NSFileProviderItemIdentifier = folderID,
        _ fields: NSFileProviderItemFields,
        name: String? = nil,
        to parent: NSFileProviderItemIdentifier? = nil,
        targetFolder: SendableItemMetadata? = nil,
        identifiedAs identifier: String? = nil,
        contents: URL? = edit,
        base: Data = Data("v1".utf8),
        storedMetadataVersion: Data = Data(),
        options: NSFileProviderModifyItemOptions = []
    ) -> ModificationRequest {
        ModificationRequest(
            stored: stored,
            storedParent: storedParent,
            storedMetadataVersion: storedMetadataVersion,
            target: ItemTemplate(identifier ?? stored.ocId, name ?? stored.fileName, in: parent ?? storedParent, contentType: stored.directory ? .folder : .plainText),
            targetFolder: targetFolder,
            changedFields: fields,
            contents: contents,
            baseVersion: .init(contentVersion: base, metadataVersion: Data()),
            options: options
        )
    }

    private func kind(_ request: ModificationRequest, isIgnored: Bool = false, isExcludedFromSync: Bool = false) -> ModificationRequest.Kind {
        request.kind(isIgnored: isIgnored, isExcludedFromSync: isExcludedFromSync)
    }

    // MARK: - Kinds

    private static let packageFields: [NSFileProviderItemFields] = [.contents, .filename, .parentItemIdentifier, .contentModificationDate]

    @Test(arguments: packageFields)
    func aChangedPackageIsNotForTheServer(fields: NSFileProviderItemFields) {
        let package = Self.folder("Doc.rtfd")
        #expect(kind(request(for: package, fields)) == .packageChange)
        #expect(kind(request(for: package, .lastUsedDate)) == .serverItemChange)
    }

    @Test func aPackageGoesToTheTrashAndBackOnlyWithoutLocalChanges() {
        let package = Self.folder("Doc.rtfd")
        let trashed = Self.folder("Doc.rtfd", in: Self.account.trashUrl)
        let toTrash = request(for: package, [.parentItemIdentifier, .filename], to: .trashContainer)

        #expect(kind(toTrash) == .serverItemChange)
        #expect(kind(toTrash, isExcludedFromSync: true) == .packageChange)
        #expect(kind(request(for: trashed, in: .trashContainer, .parentItemIdentifier, to: Self.folderID)) == .serverItemChange)
        #expect(kind(request(for: trashed, in: .trashContainer, .filename, name: "Other.rtfd")) == .serverItemChange)
        #expect(kind(request(for: package, .filename, name: "Other.rtfd")) == .packageChange)
        for change in [NSFileProviderItemFields.contents, .contentModificationDate] {
            #expect(kind(request(for: package, [.parentItemIdentifier, change], to: .trashContainer)) == .packageChange)
        }
        #expect(kind(request(for: package, .parentItemIdentifier, to: Self.otherFolderID)) == .packageChange)
        #expect(kind(request(for: package, .parentItemIdentifier, to: Self.otherFolderID, targetFolder: Self.trashedFolder)) == .serverItemChange)
        var local = package
        local.etag = ""
        local.uploaded = false
        #expect(kind(request(for: local, .parentItemIdentifier, to: .trashContainer)) == .packageChange)
    }

    @Test func anEditInTheTrashNamesWhatMacOSMustShowThere() {
        let direct = RuleFixture.item("a", in: Self.account.trashUrl)
        let nested = RuleFixture.item("b", in: Self.account.trashUrl + "/Folder")

        #expect(kind(request(for: direct, in: .trashContainer, .contents)) == .editInTrash(places: [.init("a")]))
        #expect(kind(request(for: nested, .contents)) == .editInTrash(places: [Self.folderID]))
        #expect(kind(request(for: nested, [.contents, .parentItemIdentifier], to: .trashContainer)) == .editInTrash(places: [Self.folderID]))
        #expect(kind(request(for: nested, [.contents, .parentItemIdentifier], to: Self.otherFolderID, targetFolder: Self.trashedFolder)) == .editInTrash(places: [Self.folderID, Self.otherFolderID]))
        #expect(kind(request(for: direct, in: .trashContainer, [.contents, .parentItemIdentifier], to: Self.otherFolderID, targetFolder: Self.trashedFolder)) == .editInTrash(places: [.init("a"), Self.otherFolderID]))
        #expect(kind(request(for: nested, [.contents, .parentItemIdentifier], to: .rootContainer)) == .serverItemChange)
        #expect(kind(request(for: nested, .filename)) == .serverItemChange)
    }

    @Test func aConflictCopyIsOnlyUploadedWhereItIs() {
        let copy = RuleFixture.item("copy", etag: "", status: .uploadConflictCopy, uploaded: false)

        #expect(kind(request(for: copy, [.contents, .filename])) == .conflictCopyUpload)
        #expect(kind(request(for: copy, .lastUsedDate)) == .conflictCopyUse)
        #expect(kind(request(for: copy, .filename)) == .unsupportedConflictCopyChange)
        #expect(kind(request(for: copy, .contents, contents: nil)) == .unsupportedConflictCopyChange)
        #expect(kind(request(for: copy, .contents, identifiedAs: "another")) == .unsupportedConflictCopyChange)
        #expect(kind(request(for: copy, .contents), isIgnored: true) == .conflictCopyUpload)
    }

    @Test func onlyWhatTheServerNeverHadIsIgnored() {
        let local = RuleFixture.item("local", etag: "", uploaded: false)
        #expect(kind(request(for: local, .contents), isIgnored: true) == .ignoredItemChange)
        #expect(kind(request(for: RuleFixture.item("known"), .contents), isIgnored: true) == .serverItemChange)
    }

    @Test func aParkedItemWaitsUnlessNothingIsSent() {
        let parked = RuleFixture.item("a", in: RuleFixture.folderUrl + FolderPlacement.holdingNameSeparator + "folder")
        for fields in [NSFileProviderItemFields.contents, .filename, .parentItemIdentifier] {
            #expect(kind(request(for: parked, fields)) == .changeBelowParkedFolder)
        }
        #expect(kind(request(for: parked, .lastUsedDate)) == .serverItemChange)
    }

    @Test func aRequestNamesTheStoredItem() {
        #expect(kind(request(for: RuleFixture.item("a"), .filename, identifiedAs: "b")) == .requestForAnotherItem)
    }

    @Test func aConflictNeedsAnEditOfTheListedVersion() {
        func row(needsRefresh: Bool) -> SendableItemMetadata {
            RuleFixture.item("a", etag: "v2", status: .uploadError, session: UploadRecovery.conflict(needsRefresh: needsRefresh).makeSessionIdentifier())
        }
        let theirs = Data("v2".utf8)

        #expect(kind(request(for: row(needsRefresh: true), .contents, base: theirs)) == .editOfOutdatedVersion)
        #expect(kind(request(for: row(needsRefresh: false), .contents)) == .editOfOutdatedVersion)
        #expect(kind(request(for: row(needsRefresh: false), .contents, base: NSFileProviderItemVersion.beforeFirstSyncComponent)) == .editOfOutdatedVersion)
        #expect(kind(request(for: row(needsRefresh: false), .contents, base: theirs)) == .serverItemChange)
        #expect(kind(request(for: row(needsRefresh: true), .filename)) == .serverItemChange)
    }

    @Test func aRetryOfAnUnconfirmedUploadDoesNotMoveTheItemAgain() {
        let destination = Item.uploadDestination(ItemTemplate("a", "b", in: Self.folderID, contentType: .plainText))
        let stored = RuleFixture.item("a", session: UploadRecovery.editVerification(digest: "digest", destination: destination, baseETag: nil).makeSessionIdentifier())
        let fields: NSFileProviderItemFields = [.contents, .filename, .parentItemIdentifier, .contentModificationDate]
        let newer = Data("newer".utf8)

        #expect(request(for: stored, fields, name: "b", storedMetadataVersion: newer).fields == [.contents, .contentModificationDate])
        #expect(request(for: stored, fields, name: "b").fields == fields, "macOS knows where the item is, and wants it moved again.")
        #expect(request(for: stored, fields, name: "c", storedMetadataVersion: newer).fields == fields)
        #expect(request(for: stored, .filename, name: "b", storedMetadataVersion: newer).fields == .filename)
    }

    // MARK: - Changes on the server

    private func change(_ request: ModificationRequest, in folderPath: String = RuleFixture.folderUrl, isIgnored: Bool = false) -> ModificationRequest.ServerChange {
        let destination = ModificationRequest.Destination(parent: request.destinationParent, folderPath: folderPath, name: request.destinationName)
        return request.serverChange(to: destination, trashPath: Self.account.trashUrl, isIgnored: isIgnored)
    }

    @Test func fieldsSayWhatChanges() {
        let file = RuleFixture.item("a")
        #expect(change(request(for: file, .contents)) == .edit)
        #expect(change(request(for: file, [.contents, .filename])) == .relocation)
        #expect(change(request(for: file, .parentItemIdentifier)) == .relocation)
        #expect(change(request(for: file, [.parentItemIdentifier, .contents], to: .trashContainer), in: Self.account.trashUrl) == .trashing(folder: nil))
        #expect(change(request(for: file, [.parentItemIdentifier, .contents], to: Self.otherFolderID), in: Self.account.trashUrl + "/Other") == .trashing(folder: Self.otherFolderID))
        #expect(change(request(for: file, [.lastUsedDate, .contentModificationDate])) == .nothing)
        #expect(change(request(for: Self.folder("Sub"), .contents)) == .nothing)
    }

    @Test func whatIsNotOnTheServerIsCreatedUnlessItIsIgnored() {
        let local = RuleFixture.item("local", etag: "", uploaded: false)
        var downloaded = local
        downloaded.downloaded = true

        #expect(change(request(for: downloaded, .filename)) == .creation)
        #expect(change(request(for: downloaded, .filename), isIgnored: true) == .moveToIgnoredPlace)
        #expect(change(request(for: RuleFixture.item("known"), .filename), isIgnored: true) == .relocation)
    }

    @available(macOS 26.0, *)
    @Test func aFirstEditIsAConflictOnlyWhenMacOSAsksForOne() {
        let base = NSFileProviderItemVersion.beforeFirstSyncComponent
        #expect(change(request(for: RuleFixture.item("a"), .contents, base: base, options: .failOnConflict)) == .conflictBeforeFirstSync)
        #expect(change(request(for: RuleFixture.item("a"), .contents, base: base)) == .edit)
        #expect(change(request(for: Self.folder("Sub"), .contents, base: base, options: .failOnConflict)) == .nothing)
    }

    @Test func aChangeInTheTrashDependsOnWhatMacOSShowsThere() {
        let trash = Self.account.trashUrl
        let direct = RuleFixture.item("a", in: trash)
        let nested = RuleFixture.item("b", in: trash + "/Folder")

        #expect(change(request(for: direct, in: .trashContainer, .parentItemIdentifier), in: trash) == .changeInTrash(places: []))
        #expect(change(request(for: direct, in: .trashContainer, .filename), in: trash) == .changeInTrash(places: [.init("a")]))
        #expect(change(request(for: direct, in: .trashContainer, .parentItemIdentifier, to: Self.otherFolderID), in: trash + "/Other") == .changeInTrash(places: [.init("a"), Self.otherFolderID]))
        #expect(change(request(for: nested, .filename), in: trash + "/Folder") == .changeInTrash(places: [Self.folderID]))
        #expect(change(request(for: nested, .parentItemIdentifier, to: .trashContainer), in: trash) == .changeInTrash(places: [Self.folderID]))
        #expect(change(request(for: nested, .parentItemIdentifier, to: Self.otherFolderID), in: trash + "/Other") == .changeInTrash(places: [Self.folderID, Self.otherFolderID]))
        #expect(change(request(for: nested, .parentItemIdentifier, to: .rootContainer), in: Self.account.davFilesUrl) == .relocation)
        #expect(change(request(for: direct, in: .trashContainer, [.parentItemIdentifier, .filename], name: "new", to: .rootContainer), in: Self.account.davFilesUrl) == .relocation)
    }

    /// The folder can go to the Trash while the server is asked about the edit. Answered as done, the edit would be lost.
    @Test func anEditOvertakenByTheTrashIsNotDone() {
        let nested = RuleFixture.item("b", in: Self.account.trashUrl + "/Folder")
        #expect(change(request(for: nested, [.contents, .parentItemIdentifier], to: Self.otherFolderID), in: Self.account.trashUrl + "/Other") == .editOvertakenByTrash)
    }

    @Test func aRetryKeepsTheStoredPlaceUnlessMacOSChangesIt() {
        let failed = RuleFixture.item("a", name: "server name", status: .uploadError)
        let retry = request(for: failed, .contents, name: "old name", to: Self.otherFolderID)
        #expect(retry.destinationName == "server name")
        #expect(retry.destinationParent == Self.folderID)

        let move = request(for: failed, [.contents, .filename, .parentItemIdentifier], name: "new name", to: Self.otherFolderID)
        #expect(move.destinationName == "new name")
        #expect(move.destinationParent == Self.otherFolderID)

        let first = request(for: RuleFixture.item("a", name: "server name"), .contents, name: "old name", to: Self.otherFolderID)
        #expect(first.destinationName == "old name")
        #expect(first.destinationParent == Self.otherFolderID)
    }

    @Test func anEditOfWhatTheServerRestoredGoesToItsFolder() {
        let restored = request(for: RuleFixture.item("a"), .contents, to: .trashContainer)
        #expect(restored.destinationParent == Self.folderID)
        #expect(change(restored) == .edit)
        #expect(request(for: RuleFixture.item("a"), .filename, name: "new", to: .trashContainer).destinationParent == Self.folderID)
        #expect(request(for: RuleFixture.item("a"), .parentItemIdentifier, to: .trashContainer).destinationParent == .trashContainer)
        #expect(request(for: RuleFixture.item("a"), .filename, name: "new", to: Self.otherFolderID, targetFolder: Self.trashedFolder).destinationParent == Self.folderID)
        #expect(request(for: RuleFixture.item("a"), .filename, name: "new", to: Self.otherFolderID).destinationParent == Self.otherFolderID)
    }
}
