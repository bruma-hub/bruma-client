// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Symbolic links, and empty folders inside packages or never uploaded. macOS leaves them out when it preserves the
/// files of a removed folder, and an app without them does not work. Files which exist only here can be copied too.
public struct UnpreservedItems: Codable, Equatable, Sendable {
    public struct Unreadable: Error, Equatable {
        /// Relative to the folder.
        public let path: String

        public init(path: String) { self.path = path }
    }

    /// The destinations by path, relative to the folder.
    public private(set) var links: [String: String] = [:]
    public private(set) var emptyFolders: Set<String> = []
    /// Files to be copied before the removal, not to depend on macOS keeping them. Nil if none were asked for.
    public private(set) var files: Set<String>?

    public var paths: [String] { (Array(links.keys) + emptyFolders).sorted() }

    /// Throws `Unreadable` if some of the folder cannot be read.
    ///
    /// - Parameters:
    ///   - isOnlyHere: Whether an item was never uploaded.
    ///   - isUnsent: Whether the server lacks what a file or package has here; if given, ``files`` lists those.
    public init(
        in folder: URL, isOnlyHere: (URL) throws -> Bool = Self.isOnlyHere, isUnsent: ((URL) throws -> Bool)? = nil
    ) throws {
        files = isUnsent == nil ? nil : []
        try read("", in: folder, package: nil, isOnlyHere: isOnlyHere, isUnsent: isUnsent)
    }

    /// As macOS knows it; it marks ignored items as excluded, and says nothing about their upload.
    public static func isOnlyHere(_ item: URL) throws -> Bool {
        let values = try item.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemIsExcludedFromSyncKey])
        return values.ubiquitousItemIsUploaded == false || values.ubiquitousItemIsExcludedFromSync == true
    }

    /// Unlike ``isOnlyHere(_:)``, also true if macOS does not say that the item was uploaded.
    public static func isUnsent(_ item: URL) throws -> Bool {
        let values = try item.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemIsExcludedFromSyncKey])
        return values.ubiquitousItemIsUploaded != true || values.ubiquitousItemIsExcludedFromSync == true
    }

    /// `package` is nil outside packages, else whether the outermost one is unsent, which is all macOS knows of its files.
    private mutating func read(
        _ path: String, in folder: URL, package: Bool?, isOnlyHere: (URL) throws -> Bool, isUnsent: ((URL) throws -> Bool)?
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
        if names.isEmpty, !path.isEmpty, try Self.reading(path, { try package != nil || isOnlyHere(location) }) {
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
                    var inner = package
                    if inner == nil, try Self.reading(itemPath, { try item.resourceValues(forKeys: [.isPackageKey]).isPackage == true }) {
                        inner = try Self.reading(itemPath) { try isUnsent?(item) ?? false }
                    }
                    try read(itemPath, in: folder, package: inner, isOnlyHere: isOnlyHere, isUnsent: isUnsent)
                // A file which was not downloaded has nothing here to copy.
                case S_IFREG where status.st_flags & UInt32(SF_DATALESS) == 0 && name != ".DS_Store":
                    if let isUnsent, try Self.reading(itemPath, { try package ?? isUnsent(item) }) {
                        files?.insert(itemPath)
                    }
                default:
                    break
            }
        }
    }

    private static func reading<Value>(_ path: String, _ read: () throws -> Value) throws -> Value {
        do { return try read() } catch { throw Unreadable(path: path) }
    }

    /// Copies ``files`` to `copies`. Throws `Unreadable` for the first that cannot be copied.
    public func copyFiles(from folder: URL, to copies: URL) throws {
        for path in (files ?? []).sorted() {
            let copy = copies.appending(path: path)
            try Self.reading(path) {
                try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: folder.appending(path: path), to: copy)
            }
        }
    }

    /// Returns the paths of those that are missing afterwards. Replaces nothing.
    ///
    /// - Parameter copies: Where ``copyFiles(from:to:)`` put the files.
    public func restore(in folder: URL, copies: URL? = nil) -> [String] {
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
        if let copies {
            for path in (self.files ?? []).sorted() {
                if !Self.place(copies.appending(path: path), at: folder.appending(path: path)) { missing.append(path) }
            }
        }
        return missing
    }

    /// Puts a copy at `target`, or beside it under a numbered name if something else is there. Also true if no copy
    /// is left to put anywhere, because an earlier run placed it.
    private static func place(_ copy: URL, at target: URL) -> Bool {
        let files = FileManager.default
        let source = copy.path(percentEncoded: false)
        guard files.fileExists(atPath: source) else { return true }
        var destination = target
        var number = 2
        while files.fileExists(atPath: destination.path(percentEncoded: false)) {
            if files.contentsEqual(atPath: source, andPath: destination.path(percentEncoded: false)) { return true }
            let name = target.deletingPathExtension().lastPathComponent + " \(number)"
            destination = target.deletingLastPathComponent().appending(path: name)
            if !target.pathExtension.isEmpty { destination.appendPathExtension(target.pathExtension) }
            number += 1
        }
        do {
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: copy, to: destination)
            return true
        } catch {
            return false
        }
    }
}
