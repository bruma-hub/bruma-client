// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
import Foundation
import NextcloudKit

struct CreateUploadChecksum {
    let checksums: [String]
    let size: Int64?
    let modificationDate: Date?

    func contains(digest: String) -> Bool {
        guard let header = Self.header(forBase64Digest: digest) else { return false }
        return checksums.contains(header.lowercased())
    }

    /// Nextcloud reports the DAV modification time to whole seconds.
    func matchesMetadata(size: Int64, modifiedAt date: Date?, savedDate: Date? = nil) -> Bool {
        guard self.size == size,
              let date,
              date.timeIntervalSince1970 > 0,
              let seconds = modificationDate?.timeIntervalSince1970,
              seconds == date.timeIntervalSince1970.rounded(.towardZero)
        else { return false }
        guard let savedDate else { return true }
        return seconds > 0 && seconds == savedDate.timeIntervalSince1970.rounded(.towardZero)
    }

    private static let readBufferSize = 1024 * 1024

    static func header(forFileAt path: String, cancellation: NetworkOperationCancellation) throws -> String {
        let (digest, _) = try digest(forFileAt: URL(fileURLWithPath: path)) {
            try cancellation.checkCancellation()
            try Task.checkCancellation()
        }
        return header(for: digest)
    }

    static func header(forBase64Digest digest: String) -> String? {
        guard let bytes = Data(base64Encoded: digest), bytes.count == SHA256.Digest.byteCount else { return nil }
        return header(for: bytes)
    }

    static func base64Digest(ofHeader header: String) -> String? {
        let prefix = "SHA256:"
        let hex = Array(header.dropFirst(prefix.count).utf8)
        guard header.hasPrefix(prefix), hex.count == 2 * SHA256.Digest.byteCount else { return nil }
        let bytes = stride(from: 0, to: hex.count, by: 2).compactMap { UInt8(String(decoding: hex[$0 ..< $0 + 2], as: UTF8.self), radix: 16) }
        return bytes.count == SHA256.Digest.byteCount ? Data(bytes).base64EncodedString() : nil
    }

    private static func header(for digest: Data, algorithm: String = "SHA256") -> String {
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(algorithm):\(hex)"
    }

    /// Whether the server's contents are those of the file, or `nil` when what it lists does not tell. A SHA-1 proves the most; the other algorithms the server accepts prove less.
    func matches(contentsOf url: URL, checkCancellation: () throws -> Void) throws -> Bool? {
        if let size, try url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) != size { return false }
        func matches(_ hash: (some HashFunction).Type, _ algorithm: String) throws -> Bool? {
            guard checksums.contains(where: { $0.hasPrefix(algorithm.lowercased() + ":") }) else { return nil }
            let (digest, _) = try Self.digest(forFileAt: url, using: hash, checkCancellation: checkCancellation)
            return checksums.contains(Self.header(for: digest, algorithm: algorithm).lowercased())
        }
        return try matches(SHA256.self, "SHA256") ?? matches(Insecure.SHA1.self, "SHA1")
    }

    /// Read a file once to get its digest, SHA-256 by default, and the size of the same bytes.
    ///
    /// - Parameters:
    ///   - url: The local file to read.
    ///   - hash: The algorithm of the digest.
    ///   - checkCancellation: A check that may throw before each read.
    /// - Returns: The raw digest and the number of bytes hashed.
    /// - Throws: A file error or an error from `checkCancellation`.
    static func digest<Hash: HashFunction>(forFileAt url: URL, using _: Hash.Type = SHA256.self, checkCancellation: () throws -> Void) throws -> (digest: Data, size: Int64) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }

        var hash = Hash()
        var size: Int64 = 0
        while true {
            let byteCount = try autoreleasepool {
                try checkCancellation()
                guard let bytes = try file.read(upToCount: readBufferSize), !bytes.isEmpty else { return 0 }
                hash.update(data: bytes)
                return bytes.count
            }
            guard byteCount > 0 else { break }
            size += Int64(byteCount)
        }
        return (Data(hash.finalize()), size)
    }

    /// - Throws: A file error, which says nothing about the contents, or an error from `checkCancellation`.
    static func haveSameContents(_ url: URL, _ otherURL: URL, checkCancellation: () throws -> Void) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let otherFile = try FileHandle(forReadingFrom: otherURL)
        defer { try? otherFile.close() }
        while true {
            let hasMore: Bool? = try autoreleasepool {
                try checkCancellation()
                let bytes = try file.read(upToCount: readBufferSize) ?? Data()
                guard try bytes == otherFile.read(upToCount: readBufferSize) ?? Data() else { return nil }
                return !bytes.isEmpty
            }
            guard let hasMore else { return false }
            if !hasMore { return true }
        }
    }

    static func listed(
        metadata: SendableItemMetadata,
        responseBody: Data?
    ) -> Self? {
        guard let responseBody else {
            let checksums = metadata.checksums.split(whereSeparator: \.isWhitespace)
                .map { $0.lowercased() }
            return Self(checksums: checksums, size: nil, modificationDate: nil)
        }

        // The checksums are child elements of their container, so the response is parsed here.
        let dav = "DAV:"
        let ownCloud = "http://owncloud.org/ns"
        guard !responseBody.isEmpty,
              let document = try? XMLDocument(data: responseBody, options: [.nodeLoadExternalEntitiesNever]),
              let responses = document.rootElement()?.elements(forLocalName: "response", uri: dav),
              responses.count == 1,
              let response = responses.first
        else {
            return nil
        }

        let properties = response.elements(forLocalName: "propstat", uri: dav).compactMap { propstat -> XMLElement? in
            let status = propstat.elements(forLocalName: "status", uri: dav).first?.stringValue
            guard status?.split(separator: " ").dropFirst().first == "200" else { return nil }
            return propstat.elements(forLocalName: "prop", uri: dav).first
        }
        guard properties.contains(where: { $0.elements(forLocalName: "id", uri: ownCloud).first?.stringValue == metadata.ocId }) else {
            return nil
        }

        let checksums = properties
            .flatMap { $0.elements(forLocalName: "checksums", uri: ownCloud) }
            .flatMap { $0.elements(forLocalName: "checksum", uri: ownCloud) }
            .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        // Omitted properties arrive as defaults.
        let size = properties.lazy.compactMap {
            $0.elements(forLocalName: "getcontentlength", uri: dav).first?.stringValue.flatMap { Int64($0) }
        }.first
        let modificationDate = properties.lazy.compactMap {
            $0.elements(forLocalName: "getlastmodified", uri: dav).first?.stringValue?
                .parsedDate(using: "EEE, dd MMM y HH:mm:ss zzz")
        }.first
        return Self(checksums: checksums, size: size, modificationDate: modificationDate)
    }
}
