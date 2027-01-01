//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

///
/// Tables and indexes of the metadata database, applied through a `DatabaseMigrator`.
///
/// Every table mirrors one record type under `Database/Records`, with exceptions on `itemMetadata`: `revision` and `reportedRevision`, and `scannedRemoteState`, written only by the working-set scan. They stay outside ``ItemMetadataRecord``, so the record's upsert never touches them. A trigger raises `revision` on every write of a record column; only `FilesDatabaseManager.markReported(_:unless:)`, the carry of the mark across an unchanged rewrite and `markUnseen` write `reportedRevision`. Dates are `REAL` seconds since the reference date, booleans `INTEGER`, arrays JSON `TEXT`.
///
enum DatabaseSchema {
    /// File extension of the database next to the domain's logs.
    static let fileExtension = "sqlite"

    /// Names of every table, for tests which empty the store.
    static let tableNames = [
        ItemMetadataRecord.databaseTableName,
        ExcludedFromSyncItemRecord.databaseTableName,
        RemoteFileChunkRecord.databaseTableName,
        PendingChunkUploadCleanupRecord.databaseTableName,
        ChangeDeliverySessionRecord.databaseTableName,
        ChangeDeliveryItemRecord.databaseTableName,
        StoreIdentityRecord.databaseTableName,
        PendingCreateUploadRecord.databaseTableName,
        OpenFailureRecord.databaseTableName,
        PendingDecisionRecord.databaseTableName,
        VersionQuestionRecord.databaseTableName,
        UnsentEditRecord.databaseTableName,
        FilesDatabaseManager.unlistedKeptFolderTable
    ]

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial") { db in
            try db.create(table: ItemMetadataRecord.databaseTableName) { table in
                table.primaryKey("ocId", .text)

                for name in [
                    "account",
                    "checksums",
                    "classFile",
                    "contentType",
                    "dataFingerprint",
                    "downloadURL",
                    "etag",
                    "fileId",
                    "fileName",
                    "fileNameView",
                    "iconName",
                    "iconUrl",
                    "mountType",
                    "name",
                    "normalizedFileName",
                    "normalizedServerUrl",
                    "note",
                    "ownerDisplayName",
                    "ownerId",
                    "path",
                    "permissions",
                    "resourceType",
                    "serverUrl",
                    "trashbinFileName",
                    "trashbinOriginalLocation",
                    "urlBase",
                    "user",
                    "userId"
                ] {
                    table.column(name, .text).notNull().defaults(to: "")
                }

                for name in [
                    "chunkUploadId",
                    "fileProviderContentVersion",
                    "livePhotoFile",
                    "lockOwner",
                    "lockOwnerDisplayName",
                    "lockOwnerEditor",
                    "lockToken",
                    "richWorkspace",
                    "session",
                    "sessionError"
                ] {
                    table.column(name, .text)
                }

                for name in [
                    "commentsUnread",
                    "deleted",
                    "directory",
                    "downloaded",
                    "e2eEncrypted",
                    "favorite",
                    "hasPreview",
                    "hidden",
                    "isLockFileOfLocalOrigin",
                    "keepDownloaded",
                    "lock",
                    "uploaded",
                    "visitedDirectory"
                ] {
                    table.column(name, .boolean).notNull().defaults(to: false)
                }

                for name in [
                    "creationDate",
                    "date",
                    "syncTime",
                    "trashbinDeletionTime",
                    "uploadDate"
                ] {
                    table.column(name, .real).notNull()
                }

                table.column("lockTime", .real)
                table.column("lockTimeOut", .real)

                for name in [
                    "quotaAvailableBytes",
                    "quotaUsedBytes",
                    "sharePermissionsCollaborationServices",
                    "size",
                    "status"
                ] {
                    table.column(name, .integer).notNull().defaults(to: 0)
                }

                table.column("lockOwnerType", .integer)
                table.column("sessionTaskIdentifier", .integer)

                for name in [
                    "sharePermissionsCloudMesh",
                    "shareType",
                    "tags"
                ] {
                    table.column(name, .text).notNull().defaults(to: "[]")
                }

                // Outside ``ItemMetadataRecord``: the revision of the row's current state, and the revision of the state last handed to the system; `NULL` means none.
                table.column("revision", .integer).notNull().defaults(to: 1)
                table.column("reportedRevision", .integer)

                // Outside ``ItemMetadataRecord``: the remote state (etag and permissions) at which the working-set scan last reconciled everything materialized below a directory; `NULL` means never.
                table.column("scannedRemoteState", .text)
            }

