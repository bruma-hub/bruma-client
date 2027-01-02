//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Darwin
import Foundation
import NextcloudKit

/// The copy of a file which is uploaded in chunks, so that all of them are of one version however often the file is saved meanwhile.
///
/// On APFS it is a clone, which takes no room until the file changes. It lasts as long as one attempt: a resumed upload makes
/// another one and tells by the checksum of the whole file whether it has the same version.
struct UploadClone {
    /// Not for the upload, which writes a few records, but so that none starts on a disk on which those or a save would
    /// fail. Room for a save which rewrites five chunks of the default size while the file goes up, and small, because
    /// uploading and then removing the download is how a user makes room.
    static let reservedBytes: Int64 = 500_000_000

    /// Begins the name of the directory of a clone, which the removal of leftovers looks for.
    static let directoryPrefix = ".upload-"

    let url: URL

    /// Locked while the clone is in use. The system releases it when the process ends in any way.
    private var hold: Int32 = -1

    init(
        of source: URL,
        in parent: URL,
        freeBytes: (URL) -> Int64? = UploadClone.freeBytes(at:),
        canClone: (URL, URL) -> Bool = UploadClone.canClone(_:into:),
        copy: (URL, URL) throws -> Void = UploadClone.copy(_:to:)
    ) throws {
        let source = source.resolvingSymlinksInPath()
        let directory = parent.appendingPathComponent(Self.directoryPrefix + UUID().uuidString, isDirectory: true)
        url = directory.appendingPathComponent("contents", isDirectory: false)

        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) ?? 0
        let needed = Self.reservedBytes + (canClone(source, parent) ? 0 : size)
        if let free = freeBytes(parent), free < needed {
            throw NKError.errorChunkNoEnoughMemory
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            hold = open(directory.path, O_RDONLY)
            guard hold >= 0, flock(hold, LOCK_EX | LOCK_NB) == 0 else {
                throw NKError(error: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
            }
            var excluded = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? excluded.setResourceValues(values)
            try copy(source, url)
            guard try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 == size else {
                throw NKError.changedWhileRead
            }
        } catch {
            remove()
            throw error
        }
    }

    static func copy(_ source: URL, to destination: URL) throws {
        // Clones where the volume can, and copies where it cannot.
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            let code = errno
            throw code == ENOSPC || code == EDQUOT
                ? NKError(errorCode: Int(code), errorDescription: String(cString: strerror(code)), kind: .localStorageFull)
                : NKError(error: NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
        }
        // A locked file would give a clone which cannot be removed. Only those flags are cleared, because clearing the
        // one of a transparently compressed file empties it.
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        var info = stat()
        if stat(destination.path, &info) == 0, info.st_flags & locks != 0 {
            _ = chflags(destination.path, info.st_flags & ~locks)
        }
    }

    /// Whether a running upload, of this or another process, holds the clone in this directory.
    static func isHeld(_ directory: URL) -> Bool {
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
    }

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        if hold >= 0 { close(hold) }
    }

    static func canClone(_ source: URL, into directory: URL) -> Bool {
        var from = stat(), to = stat()
        guard stat(source.path, &from) == 0, stat(directory.path, &to) == 0, from.st_dev == to.st_dev else { return false }
        return (try? directory.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
    }

    /// `nil` when the volume does not say.
    static func freeBytes(at directory: URL) -> Int64? {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Some volumes answer 0 for the first.
        return [values?.volumeAvailableCapacityForImportantUsage, values?.volumeAvailableCapacity.map(Int64.init)].compactMap(\.self).max()
    }
}
