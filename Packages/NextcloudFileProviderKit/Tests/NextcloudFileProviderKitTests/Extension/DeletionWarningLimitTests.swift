//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@testable import NextcloudFileProviderKit
import Testing

extension DatabaseTestSuites {
    @Suite("Deletion warning limit from the app")
    struct DeletionWarningLimitTests {
        @Test func theLimitIsStoredWithTheDomainAndItsDatabase() {
            let fixture = UnknownItemFixture()
            defer { fixture.provider.invalidate() }

            fixture.provider.setDeletionWarningLimit(10)

            #expect(fixture.provider.config.deletionWarningLimit == 10)
            #expect(fixture.manager.domainDefaults.deletionWarningLimit == 10)
        }

        @Test func theLimitIsKeptWhileThereIsNoDatabase() {
            let fixture = UnknownItemFixture()
            defer { fixture.provider.invalidate() }
            fixture.provider.dbManager = nil

            fixture.provider.setDeletionWarningLimit(0)

            #expect(fixture.provider.config.deletionWarningLimit == 0)
        }
    }
}
