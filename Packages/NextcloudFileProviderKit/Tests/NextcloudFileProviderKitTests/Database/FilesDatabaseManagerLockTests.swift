//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB
@testable import NextcloudFileProviderKit
import NextcloudKit
import os
import Testing

extension DatabaseTestSuites {
    ///
    /// Coverage for the lock state and raw-location lookups of ``FilesDatabaseManager``.
    ///
    @Suite("Locks")
    struct FilesDatabaseManagerLockTests {
        let manager = DatabaseTestSuites.makeManager()
        let parentUrl = DatabaseTestSuites.account.davFilesUrl + "/Documents"

        private func makeLock(token: String = "token", etag: String? = nil) -> NKLock {
            NKLock(
                owner: "alice",
                ownerEditor: "text",
                ownerType: .app,
                ownerDisplayName: "Alice",
                time: Date(timeIntervalSince1970: 1_700_000_000),
                timeOut: Date(timeIntervalSince1970: 1_700_003_600),
                token: token,
                etag: etag
            )
        }

        private func seed(ocId: String = "doc", fileName: String = "Report.docx", etag: String = "etag-1", deleted: Bool = false) -> SendableItemMetadata {
            var metadata = DatabaseTestSuites.makeFile(ocId: ocId, fileName: fileName, serverUrl: parentUrl)
            metadata.etag = etag
            metadata.deleted = deleted
            metadata.syncTime = Date(timeIntervalSince1970: 0)
            manager.addItemMetadata(metadata)
            return metadata
        }

        @Test func applyingALockStoresEveryLockFieldAndStampsTheSyncTime() throws {
            let listed = seed()

            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Report.docx", lockedItem: listed))

            let stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.lock)
            #expect(stored.lockOwner == "alice")
            #expect(stored.lockOwnerDisplayName == "Alice")
            #expect(stored.lockOwnerEditor == "text")
            #expect(stored.lockOwnerType == NKLockType.app.rawValue)
            #expect(stored.lockTime == Date(timeIntervalSince1970: 1_700_000_000))
            #expect(stored.lockTimeOut == Date(timeIntervalSince1970: 1_700_003_600))
            #expect(stored.lockToken == "token")
            #expect(stored.syncTime > Date(timeIntervalSince1970: 0))
        }

        @Test func applyingALockWithAnEtagKeepsTheKnownContentVersion() throws {
            let listed = seed(etag: "etag-1")

            #expect(try manager.applyLock(makeLock(etag: "etag-2"), rawServerUrl: parentUrl, rawFileName: "Report.docx", lockedItem: listed))
            var stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.etag == "etag-2")
            #expect(stored.fileProviderContentVersion == "etag-1")

