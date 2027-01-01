//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import OSLog

/// Lock file extensions created by Adobe applications, mapped to the document extension(s)
/// the lock file may guard.
///
/// Unlike Microsoft Office (`~$…`) and LibreOffice (`.~lock.…#`) lock files, Adobe lock file
/// names do not encode the guarded document's own extension — only its base name — so the
/// document has to be located among the lock file's siblings. These extensions are exclusively
/// used for transient lock files (no legitimate user document uses them), which makes matching
/// by extension safe from false positives.
///
/// - `idlk`: InDesign documents (`indd`) and InCopy stories (`icml`).
/// - `prlock`: Premiere Pro projects (`prproj`).
let adobeLockFileDocumentExtensions: [String: [String]] = [
    "idlk": ["indd", "icml"],
    "prlock": ["prproj"]
]

/// Lock file extensions created by AutoCAD.
///
/// AutoCAD creates `.dwl` (plain text) and `.dwl2` (XML) lock files when a `.dwg` drawing is
/// opened. Unlike Adobe lock files, the lock file shares the exact same base name as the
/// document — only the extension differs — so the guarded document is resolved by simply
/// replacing the lock extension with `.dwg`. Both lock files are deleted when the drawing
/// is closed.
let autoCADLockFileExtensions: Set<String> = ["dwl", "dwl2"]

/// The document extension guarded by AutoCAD lock files.
let autoCADDocumentExtension = "dwg"

///
/// Determine whether the given filename is a lock file as created by Adobe applications like InDesign or Premiere Pro.
///
/// - Parameters:
///     - filename: The filename to check.
///
/// - Returns: `true` if the filename is an Adobe lock file, `false` otherwise.
///
public func isAdobeLockFileName(_ filename: String) -> Bool {
    adobeLockFileDocumentExtensions.keys.contains((filename as NSString).pathExtension.lowercased())
}

///
/// Determine whether the given filename is a lock file as created by AutoCAD.
///
/// - Parameters:
///     - filename: The filename to check.
///
/// - Returns: `true` if the filename is an AutoCAD lock file, `false` otherwise.
///
public func isAutoCADLockFileName(_ filename: String) -> Bool {
    autoCADLockFileExtensions.contains((filename as NSString).pathExtension.lowercased())
}

///
/// Determine whether the given filename is a lock file as created by certain applications like Microsoft Office, LibreOffice, Adobe or AutoCAD.
///
/// - Parameters:
///     - filename: The filename to check.
///
/// - Returns: `true` if the filename is a lock file, `false` otherwise.
///
public func isLockFileName(_ filename: String) -> Bool {
    // Microsoft Office lock files
    filename.hasPrefix("~$") ||
        // LibreOffice lock files
        (filename.hasPrefix(".~lock.") && filename.hasSuffix("#")) ||
        // Adobe lock files
        isAdobeLockFileName(filename) ||
        // AutoCAD lock files
        isAutoCADLockFileName(filename)
}

///
/// Extract the document base name embedded in an Adobe lock file name.
///
/// - Example for InDesign / InCopy: `Test` is extracted from `~Test~0kjyv(.idlk`.
/// - Example for Premiere Pro: `Test` is extracted from `Test.prlock`.
///
/// Adobe lock file names drop the guarded document's own extension, so only the base name can
/// be recovered here. The matching document is resolved separately via ``isLockFile(_:ofDocument:)``.
///
/// - Returns: The document base name, or `nil` if it cannot be determined.
///
func adobeLockFileDocumentBaseName(_ lockFilename: String) -> String? {
    let ext = (lockFilename as NSString).pathExtension.lowercased()
    var stem = (lockFilename as NSString).deletingPathExtension

    switch ext {
        case "idlk":
            // InDesign / InCopy: `~{base name}~{random token}(.idlk`.
            if stem.hasPrefix("~") {
                stem.removeFirst()
            }

            if stem.hasSuffix("(") {
                stem.removeLast()
            }

            // The random token is the part after the last `~`; the base name is everything before it.
            if let lastTilde = stem.lastIndex(of: "~") {
                stem = String(stem[..<lastTilde])
            }

            return stem.isEmpty ? nil : stem
        case "prlock":
            // Premiere Pro: `{base name}.prlock`.
            return stem.isEmpty ? nil : stem
        default:
            return nil
    }
}

///
/// The names of the other AutoCAD lock files for the same document, or none for a lock file of another application.
///
/// AutoCAD creates `.dwl` and `.dwl2` as a pair. The guarded document must only be unlocked on the server when **both** are gone.
///
func autoCADSiblingLockFileNames(of lockFilename: String) -> [String] {
    guard isAutoCADLockFileName(lockFilename) else { return [] }
    let baseName = (lockFilename as NSString).deletingPathExtension
    return autoCADLockFileExtensions.subtracting([(lockFilename as NSString).pathExtension.lowercased()]).map { baseName + "." + $0 }
}
