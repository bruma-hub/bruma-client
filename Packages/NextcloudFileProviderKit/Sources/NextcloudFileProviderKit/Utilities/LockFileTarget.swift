//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// The names of the lock file which Microsoft Office can create for a document.
///
/// Some programs put `~$` before the whole name. Word also drops the first character of a name with seven characters before the extension, and the first two of a longer one: `~$onthly.docx`, `~$cument.docx`. Which program does what is not documented, so both names count.
///
func officeLockFileNames(forDocument document: String) -> Set<String> {
    let dropped = min(max((document as NSString).deletingPathExtension.count - 6, 0), 2)
    return ["~$" + document, "~$" + document.dropFirst(dropped)]
}

///
/// Whether an application which has the document open creates a lock file with this name beside it.
///
func isLockFile(_ lockFilename: String, ofDocument document: String) -> Bool {
    let documentBaseName = (document as NSString).deletingPathExtension
    let documentExtension = (document as NSString).pathExtension.lowercased()

    if isAdobeLockFileName(lockFilename) {
        let lockExtension = (lockFilename as NSString).pathExtension.lowercased()
        return adobeLockFileDocumentExtensions[lockExtension]?.contains(documentExtension) == true
            && adobeLockFileDocumentBaseName(lockFilename) == documentBaseName
    }

    if isAutoCADLockFileName(lockFilename) {
        return documentExtension == autoCADDocumentExtension
            && (lockFilename as NSString).deletingPathExtension == documentBaseName
    }

    return officeLockFileNames(forDocument: document).contains(lockFilename) || lockFilename == ".~lock.\(document)#"
}

///
/// Resolve the document guarded by a lock file, regardless of the application that created it.
///
/// Only a document in the folder of the lock file is meant. Several can fit, because some applications shorten the name or leave out its extension. Then none is returned, as locking the wrong one keeps others from editing it.
///
/// - Parameters:
///     - lockFilename: The lock file name.
///     - parentServerUrl: The server URL of the directory containing the lock file.
///     - dbManager: The database manager to use for looking up files.
///
/// - Returns: The guarded document's file name as the server spells it, or `nil` if it cannot be determined.
///
public func lockFileTargetName(forLockFileName lockFilename: String, parentServerUrl: String, dbManager: FilesDatabaseManager) -> String? {
    let documents = dbManager.fileNames(inDirectory: parentServerUrl).filter { isLockFile(lockFilename, ofDocument: $0) }

    return documents.count == 1 ? documents[0] : nil
}
