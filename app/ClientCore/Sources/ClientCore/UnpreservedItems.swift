// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Symbolic links, and empty folders inside packages or never uploaded. macOS leaves them out when it preserves the
/// files of a removed folder, and an app without them does not work.
public struct UnpreservedItems: Codable, Equatable, Sendable {
    public struct Unreadable: Error, Equatable {
        /// Relative to the folder.
        public let path: String

        public init(path: String) { self.path = path }
    }

    /// The destinations by path, relative to the folder.
    public private(set) var links: [String: String] = [:]
    public private(set) var emptyFolders: Set<String> = []

    public var paths: [String] { (Array(links.keys) + emptyFolders).sorted() }

    /// Throws `Unreadable` if some of the folder cannot be read.
    ///
    /// - Parameter isOnlyHere: Whether an item was never uploaded.
    public init(in folder: URL, isOnlyHere: (URL) throws -> Bool = Self.isOnlyHere) throws {
        try read("", in: folder, isInPackage: false, isOnlyHere: isOnlyHere)
    }

    /// As macOS knows it; it marks ignored items as excluded, and says nothing about their upload.
    public static func isOnlyHere(_ item: URL) throws -> Bool {
        let values = try item.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemIsExcludedFromSyncKey])
        return values.ubiquitousItemIsUploaded == false || values.ubiquitousItemIsExcludedFromSync == true
    }

    private mutating func read(
        _ path: String, in folder: URL, isInPackage: Bool, isOnlyHere: (URL) throws -> Bool
    ) throws {
        let location = path.isEmpty ? folder : folder.appending(path: path)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: location.path(percentEncoded: false))
        } catch CocoaError.fileReadNoSuchFile where !path.isEmpty {
            return
        } catch {
            throw Unreadable(path: path)
        }
        if names.isEmpty, !path.isEmpty, try Self.reading(path, { try isInPackage || isOnlyHere(location) }) {
            emptyFolders.insert(path)
        }
        for name in names {
            let itemPath = path.isEmpty ? name : "\(path)/\(name)"
            let item = folder.appending(path: itemPath)
            var status = stat()
            guard lstat(item.path(percentEncoded: false), &status) == 0 else {
                if errno == ENOENT { continue }
                throw Unreadable(path: itemPath)
            }
            switch status.st_mode & S_IFMT {
                case S_IFLNK:
                    links[itemPath] = try Self.reading(itemPath) {
                        try FileManager.default.destinationOfSymbolicLink(atPath: item.path(percentEncoded: false))
                    }
                // Reading a folder that was not downloaded would download it, and it holds nothing of this Mac alone.
                case S_IFDIR where status.st_flags & UInt32(SF_DATALESS) == 0:
                    let isPackage = try isInPackage || Self.reading(itemPath) {
                        try item.resourceValues(forKeys: [.isPackageKey]).isPackage == true
                    }
                    try read(itemPath, in: folder, isInPackage: isPackage, isOnlyHere: isOnlyHere)
                default:
                    break
            }
        }
    }

    private static func reading<Value>(_ path: String, _ read: () throws -> Value) throws -> Value {
        do { return try read() } catch { throw Unreadable(path: path) }
    }

    /// Returns the paths of those that are missing afterwards. Replaces nothing.
    public func restore(in folder: URL) -> [String] {
        let files = FileManager.default
        var missing: [String] = []
        for path in emptyFolders.sorted() {
            do {
                try files.createDirectory(at: folder.appending(path: path), withIntermediateDirectories: true)
            } catch {
                missing.append(path)
            }
        }
        for (path, destination) in links.sorted(by: { $0.key < $1.key }) {
            let link = folder.appending(path: path)
            let linkPath = link.path(percentEncoded: false)
            try? files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? files.createSymbolicLink(atPath: linkPath, withDestinationPath: destination)
            if (try? files.destinationOfSymbolicLink(atPath: linkPath)) != destination { missing.append(path) }
        }
        return missing
    }
}
