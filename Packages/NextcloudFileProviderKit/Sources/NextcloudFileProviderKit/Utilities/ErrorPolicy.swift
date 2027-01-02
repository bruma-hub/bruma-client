//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit

///
/// Decides what macOS is told when something fails. The comments in the headers of the FileProvider framework say what macOS does with each error.
///
/// A failure nobody listed is transient: retrying costs a request, while an error macOS does not retry leaves an edit on this Mac only.
///
enum ErrorPolicy {
    enum Failure {
        /// The server, the connection to it or NextcloudKit reported the failure.
        case server(NKError)
        /// The metadata database could not be read or written.
        case database
        /// Another request or a listing changed the item meanwhile, or still uses it.
        case changedMeanwhile
        /// The item or its folder has no confirmed place on the server until the next listing.
        case awaitingListing
        /// The server's reply does not say what was asked.
        case unexpectedReply
        /// The local contents to upload are not available.
        case missingContents
        /// The server changes nothing in its trash, so an edit waits on this Mac until the item is restored.
        case inTrash
        /// The folder of a file the server never had is in the Trash.
        case newFileInTrashedFolder
        /// The server no longer has the item, and its contents are not on this Mac.
        case neverDownloaded
        /// The server may already have the copy, and nothing can tell. Sending it again could create another one.
        case unconfirmedConflictCopy
        /// The user chose a menu command which cannot run now. macOS repeats no command.
        case menuCommand
    }

    enum Outcome: Equatable {
        case cancelled
        case transient(Transient)
        case needsAction(Action)
        case permanent
        /// Nothing can tell whether the server has the upload.
        case unconfirmedUpload
        /// Somebody deleted the item on the server while it was changed here. The user decides what becomes of it.
        case deletedOnServer(DeletedOnServer)
        /// Nobody has the item's contents, but the item stays on this Mac until the user deletes it.
        case nothingToRestore
        /// The server does not have the item.
        case missing
        /// Another item has the name.
        case nameTaken
    }

    enum Transient {
        case serverUnreachable, diskFull, folderInTrash, other
    }

    enum Action {
        case signIn, freeQuota, askForPermission, takeOutOfTrash
    }

    static func outcome(of failure: Failure) -> Outcome {
        switch failure {
            case let .server(error): outcome(of: error)
            case .unexpectedReply: .transient(.serverUnreachable)
            case .database, .changedMeanwhile, .awaitingListing, .missingContents: .transient(.other)
            case .inTrash: .needsAction(.takeOutOfTrash)
            case .newFileInTrashedFolder: .transient(.folderInTrash)
            case .neverDownloaded: .nothingToRestore
            case .unconfirmedConflictCopy: .unconfirmedUpload
            case .menuCommand: .permanent
        }
    }

    private static func outcome(of error: NKError) -> Outcome {
        if error.isCancelledError {
            return .cancelled
        }
        if error.isNotFoundError {
            return .missing
        }
        if error == .goneFromTrash {
            return .nothingToRestore
        }
        if error.refusedNameReason != nil {
            return .permanent
        }
        if error.isCouldntConnectError || error.isProxyFailure || error == .serverHold {
            return .transient(.serverUnreachable)
        }
        if error.isRefusedLogin {
            return .needsAction(.signIn)
        }

        return switch error.errorCode {
            case 403: .needsAction(.askForPermission)
            case 405: .nameTaken
            case 507: .needsAction(.freeQuota)
            default: .transient(error.kind == .localStorageFull ? .diskFull : .other)
        }
    }

    /// - Parameter userInfo: What to show the user about a permanent failure.
    static func error(for failure: Failure, userInfo: [String: Any] = [:]) -> any Error {
        var userInfo = userInfo
        if case let .server(error) = failure, let reason = error.refusedNameReason, !reason.isEmpty {
            userInfo[NSLocalizedDescriptionKey] = reason
        }
        return error(for: outcome(of: failure), userInfo: userInfo)
    }