            // Every write of a record column is a new revision, whether it goes through the upsert or a partial update.
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_revision
            AFTER UPDATE OF \(ItemMetadataRecord.Columns.allCases.map(\.rawValue).joined(separator: ", ")) ON \(ItemMetadataRecord.databaseTableName)
            BEGIN
                UPDATE \(ItemMetadataRecord.databaseTableName) SET revision = OLD.revision + 1 WHERE ocId = NEW.ocId;
            END
            """)

            // Serves the location lookup (both columns) and the directory lookups (leading column, equality and range).
            try db.create(
                index: "itemMetadata_on_location",
                on: ItemMetadataRecord.databaseTableName,
                columns: ["normalizedServerUrl", "normalizedFileName"]
            )

            // Serves the push-notification lookup by server file identifier, which arrives in batches of thousands.
            try db.create(
                index: "itemMetadata_on_fileId",
                on: ItemMetadataRecord.databaseTableName,
                columns: ["fileId"]
            )

            // Serves the lookup of removable files in and below a directory, which runs for every directory item handed to the system.
            try db.create(
                index: "itemMetadata_evictableFiles_on_serverUrl",
                on: ItemMetadataRecord.databaseTableName,
                columns: ["normalizedServerUrl"],
                condition: ItemMetadataRecord.isEvictableFile
            )

            try db.create(table: ExcludedFromSyncItemRecord.databaseTableName) { table in
                table.primaryKey("ocId", .text)
            }

            try db.create(table: RemoteFileChunkRecord.databaseTableName) { table in
                table.column("remoteChunkStoreFolderName", .text).notNull()
                table.column("fileName", .text).notNull()
                table.column("size", .integer).notNull()
                table.primaryKey(["remoteChunkStoreFolderName", "fileName"])
            }

            try db.create(table: PendingChunkUploadCleanupRecord.databaseTableName) { table in
                table.primaryKey("uploadIdentifier", .text)
            }

            try db.create(table: ChangeDeliverySessionRecord.databaseTableName) { table in
                table.primaryKey("sessionId", .text)
                table.column("containerKey", .text).notNull()
                table.column("currentAnchorKey", .text).notNull()
                table.column("nextSequence", .integer).notNull().defaults(to: 0)
                table.column("finalAnchorRawValue", .blob).notNull()
                table.column("incomplete", .boolean).notNull().defaults(to: false)
                table.column("completed", .boolean).notNull().defaults(to: false)
                table.column("pendingEndSequence", .integer).notNull().defaults(to: 0)
                table.column("pendingAnchorKey", .text)
                table.column("pendingMoreComing", .boolean).notNull().defaults(to: false)
                table.column("pendingReported", .boolean).notNull().defaults(to: false)
                table.column("hardRemoveDeleted", .boolean).notNull().defaults(to: false)
            }

            try db.create(
                index: "changeDeliverySession_on_containerKey",
                on: ChangeDeliverySessionRecord.databaseTableName,
                columns: ["containerKey"]
            )

            try db.create(table: ChangeDeliveryItemRecord.databaseTableName, options: [.withoutRowID]) { table in
                table.column("sessionId", .text).notNull()
                table.column("sequence", .integer).notNull()
                table.column("metadataData", .blob).notNull()
                table.column("deleted", .boolean).notNull().defaults(to: false)
                table.column("revision", .integer)
                table.primaryKey(["sessionId", "sequence"])
            }

            try db.create(table: StoreIdentityRecord.databaseTableName) { table in
                table.primaryKey("id", .integer).check(sql: "id = 1")
                table.column("identity", .text).notNull()
            }

            try db.create(table: PendingCreateUploadRecord.databaseTableName) { table in
                table.column("account", .text).notNull()
                table.column("itemIdentifier", .text).notNull()
                table.column("remotePath", .text).notNull()
                table.column("checksum", .text).notNull()
                table.column("baseOcId", .text)
                table.column("baseEtag", .text)
                table.column("attemptIdentifier", .text).notNull().unique()
                table.column("startedAt", .double).notNull().indexed()
                table.primaryKey(["account", "itemIdentifier"])
            }
        }

        migrator.registerMigration("v2_openFailures") { db in
            try db.create(table: OpenFailureRecord.databaseTableName) { table in
                table.column("itemIdentifier", .text).notNull()
                table.column("operation", .integer).notNull()
                table.column("name", .text).notNull()
                table.column("path", .text)
                table.column("kind", .integer).notNull()
                table.column("date", .real).notNull()
                table.primaryKey(["itemIdentifier", "operation"])
            }

            try db.alter(table: StoreIdentityRecord.databaseTableName) { table in
                table.add(column: "remoteChanges", .integer).notNull().defaults(to: StoreIdentityRecord.RemoteChanges.unread.rawValue)
            }
        }

        migrator.registerMigration("v3_backingStore") { db in
            try db.alter(table: StoreIdentityRecord.databaseTableName) { table in
                table.add(column: "backingStore", .blob)
            }
        }

        // Version 3 kept these states for folders whose contents have the permissions of the trash, so every folder is read once more.
        migrator.registerMigration("v4_readFoldersAgain") { db in
            try db.execute(sql: "UPDATE itemMetadata SET scannedRemoteState = NULL")
        }

        migrator.registerMigration("v6_pendingDecisions") { db in
            try db.create(table: PendingDecisionRecord.databaseTableName) { table in
                table.primaryKey("itemIdentifier", .text)
                table.column("situation", .integer).notNull()
                table.column("operation", .integer).notNull()
                table.column("name", .text).notNull()
                table.column("path", .text)
                table.column("baseVersion", .blob)
                table.column("contentsDigest", .text)
                table.column("serverVersion", .text)
                table.column("otherIdentifier", .text)
                table.column("otherVersion", .text)
                table.column("reason", .text)
                table.column("state", .integer).notNull()
                table.column("choice", .integer)
                table.column("revision", .integer).notNull()
                table.column("date", .real).notNull()
            }
        }

        // An item can have several of these questions, and one about a held change besides.
        migrator.registerMigration("v7_versionQuestions") { db in
            try db.create(table: VersionQuestionRecord.databaseTableName) { table in
                table.column("itemIdentifier", .text).notNull()
                table.column("copyIdentifier", .text).notNull()
                table.column("situation", .integer).notNull()
                table.column("name", .text).notNull()
                table.column("path", .text)
                table.column("version", .text).notNull()
                table.column("copyName", .text).notNull()
                table.column("copyPath", .text)
                table.column("copyVersion", .text).notNull()
                table.column("copyDigest", .text).notNull()
                table.column("replacedDigest", .text)
                table.column("progress", .integer).notNull()
                table.column("revision", .integer).notNull()
                table.column("date", .real).notNull()
                table.primaryKey(["itemIdentifier", "copyIdentifier"])
            }
            try db.alter(table: PendingDecisionRecord.databaseTableName) { table in
                table.drop(column: "otherIdentifier")
                table.drop(column: "otherVersion")
            }
        }

        migrator.registerMigration("v8_unsentEdits") { db in
            try db.create(table: UnsentEditRecord.databaseTableName) { table in
                table.primaryKey("itemIdentifier", .text)
                table.column("offer", .text).notNull()
            }
            // Version 7 does not say whether a failed change had contents. Without a row that the server's version could replace, it is taken for one that had.
            try db.execute(sql: """
            INSERT OR IGNORE INTO unsentEdit
            SELECT itemIdentifier, '' FROM pendingDecision WHERE contentsDigest IS NOT NULL
            UNION SELECT ocId, '' FROM itemMetadata WHERE NOT deleted AND (status IN (2, 3, 4) OR (status IN (5, 6) AND NOT uploaded))
            UNION SELECT itemIdentifier, '' FROM openFailure
                WHERE operation = 1 OR kind = 13 OR (operation = 2 AND itemIdentifier NOT IN (SELECT ocId FROM itemMetadata WHERE NOT deleted))
            """)
        }

        // Canceled uploads and deletions are new states of `pendingDecision`, which an earlier build cannot read.
        migrator.registerMigration("v9_cancellations") { db in
            try db.alter(table: OpenFailureRecord.databaseTableName) { table in
                table.add(column: "putsInTrash", .boolean).notNull().defaults(to: false)
                table.add(column: "mayBeDone", .boolean).notNull().defaults(to: false)
            }
            // Nothing tells whether an earlier deletion or move to the Trash got an answer.
            try db.execute(sql: "UPDATE openFailure SET mayBeDone = 1 WHERE operation IN (2, 3)")
        }

        migrator.registerMigration("v10_keptDownloads") { db in
            try db.execute(sql: "CREATE TABLE unlistedKeptFolder (ocId TEXT PRIMARY KEY NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, retryAfter REAL NOT NULL DEFAULT 0, answers INTEGER NOT NULL DEFAULT 0, isUnreadable BOOLEAN NOT NULL DEFAULT 0)")
            // Outside ``ItemMetadataRecord``: the server has another version than the contents this Mac has.
            try db.execute(sql: "ALTER TABLE itemMetadata ADD COLUMN contentsOutdated BOOLEAN NOT NULL DEFAULT 0")
            try db.execute(sql: "CREATE INDEX itemMetadata_kept ON itemMetadata (normalizedServerUrl) WHERE keepDownloaded")
            // An upload from this Mac gives the content version the ETag of the row. Anything else which changes it brings contents this Mac does not have yet.
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_contentsOutdated
            AFTER UPDATE OF etag, fileProviderContentVersion ON itemMetadata
            WHEN COALESCE(NEW.fileProviderContentVersion, NEW.etag) IS NOT COALESCE(OLD.fileProviderContentVersion, OLD.etag)
                AND NEW.fileProviderContentVersion IS NOT NEW.etag
            BEGIN
                UPDATE itemMetadata SET contentsOutdated = 1 WHERE ocId = NEW.ocId;
            END
            """)
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_contentsUploaded
            AFTER UPDATE OF etag, fileProviderContentVersion ON itemMetadata
            WHEN NEW.fileProviderContentVersion IS NEW.etag
                AND (OLD.etag IS NOT NEW.etag OR OLD.fileProviderContentVersion IS NOT NEW.fileProviderContentVersion)
            BEGIN
                UPDATE itemMetadata SET contentsOutdated = 0 WHERE ocId = NEW.ocId;
            END
            """)
            try db.execute(sql: "CREATE INDEX itemMetadata_keptFolder ON itemMetadata (normalizedServerUrl || '/' || normalizedFileName) WHERE keepDownloaded AND directory AND NOT deleted")
            let hasKeptParent = """
            (EXISTS (SELECT 1 FROM itemMetadata AS parent WHERE parent.keepDownloaded AND parent.directory AND NOT parent.deleted
                AND parent.normalizedServerUrl || '/' || parent.normalizedFileName = NEW.normalizedServerUrl)
            OR EXISTS (SELECT 1 FROM itemMetadata AS root WHERE root.ocId = 'NSFileProviderRootContainerItemIdentifier' AND root.keepDownloaded
                AND root.normalizedServerUrl = NEW.normalizedServerUrl AND root.ocId != NEW.ocId))
            """
            // A move into a kept folder pins the item, as macOS does.
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_movedIntoKept AFTER UPDATE OF serverUrl, normalizedServerUrl ON itemMetadata
            WHEN NEW.normalizedServerUrl IS NOT OLD.normalizedServerUrl AND NOT NEW.keepDownloaded AND NOT NEW.deleted AND \(hasKeptParent)
            BEGIN
                UPDATE itemMetadata SET keepDownloaded = 1 WHERE ocId = NEW.ocId;
            END
            """)
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_storedIntoKept AFTER INSERT ON itemMetadata
            WHEN NEW.directory AND NOT NEW.keepDownloaded AND NOT NEW.deleted AND NOT NEW.visitedDirectory AND \(hasKeptParent)
            BEGIN
                UPDATE itemMetadata SET keepDownloaded = 1 WHERE ocId = NEW.ocId;
            END
            """)
            // Every way a folder becomes pinned ends in one of these two, which record it to be listed.
            // Not `OR IGNORE`, which SQLite turns into a failure of the whole write when the trigger is fired by an upsert.
            try db.execute(sql: """
            CREATE TRIGGER unlistedKeptFolder_pinned AFTER UPDATE OF keepDownloaded, deleted ON itemMetadata
            WHEN NEW.keepDownloaded AND NEW.directory AND NOT NEW.deleted AND (NOT OLD.keepDownloaded OR (OLD.deleted AND NOT NEW.visitedDirectory))
            BEGIN
                INSERT INTO unlistedKeptFolder (ocId) SELECT NEW.ocId WHERE NOT EXISTS (SELECT 1 FROM unlistedKeptFolder WHERE ocId = NEW.ocId);
            END
            """)
            try db.execute(sql: """
            CREATE TRIGGER unlistedKeptFolder_stored AFTER INSERT ON itemMetadata
            WHEN NEW.keepDownloaded AND NEW.directory AND NOT NEW.deleted AND NOT NEW.visitedDirectory
            BEGIN
                INSERT INTO unlistedKeptFolder (ocId) SELECT NEW.ocId WHERE NOT EXISTS (SELECT 1 FROM unlistedKeptFolder WHERE ocId = NEW.ocId);
            END
            """)
            // Nothing tells whether an earlier pin was listed to the end, so every pinned folder without a pinned one above it is listed again, and every one never listed.
            try db.execute(sql: """
            INSERT OR IGNORE INTO unlistedKeptFolder (ocId)
            SELECT ocId FROM itemMetadata AS folder WHERE keepDownloaded AND directory AND NOT deleted AND (NOT visitedDirectory OR NOT EXISTS (
                SELECT 1 FROM itemMetadata AS parent WHERE parent.keepDownloaded AND parent.directory AND NOT parent.deleted
                AND parent.normalizedServerUrl || '/' || parent.normalizedFileName = folder.normalizedServerUrl
            ))
            """)
            // A failed download can have been of a newer version.
            try db.execute(sql: "UPDATE itemMetadata SET contentsOutdated = 1 WHERE downloaded AND ocId IN (SELECT itemIdentifier FROM openFailure WHERE operation = 4)")
        }

        // Outside ``ItemMetadataRecord``, so that no writer of a row changes it: see ``KeepChoice``.
        migrator.registerMigration("v11_keepChoices") { db in
            try db.execute(sql: "ALTER TABLE itemMetadata ADD COLUMN keepChoice INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "CREATE INDEX itemMetadata_keepChoice ON itemMetadata (normalizedServerUrl, normalizedFileName) WHERE keepChoice != 0")
            // Serves the triggers which ask whether a folder above a row is left out.
            try db.execute(sql: "CREATE INDEX itemMetadata_leftOutFolder ON itemMetadata (normalizedServerUrl || '/' || normalizedFileName) WHERE keepChoice != 0 AND directory")
            // Serves the scan's question whether anything below a folder is on this Mac.
            try db.execute(sql: "CREATE INDEX itemMetadata_materialised ON itemMetadata (normalizedServerUrl) WHERE ((directory = 1 AND visitedDirectory = 1) OR (directory = 0 AND downloaded = 1)) AND deleted = 0")
            let hasKeptParent = """
            (EXISTS (SELECT 1 FROM itemMetadata AS parent WHERE parent.keepDownloaded AND parent.directory AND NOT parent.deleted
                AND parent.normalizedServerUrl || '/' || parent.normalizedFileName = NEW.normalizedServerUrl)
            OR EXISTS (SELECT 1 FROM itemMetadata AS root WHERE root.ocId = 'NSFileProviderRootContainerItemIdentifier' AND root.keepDownloaded
                AND root.normalizedServerUrl = NEW.normalizedServerUrl AND root.ocId != NEW.ocId))
            """
            // The folder directly above answers for most rows. Only if it does not, the left out folders with a shorter path are read.
            func isBelowLeftOut(_ row: String) -> String {
                let leftOutFolder = "SELECT 1 FROM itemMetadata AS folder WHERE folder.keepChoice != 0 AND folder.directory AND folder.keepChoice IN (1, 2) AND NOT folder.deleted"
                let path = "folder.normalizedServerUrl || '/' || folder.normalizedFileName"
                return """
                (EXISTS (\(leftOutFolder) AND \(path) = \(row).normalizedServerUrl)
                    OR EXISTS (\(leftOutFolder) AND \(path) < \(row).normalizedServerUrl AND substr(\(row).normalizedServerUrl, 1, length(\(path)) + 1) = \(path) || '/'))
                """
            }
            try db.execute(sql: "DROP TRIGGER itemMetadata_movedIntoKept")
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_movedIntoKept AFTER UPDATE OF serverUrl, normalizedServerUrl ON itemMetadata
            WHEN NEW.normalizedServerUrl IS NOT OLD.normalizedServerUrl AND NOT NEW.keepDownloaded AND NOT NEW.deleted AND NEW.keepChoice != 1 AND \(hasKeptParent)
            BEGIN
                UPDATE itemMetadata SET keepDownloaded = 1, keepChoice = 0 WHERE ocId = NEW.ocId;
            END
            """)
            try db.execute(sql: "DROP TRIGGER itemMetadata_storedIntoKept")
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_storedIntoKept AFTER INSERT ON itemMetadata
            WHEN NEW.directory AND NOT NEW.keepDownloaded AND NOT NEW.deleted AND NOT NEW.visitedDirectory AND NEW.keepChoice NOT IN (1, 2) AND \(hasKeptParent)
            BEGIN
                UPDATE itemMetadata SET keepDownloaded = 1 WHERE ocId = NEW.ocId;
            END
            """)
            // What is kept and is moved into a left out folder is left out. Not what stays below one, or what the user chose to keep there.
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_movedIntoLeftOut AFTER UPDATE OF serverUrl, normalizedServerUrl ON itemMetadata
            WHEN NEW.normalizedServerUrl IS NOT OLD.normalizedServerUrl AND NEW.keepDownloaded AND NOT NEW.deleted AND NEW.keepChoice != 3
                AND NOT \(hasKeptParent) AND \(isBelowLeftOut("NEW"))
            BEGIN
                UPDATE itemMetadata SET keepDownloaded = 0, keepChoice = 2 WHERE ocId = NEW.ocId;
            END
            """)
            // A row which is left out is never kept, whatever a writer read before it was left out.
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_staysLeftOut AFTER UPDATE OF keepDownloaded, keepChoice ON itemMetadata
            WHEN NEW.keepDownloaded AND NEW.keepChoice IN (1, 2)
            BEGIN
                UPDATE itemMetadata SET keepDownloaded = 0 WHERE ocId = NEW.ocId;
            END
            """)
            // A negative choice belongs to a row which another item replaced at its name. The choice was made for the name, so the new item takes it.
            // A folder set aside under a holding name keeps it as well, in case it only moved.
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_choiceTakenOver AFTER INSERT ON itemMetadata
            WHEN NOT NEW.deleted AND EXISTS (SELECT 1 FROM itemMetadata WHERE keepChoice != 0 AND keepChoice < 0
                AND normalizedServerUrl = NEW.normalizedServerUrl AND ocId != NEW.ocId
                AND normalizedFileName >= NEW.normalizedFileName AND normalizedFileName < NEW.normalizedFileName || char(2)
                    AND (normalizedFileName = NEW.normalizedFileName OR normalizedFileName = NEW.normalizedFileName || char(1) || ocId))
            BEGIN
                UPDATE itemMetadata SET keepChoice = (SELECT -MIN(keepChoice) FROM itemMetadata WHERE keepChoice != 0 AND keepChoice < 0
                    AND normalizedServerUrl = NEW.normalizedServerUrl AND ocId != NEW.ocId
                    AND normalizedFileName >= NEW.normalizedFileName AND normalizedFileName < NEW.normalizedFileName || char(2)
                    AND (normalizedFileName = NEW.normalizedFileName OR normalizedFileName = NEW.normalizedFileName || char(1) || ocId)) WHERE ocId = NEW.ocId;
                UPDATE itemMetadata SET keepChoice = 0 WHERE keepChoice != 0 AND keepChoice < 0
                    AND normalizedServerUrl = NEW.normalizedServerUrl AND normalizedFileName = NEW.normalizedFileName;
            END
            """)
            try db.execute(sql: """
            CREATE TRIGGER itemMetadata_choiceRevived AFTER UPDATE OF deleted ON itemMetadata
            WHEN OLD.deleted AND NOT NEW.deleted AND NEW.keepChoice < 0
            BEGIN
                UPDATE itemMetadata SET keepChoice = -keepChoice WHERE ocId = NEW.ocId;
            END
            """)
        }

        return migrator
    }
}
