// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct AccountStore: Sendable {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Tells a missing file from an empty list; both load as no accounts.
    public var fileExists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false))
    }

    public func load() throws -> [Account] {
        let data: Data
        // Only a missing file means no accounts: any other failure must not make every folder look orphaned.
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let accounts = try JSONDecoder().decode([Account].self, from: data)
        guard Set(accounts.map(\.id)).count == accounts.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Two accounts have the same ID"))
        }
        return accounts
    }

    public func save(_ accounts: [Account]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(accounts).write(to: fileURL, options: .atomic)
    }
}

public enum Reconciliation {
    public struct Plan: Equatable {
        public var add: [Account]
        public var remove: [UUID]
    }

    public static func plan(accounts: [Account], domainIDs: [UUID]) -> Plan {
        let domains = Set(domainIDs)
        let known = Set(accounts.map(\.id))
        return Plan(
            add: accounts.filter { !domains.contains($0.id) },
            remove: domainIDs.filter { !known.contains($0) }
        )
    }
}
