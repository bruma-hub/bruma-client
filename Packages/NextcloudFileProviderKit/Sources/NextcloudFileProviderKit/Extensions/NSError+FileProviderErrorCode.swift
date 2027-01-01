//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudFileProviderXPC

///
/// Error codes originating from the file provider extension module.
///
typealias FileProviderErrorCode = AccountSetupError.Code

extension FileProviderErrorCode {
    var localizedDescription: String {
        switch self {
            case .connection:
                String(localized: "There was a network connection error.")
            case .invalidCredentials:
                String(localized: "Authentication failed due to invalid credentials.")
            case .missingAccountInformation:
                String(localized: "The account information is not available.")
            case .databaseUnavailable:
                String(localized: "The local metadata database could not be opened.")
            case .credentialStorageUnavailable:
                String(localized: "The password could not be saved in Keychain.")
            case .differentAccount:
                String(localized: "This folder belongs to another account.")
            @unknown default:
                String(localized: "The account information is not available.")
        }
    }
}

extension NSError {
    ///
    /// Convenience initializer for custom error objects to pass over XPC.
    ///
    convenience init(_ code: FileProviderErrorCode) {
        self.init(
            domain: AccountSetupError.errorDomain,
            code: code.rawValue,
            userInfo: [NSLocalizedDescriptionKey: code.localizedDescription]
        )
    }
}
