//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

extension NKError {
    static var noChangesErrorCode: Int {
        -200
    }

    /// The metadata database could not be read, so the operation must not proceed on a guess.
    static let metadataDatabaseUnreadable = NKError(errorCode: -2000, errorDescription: "The metadata database could not be read.")

    /// A read of a parked folder's holding path, which exists only in the database.
    static let parkedFolderPath = NKError(errorCode: -2001, errorDescription: "The path belongs to a parked folder.")

    /// Local persistence failed, which is not a server or quota error.
    static let metadataDatabaseWriteFailed = NKError(errorCode: NSFileProviderError.cannotSynchronize.rawValue, errorDescription: "The metadata database could not be updated.")

    /// A newer local write made the remote snapshot unsafe to apply, so the caller must read again.
    static let staleRemoteRead = NKError(errorCode: NSFileProviderError.cannotSynchronize.rawValue, errorDescription: "The item changed while its remote metadata was being read.")

    /// The user canceled the upload before all of it was sent. Nothing arrived, so this is no ambiguous answer.
    static let uploadStopped = NKError(errorCode: -2002, errorDescription: "The upload was canceled.")

    /// The server's trash does not say where a folder is, of which nothing is stored.
    static let goneFromTrash = NKError(errorCode: -2003, errorDescription: "The server's trash no longer has the folder.")

    /// Not sent, or refused, because of a ``ServerHoldReason``.
    static let serverHold = NKError(errorCode: -2004, errorDescription: "Nothing is sent to the server for the time being.")

    /// The file was saved again between being measured and being set aside for its upload.
    static let changedWhileRead = NKError(errorCode: -2005, errorDescription: "The file changed while it was being read.")

    var isCancelledError: Bool {
        errorCode == NSURLErrorCancelled
    }

    var isChunkingCancellationError: Bool {
        // NextcloudKit uses -5 in the Cocoa domain for cancelled preparation and in the chunkedFile domain for empty chunks.
        errorCode == -5 && (error as NSError).domain == NSCocoaErrorDomain
    }

    /// A recorded chunk does not fit the file. The code is that of a missing chunk file.
    var isMissingChunkError: Bool {
        errorCode == -6 && (error as NSError).domain == "chunkedFile"
    }

    var isCouldntConnectError: Bool {
        switch errorCode {
            case NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet:
                true
            case NSURLErrorUserCancelledAuthentication, NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
                true
            case -9999, 200, 500, 502, 503, 504:
                true
            default:
                false
        }
    }

    var isUnauthenticatedError: Bool {
        errorCode == -1013
    }

    var isGoingOverQuotaError: Bool {
        errorCode == 507
    }

    /// Nextcloud refused the account's password.
    var isRefusedLogin: Bool {
        // For a reply with an OCS body, the status is that of the body.
        let refusedByOCS = 997
        return isUnauthenticatedError || errorCode == refusedByOCS || (isUnauthorizedError && !hasForeignBody)
    }

    /// Whether something between here and Nextcloud failed or answered instead of it.
    var isProxyFailure: Bool {
        switch errorCode {
            case 408, 520 ... 527, NSURLErrorBadServerResponse, NSURLErrorServerCertificateNotYetValid ... NSURLErrorServerCertificateHasBadDate:
                true
            case 401:
                hasForeignBody
            case 404:
                !isNotFoundError
            default:
                false
        }
    }

    /// The request got the status 404, from whoever answered.
    var hasNotFoundStatus: Bool {
        errorCode == 404
    }

    /// Whether Nextcloud says that the item does not exist. A proxy answers 404 as well while the server behind it is down, so only a WebDAV error counts. A download has no body to check.
    var isNotFoundError: Bool {
        hasNotFoundStatus && bodyRoot.map { $0.localName == "error" && $0.uri == "DAV:" } == true
    }

    /// Why Nextcloud refuses the name of a file or folder, in its own words. Other requests it answers with 400 have another exception.
    var refusedNameReason: String? {
        guard errorCode == 400, let bodyRoot, bodyRoot.localName == "error", bodyRoot.uri == "DAV:" else { return nil }
        func text(_ name: String) -> String? {
            bodyRoot.elements(forLocalName: name, uri: "http://sabredav.org/ns").first?.stringValue
        }
        return text("exception")?.hasSuffix(#"\InvalidPath"#) == true ? text("message") ?? "" : nil
    }

    private var bodyRoot: XMLElement? {
        guard let responseData, !responseData.isEmpty else { return nil }
        return try? XMLDocument(data: responseData, options: [.nodeLoadExternalEntitiesNever]).rootElement()
    }

    /// Whether the reply has a body Nextcloud's interfaces do not write: neither a WebDAV or OCS error nor JSON.
    private var hasForeignBody: Bool {
        guard let responseData, !responseData.isEmpty else { return false }
        if let bodyRoot {
            return !(bodyRoot.localName == "error" && bodyRoot.uri == "DAV:") && bodyRoot.localName != "ocs"
        }
        return (try? JSONSerialization.jsonObject(with: responseData)) == nil
    }

    /// The request got a status that says that the server failed.
    var isServerFailure: Bool {
        500 ... 599 ~= errorCode
    }

    var isInternalServerError: Bool {
        errorCode == 500
    }

    var isPreconditionFailedError: Bool {
        errorCode == 412
    }

    var isAmbiguousCreateResponse: Bool {
        switch errorCode {
            case NKError.errorChunkMoveFile.errorCode:
                // The file could not be read back after the MOVE succeeded.
                true
            case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCancelled, NSURLErrorUserAuthenticationRequired, 408, 500, 502, 503, 504, 520, 524:
                true
            default:
                false
        }
    }

    var isLockedError: Bool {
        errorCode == 423
    }

    var isNoChangesError: Bool {
        errorCode == NKError.noChangesErrorCode
    }

    var isUnauthorizedError: Bool {
        errorCode == 401
    }

    var matchesCollisionError: Bool {
        errorCode == 405
    }

    /// What macOS is told about this error, or `nil` for a success. See ``ErrorPolicy``.
    var fileProviderError: Error? {
        self == .success ? nil : ErrorPolicy.error(for: .server(self))
    }

    /// The error for an operation which must not let macOS conclude that the item is gone or that its name is taken.
    var errorKeepingItem: Error? {
        guard self != .success else { return nil }
        let outcome = ErrorPolicy.outcome(of: .server(self))
        return [.missing, .nameTaken].contains(outcome) ? ErrorPolicy.error(for: .changedMeanwhile) : ErrorPolicy.error(for: .server(self))
    }

    func fileProviderError(
        handlingNoSuchItemErrorUsingItemIdentifier identifier: NSFileProviderItemIdentifier
    ) -> Error? {
        // The top-level folder always exists.
        guard isNotFoundError, identifier != .rootContainer else {
            return errorKeepingItem
        }
        return NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
    }

    func fileProviderError(
        handlingCollisionAgainstItemInRemotePath problemRemotePath: String,
        dbManager: FilesDatabaseManager,
        remoteInterface: RemoteInterface,
        log: any FileProviderLogging
    ) async -> Error? {
        guard matchesCollisionError else {
            return errorKeepingItem
        }
        return await NSFileProviderError(.filenameCollision).handlingCollisionAgainstItemInRemotePath(
            problemRemotePath,
            dbManager: dbManager,
            remoteInterface: remoteInterface,
            log: log
        )
    }
}
