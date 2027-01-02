//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

/// What the person is told when a command about locks or shares was not carried out. None of these names a file.
enum CommandRefusal {
    static var unreachable: NSError {
        error(String(localized: "Bruma could not reach your server.", bundle: .module))
    }

    static var refused: NSError {
        error(String(localized: "Your server refused the request. Check that you are allowed to do this on the server, then try again.", bundle: .module))
    }

    static var unknownItem: NSError {
        error(String(localized: "Bruma does not know this item as synced. Try again when it is.", bundle: .module))
    }

    static var lockedByApp: NSError {
        error(String(localized: "An app has locked this file. Close the file in that app, then try again.", bundle: .module))
    }

    static func locked(by name: String?) -> NSError {
        guard let name, !name.isEmpty else {
            return error(String(localized: "This file is locked on the server. Try again later.", bundle: .module))
        }

        return error(String(localized: "\(name) has locked this file.", bundle: .module))
    }

    static func error(_ message: String) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func of(_ refusal: NKError) -> any Error {
        switch refusal.errorCode {
            case 401: NSFileProviderError(.notAuthenticated)
            case 423: locked(by: nil)
            case 429: unreachable
            case 400 ..< 500: refused
            default: unreachable
        }
    }
}
