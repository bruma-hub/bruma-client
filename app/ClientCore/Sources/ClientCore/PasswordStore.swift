// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Security

public protocol PasswordStore: Sendable {
    func password(for account: Account.ID) throws -> String?
    func save(_ password: String, for account: Account.ID) throws
    func deletePassword(for account: Account.ID) throws
}

public struct KeychainError: LocalizedError {
    public let status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }

    public var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error"
        return "\(message) (\(status))"
    }
}

public struct KeychainPasswordStore: PasswordStore {
    private let service: String

    public init(service: String) {
        // A query with an empty service matches the items of other apps.
        precondition(!service.isEmpty, "The Keychain service must not be empty")
        self.service = service
    }

    public func password(for account: Account.ID) throws -> String? {
        var query = query(for: account)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw KeychainError(status: errSecDecode)
        }
        return password
    }

    public func save(_ password: String, for account: Account.ID) throws {
        var item = query(for: account)
        let value = [kSecValueData: Data(password.utf8)]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(value) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func deletePassword(for account: Account.ID) throws {
        let status = SecItemDelete(query(for: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private func query(for account: Account.ID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account.uuidString]
    }
}