            #expect(try manager.applyLock(makeLock(etag: "etag-3"), rawServerUrl: parentUrl, rawFileName: "Report.docx", lockedItem: stored))
            stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.etag == "etag-3")
            #expect(stored.fileProviderContentVersion == "etag-1", "The content version File Provider already knows survives further lock responses.")
        }

        @Test func applyingALockWithoutAnEtagLeavesTheEtagAlone() throws {
            let listed = seed(etag: "etag-1")

            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Report.docx", lockedItem: listed))

            let stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.etag == "etag-1")
            #expect(stored.fileProviderContentVersion == nil)
        }

        /// The token is needed for every save. The ETag would hide the newer version.
        @Test(arguments: [false, true])
        func aLockOfANewerVersionKeepsTheStoredETag(isListed: Bool) throws {
            let stored = seed(etag: "etag-1")
            var listed = stored
            listed.etag = "etag-2"
            listed.size += 1

            #expect(try manager.applyLock(makeLock(etag: "etag-2"), rawServerUrl: parentUrl, rawFileName: "Report.docx", lockedItem: isListed ? listed : nil))

            let locked = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(locked.lockToken == "token")
            #expect(locked.etag == "etag-1")
            #expect(locked.fileProviderContentVersion == nil)
        }

        @Test func applyingALockToAnUnknownLocationReportsFalse() throws {
            let listed = seed()

            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Other.docx", lockedItem: listed) == false)
            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl + "/Sub", rawFileName: "Report.docx", lockedItem: listed) == false)
            #expect(manager.itemMetadata(ocId: "doc")?.lock == false)
        }

        @Test func clearingALockRemovesTheLockFieldsAndStampsTheSyncTime() throws {
            let listed = seed()
            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Report.docx", lockedItem: listed))
            let locked = try #require(manager.itemMetadata(ocId: "doc"))
            manager.markReported([locked])

            #expect(try manager.clearLock(rawServerUrl: parentUrl, rawFileName: "Report.docx"))

            let stored = try #require(manager.itemMetadata(ocId: "doc"))
            #expect(stored.lock == false)
            #expect(stored.lockOwner == nil)
            #expect(stored.lockOwnerDisplayName == nil)
            #expect(stored.lockOwnerEditor == nil)
            #expect(stored.lockOwnerType == nil)
            #expect(stored.lockTime == nil)
            #expect(stored.lockTimeOut == nil)
            #expect(stored.lockToken == nil)
            #expect(stored.syncTime > locked.syncTime, "The unlock reaches the system only through the working-set derivation, so it must look newer than the reported state.")
            #expect(!manager.isReportedForTesting(ocId: "doc"))
        }

        @Test func clearingALockAtAnUnknownLocationReportsFalse() throws {
            #expect(try manager.clearLock(rawServerUrl: parentUrl, rawFileName: "Report.docx") == false)
        }

        @Test func rawLocationLookupComparesTheStoredBytesWithoutNormalization() {
            let decomposed = "Re\u{0301}sume\u{0301}.docx"
            let precomposed = decomposed.precomposedStringWithCanonicalMapping
            _ = seed(ocId: "nfd", fileName: decomposed)

            #expect(manager.itemMetadata(rawServerUrl: parentUrl, rawFileName: decomposed)?.ocId == "nfd")
            #expect(manager.itemMetadata(rawServerUrl: parentUrl, rawFileName: precomposed) == nil)
            #expect(manager.itemMetadata(rawServerUrl: parentUrl, rawFileName: "report.docx") == nil)
        }

        @Test func rawLocationLookupReturnsDeletedItems() {
            _ = seed(ocId: "gone", fileName: "Old.docx", deleted: true)

            #expect(manager.itemMetadata(rawServerUrl: parentUrl, rawFileName: "Old.docx")?.deleted == true)
        }

        @Test(arguments: [
            ("Cafe\u{0301}", "Report.docx"),
            ("Projects", "Re\u{0301}sume\u{0301}.docx")
        ])
        func aRepairedRowIsFoundByItsExactLocationOnly(folder: String, fileName: String) throws {
            let serverUrl = parentUrl + "/" + folder
            let file = DatabaseTestSuites.makeFile(ocId: "nfd", fileName: fileName, serverUrl: serverUrl)
            try manager.insertForTesting(file, normalizedServerUrl: serverUrl, normalizedFileName: fileName)

            #expect(manager.repairPersistedLogicalAddresses().repaired == 1)

            #expect(manager.itemMetadata(rawServerUrl: serverUrl, rawFileName: fileName)?.ocId == file.ocId)
            #expect(manager.itemMetadata(rawServerUrl: serverUrl.precomposedStringWithCanonicalMapping, rawFileName: fileName.precomposedStringWithCanonicalMapping) == nil)
        }

        @Test func lockLookupsUseTheLocationIndex() throws {
            let listed = seed()
            let statements = OSAllocatedUnfairLock(initialState: [String]())
            let trace: @Sendable (Database) -> Void = { db in
                db.trace { event in
                    if case let .statement(statement) = event {
                        let sql = statement.expandedSQL
                        statements.withLock { $0.append(sql) }
                    }
                }
            }
            manager.database.writer.writeWithoutTransaction(trace)
            try manager.database.writer.read(trace)

            #expect(try manager.applyLock(makeLock(), rawServerUrl: parentUrl, rawFileName: "Report.docx", lockedItem: listed))
            #expect(try manager.clearLock(rawServerUrl: parentUrl, rawFileName: "Report.docx"))
            #expect(manager.fileNames(inDirectory: parentUrl) == ["Report.docx"])

            let lookups = statements.withLock { $0 }.filter { $0.hasPrefix("SELECT") && $0.contains("normalizedServerUrl") }
            try #require(lookups.count == 3)
            for lookup in lookups {
                let plan = try manager.database.writer.read { try String.fetchAll($0, sql: "EXPLAIN QUERY PLAN " + lookup, adapter: SuffixRowAdapter(fromIndex: 3)) }
                #expect(plan.contains { $0.contains("SEARCH itemMetadata USING INDEX itemMetadata_on_location") }, "\(plan): \(lookup)")
            }
        }
    }
}
