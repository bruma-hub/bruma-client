//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudShareWire

/// A share as the server listed it.
struct ListedShare {
    var summary: ShareSummary
    var permissions: Int
}

/// The requests about shares, with the account's password, and what of their answers the sheet gets.
struct ShareRequests {
    private static let api = "ocs/v2.php/apps/files_sharing/api/v1"

    private let remote: any RemoteInterface
    private let account: Account
    private let logger: FileProviderLogger

    init(remote: any RemoteInterface, account: Account, log: any FileProviderLogging) {
        self.remote = remote
        self.account = account
        logger = FileProviderLogger(category: "ShareRequests", log: log)
    }

    /// The shares the sheet manages, and how many others there are, such as by email or with a team.
    func shares(of path: String) async throws -> (managed: [ListedShare], others: Int) {
        let query = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "reshares", value: "true")]
        let data = try await send("GET", "shares", query: query)

        // Anything else could hide a share.
        guard let entries = data as? [Any] else {
            throw CommandRefusal.unreachable
        }

        let managed = entries.compactMap { ($0 as? [String: Any]).flatMap(listed) }
        return (managed, entries.count - managed.count)
    }

    func create(_ draft: ShareDraft, of path: String, permissions: Int) async throws -> ShareSummary {
        var form = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "shareType", value: String(draft.kind.rawValue))]

        if let recipient = draft.recipient {
            form.append(.init(name: "shareWith", value: recipient))
        }

        form.append(.init(name: "permissions", value: String(permissions)))

        if let password = draft.password {
            form.append(.init(name: "password", value: password.revealed))
        }

        if let expiry = draft.expiry {
            form.append(.init(name: "expireDate", value: expiry))
        }

        let data = try await send("POST", "shares", form: form, password: draft.password)

        guard let share = (data as? [String: Any]).flatMap(listed) else {
            throw CommandRefusal.unreachable
        }

        return share.summary
    }

    /// Only what is to change is sent, so the server keeps the rest.
    func update(_ id: String, permissions: Int?, password: Change<Secret>, expiry: Change<String>) async throws {
        var form: [URLQueryItem] = []
        var secret: Secret?

        if let permissions {
            form.append(.init(name: "permissions", value: String(permissions)))
        }

        switch password {
            case .keep: break
            case let .set(password):
                secret = password
                form.append(.init(name: "password", value: password.revealed))
            case .remove: form.append(.init(name: "password", value: ""))
        }

        switch expiry {
            case .keep: break
            case let .set(day): form.append(.init(name: "expireDate", value: day))
            case .remove: form.append(.init(name: "expireDate", value: ""))
        }

        guard !form.isEmpty else { return }

        _ = try await send("PUT", "shares/" + checked(id), form: form, password: secret)
    }

    func delete(_ id: String) async throws {
        _ = try await send("DELETE", "shares/" + checked(id))
    }

    func sharees(matching text: String, isFolder: Bool) async throws -> [Sharee] {
        let query = [
            URLQueryItem(name: "search", value: text), URLQueryItem(name: "itemType", value: isFolder ? "folder" : "file"),
            URLQueryItem(name: "perPage", value: "50"), URLQueryItem(name: "lookup", value: "false")
        ]
        // Anything else is not an answer, rather than nobody found.
        guard let data = try await send("GET", "sharees", query: query) as? [String: Any] else {
            throw CommandRefusal.unreachable
        }

        let exact = data["exact"] as? [String: Any] ?? [:]
        var found: [Sharee] = []

        for list in [exact["users"], exact["groups"], data["users"], data["groups"]] {
            for entry in list as? [[String: Any]] ?? [] {
                guard let value = entry["value"] as? [String: Any],
                      let kind = number(value["shareType"]).flatMap { ShareKind(rawValue: $0) }, kind != .link,
                      let id = value["shareWith"] as? String,
                      !found.contains(where: { $0.kind == kind && $0.id == id })
                else { continue }

                found.append(Sharee(kind: kind, id: id, name: entry["label"] as? String ?? id))
            }
        }

        return found
    }

    private func checked(_ id: String) throws -> String {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw CommandRefusal.unreachable
        }

        return id
    }

    private func number(_ value: Any?) -> Int? {
        value as? Int ?? (value as? String).flatMap { Int($0) }
    }

    /// The hash of a link's password, which the server lists in two places, goes no further than this.
    private func listed(_ share: [String: Any]) -> ListedShare? {
        guard let id = number(share["id"]),
              let kind = number(share["share_type"]).flatMap { ShareKind(rawValue: $0) },
              let permissions = number(share["permissions"])
        else { return nil }

        let isLink = kind == .link
        let summary = ShareSummary(
            id: String(id),
            kind: kind,
            recipientName: isLink ? "" : share["share_with_displayname"] as? String ?? share["share_with"] as? String ?? "",
            canEdit: ShareRules.canEdit(permissions),
            hasPassword: isLink && (share["password"] as? String)?.isEmpty == false,
            expiry: (share["expiration"] as? String).map { String($0.prefix(10)) },
            link: isLink ? share["url"] as? String : nil,
            isMine: share["uid_owner"] as? String == account.id,
            canChangeEditing: ShareRules.canChangeEditing(permissions)
        )
        return ListedShare(summary: summary, permissions: permissions)
    }

    /// A short password is often part of an ordinary word, so it counts only where it stands alone.
    private static func repeats(_ message: String, _ password: String) -> Bool {
        guard password.count < 8 else { return message.contains(password) }

        let alone = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: password) + "(?![\\p{L}\\p{N}])"
        return !password.isEmpty && message.range(of: alone, options: .regularExpression) != nil
    }

    /// The data of a successful answer.
    private func send(
        _ method: String, _ path: String, query: [URLQueryItem] = [], form: [URLQueryItem] = [], password: Secret? = nil
    ) async throws -> Any? {
        let request = OCSRequest(method: method, path: Self.api + "/" + path, query: query + [.init(name: "format", value: "json")], form: form)
        let response = await remote.sendOCS(request, account: account)
        let ocs = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["ocs"] as? [String: Any]

        if let status = response.status, 200 ..< 300 ~= status, let ocs {
            return ocs["data"]
        }

        logger.error("A \(method) request about shares got status \(response.status ?? 0).")

        if response.status == 401 {
            throw NSFileProviderError(.notAuthenticated)
        }

        guard let message = (ocs?["meta"] as? [String: Any])?["message"] as? String, !message.isEmpty else {
            throw CommandRefusal.unreachable
        }

        // A server could repeat what was sent to it.
        if let password, Self.repeats(message, password.revealed) {
            throw CommandRefusal.refused
        }

        throw CommandRefusal.error(message)
    }
}
