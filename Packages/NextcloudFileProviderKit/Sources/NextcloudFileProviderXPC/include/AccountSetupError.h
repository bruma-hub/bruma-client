/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2026 Bruma project
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef AccountSetupError_h
#define AccountSetupError_h

#import <Foundation/Foundation.h>

extern NSErrorDomain const AccountSetupErrorDomain;

/**
 * @brief Why the file provider extension did not set up an account.
 */
typedef NS_ERROR_ENUM(AccountSetupErrorDomain, AccountSetupError) {
    /** The server could not be reached. The extension tries again by itself, or keeps working with the account it restored. */
    AccountSetupErrorConnection,
    /** The server rejected the login name or password. */
    AccountSetupErrorInvalidCredentials,
    /** A value is empty, or the account was removed or the extension stopped before or during setup. */
    AccountSetupErrorMissingAccountInformation,
    AccountSetupErrorDatabaseUnavailable,
    /**
     * The account is set up and works now, but its password could not be saved in the Keychain. The next launch cannot restore it, or restores an older password.
     * Send the account again to try to save it again.
     */
    AccountSetupErrorCredentialStorageUnavailable,
    /** The domain belongs to another server or user, also after its password was deleted. Nothing was changed. */
    AccountSetupErrorDifferentAccount
};

#endif /* AccountSetupError_h */
