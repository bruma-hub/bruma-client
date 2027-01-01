//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Security

///
/// The code signing requirement which processes must meet to connect to the services of the extension.
///
enum ClientCodeRequirement {
    ///
    /// The requirement to be signed by the same team as the running extension.
    ///
    /// - Throws: `CocoaError(.xpcConnectionInvalid)` if the extension is not signed by a team, so that nobody can connect.
    ///
    static func sameTeam() throws -> String {
        try signedByTeam(runningTeamIdentifier())
    }

    static func signedByTeam(_ teamIdentifier: String?) throws -> String {
        // A malformed requirement raises an Objective-C exception, which Swift cannot catch.
        guard let teamIdentifier, teamIdentifier.wholeMatch(of: /[A-Z0-9]{10}/) != nil else {
            throw CocoaError(.xpcConnectionInvalid)
        }

        return "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    }

    private static func runningTeamIdentifier() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?

        // The signing information comes from the file on disk, which counts only while it matches the running code.
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
        else {
            return nil
        }

        return (information as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String
    }
}