    static func error(for outcome: Outcome, userInfo: [String: Any] = [:]) -> any Error {
        switch outcome {
            case .cancelled:
                CocoaError(.userCancelled)
            // macOS retries on its own when creating and modifying. Otherwise it waits until the error is signalled as resolved.
            case .transient(.serverUnreachable):
                NSFileProviderError(.serverUnreachable)
            // macOS retries these on its own for every operation.
            case .transient(.diskFull):
                CocoaError(.fileWriteOutOfSpace)
            case .transient(.folderInTrash):
                CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileWriteVolumeReadOnly) as NSError])
            case .transient(.other):
                CocoaError(.fileWriteUnknown)
            // The header names no wait for this one, so macOS retries it with its usual delays. Signalling it as resolved ends the delay.
            case .needsAction(.freeQuota):
                NSFileProviderError(.insufficientQuota)
            // macOS waits until these are signalled as resolved.
            case .needsAction(.signIn):
                NSFileProviderError(.notAuthenticated)
            case .needsAction(.askForPermission):
                NSFileProviderError(.cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileWriteNoPermission) as NSError])
            case .needsAction(.takeOutOfTrash):
                NSFileProviderError(.cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileWriteVolumeReadOnly) as NSError])
            case .permanent:
                NSFileProviderError(.cannotSynchronize, userInfo: userInfo)
            case .unconfirmedUpload:
                NSFileProviderError(.cannotSynchronize, userInfo: userInfo.merging([NSUnderlyingErrorKey: CocoaError(.fileWriteFileExists) as NSError]) { $1 })
            case let .deletedOnServer(what):
                NSFileProviderError(.cannotSynchronize, userInfo: [
                    NSUnderlyingErrorKey: CocoaError(.fileNoSuchFile) as NSError,
                    NSLocalizedDescriptionKey: what.description,
                    deletedOnServerKey: what.rawValue
                ])
            case .nothingToRestore:
                NSFileProviderError(.cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileReadNoSuchFile) as NSError])
            case .missing:
                NSFileProviderError(.noSuchItem)
            case .nameTaken:
                NSFileProviderError(.filenameCollision)
        }
    }

    /// The folder an item was moved to is not on the server and does not get there. macOS keeps the item where the user put it.
    static var intoKeptBackFolder: any Error {
        NSFileProviderError(.cannotSynchronize, userInfo: [NSUnderlyingErrorKey: CocoaError(.fileWriteInvalidFileName) as NSError])
    }

    /// The user canceled the upload of an item. macOS leaves the item alone, and nothing failed.
    static var cancelledUpload: any Error {
        NSFileProviderError(.cannotSynchronize, userInfo: [
            NSUnderlyingErrorKey: CocoaError(.userCancelled) as NSError,
            NSLocalizedDescriptionKey: String(localized: "The upload was canceled. Your version is only on this Mac.", bundle: .module)
        ])
    }

    static func isCancelledUpload(_ error: any Error) -> Bool {
        (error as? NSFileProviderError)?.code == .cannotSynchronize && ((error as NSError).userInfo[NSUnderlyingErrorKey] as? CocoaError)?.code == .userCancelled
    }

    /// Only read in this process: macOS gets the same error for both.
    private static let deletedOnServerKey = "deletedOnServer"

    static func deletion(in error: any Error) -> DeletedOnServer? {
        ((error as NSError).userInfo[deletedOnServerKey] as? Int).flatMap(DeletedOnServer.init)
    }

    /// The answer about an item macOS has, when creating it on the server failed. `noSuchItem` then means its folder, but macOS takes it for the item and deletes the only copy.
    static func errorForExistingItem(_ creationError: (any Error)?) -> (any Error)? {
        guard let creationError else { return nil }
        // The reason in the Trash is about new files only.
        let isOnlyForNewItems = (creationError as? NSFileProviderError)?.code == .noSuchItem || failureKind(of: creationError) == .inTrash
        return isOnlyForNewItems ? error(for: .awaitingListing) : creationError
    }

    ///
    /// The answer to every change macOS offers, whatever a deeper function throws. `noSuchItem` makes macOS delete the item together with an edit that is only on this Mac, or create the folder of a new item again.
    ///
    /// So it is only the answer when it names the item of a change that ``OfferedChange/canBeMissing``, or the folder macOS put a new item in. A change without the edit of its item is held, like the edit. Anything else is repeated.
    ///
    /// - Parameter lacksEdit: Whether the item has an edit now that the change does not bring.
    ///
    static func error(_ error: any Error, keepingItemOf change: OfferedChange, lacksEdit: Bool) -> any Error {
        guard (error as? NSFileProviderError)?.code == .noSuchItem else { return error }
        let missing = missingItem(namedBy: error)
        // macOS sends the edit with every change. If it ever does not, repeating the same change without end would not bring it.
        if lacksEdit, missing == change.operation.item.rawValue { return Self.error(for: .deletedOnServer(.item)) }
        let isAnswer = change.operation.kind == .create
            ? missing != nil && missing == change.operation.parent?.rawValue
            : change.canBeMissing && missing == change.operation.item.rawValue
        return isAnswer ? error : Self.error(for: .awaitingListing)
    }

    /// Why an item cannot be handed to macOS when this is the answer to reading its folder. Nil when the answer need not be about the folder, see also ``Enumerator/reasonToSetAside(for:topFolderAnswers:)``.
    static func reasonToSetAside(for error: NKError) -> SyncFailureKind? {
        switch outcome(of: error) {
            case .missing: .folderMissing
            case .needsAction(.askForPermission): .notPermitted
            case .permanent: .permanent
            default: nil
        }
    }

    // MARK: - What an answer means for the list of failures

    enum Answer: Equatable {
        /// The operation succeeded, or nothing is left to do.
        case settled
        /// The item is deleted, or macOS deletes it because the server no longer has it.
        case itemGone
        /// The operation was interrupted, or macOS starts it again at once.
        case undecided
        case failed(SyncFailureKind)
    }

    private static let withoutDatabaseKey = "NCWithoutDatabase"

    /// macOS repeats what it can by itself and keeps the rest until the extension resolves it. It says nothing about the item.
    static let withoutDatabase = NSFileProviderError(.serverUnreachable, userInfo: [withoutDatabaseKey: true])

    static func isWithoutDatabase(_ error: (any Error)?) -> Bool {
        (error as NSError?)?.userInfo[withoutDatabaseKey] != nil
    }

    static func answer(with error: (any Error)?, to operation: SyncOperation) -> Answer {
        guard let error else { return operation.kind == .delete ? .itemGone : .settled }

        if isCancellation(error) {
            // A cancelled download is no longer wanted. The system can also have interrupted it, and then it asks again.
            return operation.kind == .fetch ? .settled : .undecided
        }
        switch (error as? NSFileProviderError)?.code {
            // macOS keeps the item on this Mac, or restores what it had deleted.
            case .excludedFromSync, .deletionRejected, .directoryNotEmpty:
                return .settled
            case .pageExpired, .syncAnchorExpired:
                return .undecided
            case .noSuchItem where operation.kind != .create && !operation.concernsSystemContainer && namesItem(of: operation, error):
                return .itemGone
            default:
                break
        }
        // A server without a trash is no failure.
        if operation.item == .trashContainer, (error as? CocoaError)?.code == .featureUnsupported {
            return .settled
        }
        return .failed(failureKind(of: error))
    }

    /// Any other missing item is the folder of this one.
    private static func namesItem(of operation: SyncOperation, _ error: any Error) -> Bool {
        missingItem(namedBy: error).map { $0 == operation.item.rawValue } ?? true
    }

    private static func missingItem(namedBy error: any Error) -> String? {
        let missing = (error as NSError).userInfo[NSFileProviderErrorNonExistentItemIdentifierKey]
        return (missing as? NSFileProviderItemIdentifier)?.rawValue ?? missing as? String
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? CocoaError)?.code == .userCancelled || (error as? URLError)?.code == .cancelled
    }

    /// Whether the server refused the operation because the user lacks the right.
    static func isForbidden(_ error: (any Error)?) -> Bool {
        error.map(failureKind(of:)) == .notPermitted
    }

    private static func failureKind(of error: any Error) -> SyncFailureKind {
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            return .diskFull
        }
        let reason = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? CocoaError)?.code
        return switch (error as? NSFileProviderError)?.code {
            case .notAuthenticated: .signInRequired
            case .insufficientQuota: .storageFull
            case .serverUnreachable: .serverUnreachable
            case .filenameCollision: .nameTaken
            case .noSuchItem: .folderMissing
            case .cannotSynchronize:
                switch reason {
                    case .fileWriteNoPermission: .notPermitted
                    case .fileWriteVolumeReadOnly: .inTrash
                    case .fileReadNoSuchFile: .neverDownloaded
                    case .fileWriteFileExists: .unconfirmedUpload
                    case .fileNoSuchFile: .deletedOnServer
                    case .fileWriteInvalidFileName: .keptBackFolder
                    default: .permanent
                }
            default: (error as? CocoaError)?.code == .fileWriteUnknown && reason == .fileWriteVolumeReadOnly ? .inTrash : .temporary
        }
    }

    /// Why a request the engine makes by itself failed.
    static func failureKind(of failure: Failure) -> SyncFailureKind {
        let outcome = outcome(of: failure)
        // Such a request repeats, so a missing folder is only out of date.
        return outcome == .missing || outcome == .cancelled ? .temporary : failureKind(of: Self.error(for: outcome))
    }
}
