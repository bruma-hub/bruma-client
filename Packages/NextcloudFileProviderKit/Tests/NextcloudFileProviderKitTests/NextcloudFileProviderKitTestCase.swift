//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@testable import NextcloudFileProviderKit
import XCTest

///
/// Common base class for all tests in this target.
///
class NextcloudFileProviderKitTestCase: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        // Tests reuse accounts while advertising different server capabilities.
        await RetrievedCapabilitiesActor.shared.reset()
    }

    func setUpDatabase(_ dbManager: FilesDatabaseManager) {
        try! dbManager.removeAllRowsForTesting()
    }

    ///
    /// Create a unique and temporary directory for database testing purposes.
    ///
    /// - Returns: A URL pointing to a temporary directory which also contains a UUID to distinguish it clearly from any other calls.
    ///
    static func makeDatabaseDirectory() -> URL {
        TestFolder.make()
    }

    ///
    /// Instance wrapper for ``makeDatabaseDirectory`` for convenience and brevity.
    ///
    func makeDatabaseDirectory() -> URL {
        Self.makeDatabaseDirectory()
    }
}
