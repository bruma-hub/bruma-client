//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

///
/// Generation of the on-disk format of the metadata database.
///
/// Bump it together with every migration registered in ``DatabaseSchema``. It is recorded in the file as `PRAGMA user_version` and in the domain's defaults, so a build which meets a newer store than it understands can ask the user instead of misreading it.
///
enum StoreVersion {
    /// Version 5 changes no table. It has macOS read again which folder holds what is in a trashed folder.
    ///
    /// Version 6 adds the questions about held changes, version 7 those about versions on the server, version 8 which items have an edit that was not uploaded, version 9 the uploads and deletions the user canceled, version 10 which pinned folders are not listed yet and which downloaded files are older than the server's, version 11 what the user left out of a kept folder.
    static let current = 11
}
