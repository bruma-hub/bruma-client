//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
import Foundation
@testable import NextcloudFileProviderKit
@testable import NextcloudKit
import os

/// A small Nextcloud server behind ``MockHTTPURLProtocol``, for tests which need NextcloudKit's own requests and parser.
final class DAVServerMock: Sendable {
    struct Entry {
        var number: Int
        var directory = false
        var etag: String
        var contents = Data()
        /// Listed only when set, as `oc:checksums` and `nc:upload_time`.
        var checksum: String?
        var uploadTime: Int?
        var isExternal = false
        /// What the server allows by default when nil.
        var permissions: String?
        var lockToken: String?
        var lockOwner = "user"
        /// 0 is a lock of a person, 2 one of a program which holds its token.
        var lockOwnerType = 2
        var lockTime = 1_700_000_000
        var lockTimeout = 9_000_000_000

        /// The server builds item identifiers from the padded file ID and its instance ID.
        var ocId: String {
            String(format: "%08ld", number) + DAVServerMock.instanceId
        }
    }

    struct Reply {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()

        /// The request stays open, as when a server stops answering.
        static let unanswered = Reply(status: 0)
        /// The request never reaches the server.
        static let offline = Reply(status: -1)
        /// The server carries the request out, and its answer gets lost on the way.
        static let lost = Reply(status: -2)

        static func page(_ status: Int) -> Reply {
            Reply(status: status, headers: ["Content-Type": "text/html"], body: Data("<html><body><p>Please sign in<br></body></html>".utf8))
        }
    }

    typealias Request = (method: String, path: String, headers: [String: String], body: Data)

    private struct State {
        var entries: [String: Entry]
        var requests: [Request] = []
        var acceptedPuts = 0
        var nextNumber = 9000
        var override: (@Sendable (Request) -> Reply?)?
        /// Chunks by upload folder and name.
        var uploads: [String: [String: Data]] = [:]
        /// Whether a write gives new ETags to the folders above it, as the server does.
        var changesFolders = false
        /// What a colleague writes to a file right before it is locked.
        var contentsBeforeLock: Data?
        var beforeAnswer: (@Sendable (Request) async -> Void)?
        /// What was deleted, by its name in the trash. Nil when the trash is not listed.
        var trash: [String: TrashedItem]?
    }

    private struct TrashedItem {
        let originalPath: String
        let deletedAt: Int
        /// Paths below the item, whose own path is empty.
        var entries: [String: Entry]
    }

    static let instanceId = "oc1a2b3c4d5e"

    let account: Account
    let kit = NextcloudKit()
    private let host: String
    private let state = OSAllocatedUnfairLock(uncheckedState: State(entries: ["": Entry(number: 2, directory: true, etag: "root-1")]))

    struct Features {
        /// Otherwise the capabilities do not say, as when the app for deleted files is disabled.
        var trash = false
        var locks = false
        var chunkSize: Int?

        var json: String {
            let files = [
                trash ? #""undelete":true"# : nil,
                locks ? #""locking":"1.0""# : nil,
                chunkSize.map { #""chunked_upload":{"max_size":\#($0),"max_parallel_count":1}"# }
            ].compactMap(\.self)
            return files.isEmpty ? "{}" : #"{"files":{\#(files.joined(separator: ","))}}"#
        }
    }

    init(majorVersion: Int = 32, features: Features = Features()) {
        host = "\(UUID().uuidString.lowercased()).example.invalid"
        account = Account(user: "login", id: "user", serverUrl: "https://" + host, password: "test")
        installSession()
        MockHTTPURLProtocol.setHandlers(
            forHost: host,
            start: { [self] http in
                let request = Self.parse(http.request)
                func respond() {
                    let reply = answer(request, majorVersion: majorVersion, features: features)
                    guard reply.status != Reply.unanswered.status else { return }
                    guard reply.status != Reply.offline.status else {
                        http.client?.urlProtocol(http, didFailWithError: URLError(.notConnectedToInternet))
                        return
                    }
                    http.respond(status: reply.status, headers: reply.headers, body: reply.body)
                }
                guard let beforeAnswer = state.withLockUnchecked({ $0.beforeAnswer }) else { return respond() }
                nonisolated(unsafe) let answerNow = respond
                Task {
                    await beforeAnswer(request)
                    answerNow()
                }
            },
            stop: { _ in }
        )
    }

    /// The session of the account, as after a sign-in.
    func installSession() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        kit.nkCommonInstance.nksessions = SynchronizedNKSessionArray([NKSession(
            nkCommonInstance: kit.nkCommonInstance,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            account: account.ncKitAccount,
            userAgent: "FileProvider-test",
            groupIdentifier: "",
            httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1,
            httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: Alamofire.Session(configuration: configuration)
        )])
    }

    /// Must be called at the end of a test, because the registered handlers keep the server alive.
    func stop() {
        MockHTTPURLProtocol.removeHandlers(forHost: host)
    }

    var requests: [Request] {
        state.withLockUnchecked { $0.requests }
    }

    /// So that a test counts only what comes from now on.
    func forgetRequests() { state.withLockUnchecked { $0.requests = [] } }

    func requests(method: String) -> [Request] {
        requests.filter { $0.method == method }
    }

    /// How many files the server stored, assembled chunks included.
    var acceptedPuts: Int { state.withLockUnchecked { $0.acceptedPuts } }

    /// The folders of uploads in chunks that were not put together.
    var chunkFolders: [String] { state.withLockUnchecked { Array($0.uploads.keys) } }

    /// As the server does with folders which nothing was added to for a day.
    func dropChunkFolders() { state.withLockUnchecked { $0.uploads = [:] } }

    /// One chunk is gone from every folder, which a server without a check of the total would put together all the same.
    func dropChunk(_ name: String) {
        state.withLockUnchecked { state in
            for folder in state.uploads.keys {
                state.uploads[folder]?[name] = nil
            }
        }
    }

    /// Entries by path below the files root, whose own path is empty.
    subscript(path: String) -> Entry? {
        get { state.withLockUnchecked { $0.entries[path] } }
        set { state.withLockUnchecked { $0.entries[path] = newValue } }
    }

    /// The contents of the files in a folder, by name.
    func files(in folder: String) -> [String: Data] {
        state.withLockUnchecked { state in
            let files = state.entries.filter { !$0.value.directory && ($0.key as NSString).deletingLastPathComponent == folder }
            return Dictionary(uniqueKeysWithValues: files.map { (($0.key as NSString).lastPathComponent, $0.value.contents) })
        }
    }

    /// Give a file or an empty folder another path, as after a rename or move by another client.
    func move(_ path: String, to destination: String) {
        state.withLockUnchecked { $0.entries[destination] = $0.entries.removeValue(forKey: path) }
    }

    /// Answer the matching requests in place of the server.
    func answer(with override: (@Sendable (Request) -> Reply?)?) {
        state.withLockUnchecked { $0.override = override }
    }

    func setListsTrash() {
        state.withLockUnchecked { $0.trash = [:] }
    }

    func emptyTrash() {
        state.withLockUnchecked { $0.trash = [:] }
    }

    /// Of the files that were deleted by themselves.
    var trashedContents: [Data] {
        state.withLockUnchecked { ($0.trash ?? [:]).values.compactMap { $0.entries[""].flatMap { $0.directory ? nil : $0.contents } } }
    }

    func setChangesFolders() {
        state.withLockUnchecked { $0.changesFolders = true }
    }

    /// Let something else happen between a request and its answer.
    func run(beforeAnswer: (@Sendable (Request) async -> Void)?) {
        state.withLockUnchecked { $0.beforeAnswer = beforeAnswer }
    }

    func writeBeforeNextLock(_ contents: Data) {
        state.withLockUnchecked { $0.contentsBeforeLock = contents }
    }

    private static func parse(_ request: URLRequest) -> Request {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        return (request.httpMethod ?? "", request.url?.path(percentEncoded: false) ?? "", request.allHTTPHeaderFields ?? [:], body)
    }

    private func answer(_ request: Request, majorVersion: Int, features: Features) -> Reply {
        var isLost = false
        let reply = state.withLockUnchecked { state in
            state.requests.append(request)
            if let reply = state.override?(request) {
                guard reply.status == Reply.lost.status else { return reply }
                isLost = true
            }
            return carryOut(request, majorVersion: majorVersion, features: features, in: &state)
        }
        return isLost ? Reply(status: 504) : reply
    }

    private func carryOut(_ request: Request, majorVersion: Int, features: Features, in state: inout State) -> Reply {
        if request.path.hasSuffix("/cloud/capabilities") {
            let body = #"{"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK"},"data":{"version":{"string":"\#(majorVersion).0.5","minor":0,"micro":5,"major":\#(majorVersion)},"capabilities":\#(features.json)}}}"#
            return Reply(status: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        }
        if request.method == "SEARCH" {
            let body = String(decoding: request.body, as: UTF8.self)
            let found = state.entries.first { !$0.key.isEmpty && body.contains(">\($0.value.number)<") }
            return multistatus(found.map { [$0] } ?? [])
        }
        var request = request
        if request.path.contains("/dav/uploads/") {
            guard let assembled = assemble(request, in: &state.uploads) else {
                return answerUpload(request, in: &state.uploads)
            }
            request = assembled
        }
        func touchFolders(above path: String) {
            guard state.changesFolders else { return }
            var folder = path
            while !folder.isEmpty {
                folder = (folder as NSString).deletingLastPathComponent
                state.nextNumber += 1
                state.entries[folder]?.etag = "folder-\(state.nextNumber)"
            }
        }
        let paths = Set(state.entries.keys)
        if let reply = Self.restore(request, in: &state.trash, to: &state.entries) {
            let restored = Set(state.entries.keys).subtracting(paths)
            restored.filter { !restored.contains(($0 as NSString).deletingLastPathComponent) }.forEach(touchFolders)
            return reply
        }
        if request.method == "DELETE", request.path.contains("/trashbin/") {
            let purged = state.trash?.removeValue(forKey: (request.path as NSString).lastPathComponent)
            return purged == nil ? Self.davError(404, "NotFound") : Reply(status: 204)
        }
        if let trash = state.trash, let reply = answerTrash(request, trash) {
            return reply
        }
        let root = "/remote.php/dav/files/" + account.id
        func filePath(_ path: String) -> String? {
            path.hasPrefix(root) ? path.dropFirst(root.count).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : nil
        }
        guard let path = filePath(request.path) else {
            return Self.davError(404, "NotFound")
        }
        let entry = state.entries[path]
        if let token = entry?.lockToken, ["PUT", "DELETE", "MOVE"].contains(request.method), request.headers["If"]?.contains(token) != true {
            return Self.davError(423, "Locked")
        }
        switch request.method {
            case "LOCK", "UNLOCK":
                guard entry != nil else { return Self.davError(404, "NotFound") }
                if let contents = state.contentsBeforeLock {
                    state.contentsBeforeLock = nil
                    state.entries[path]?.contents = contents
                    state.entries[path]?.checksum = nil
                    state.entries[path]?.uploadTime = 1_800_000_000
                }
                state.nextNumber += 1
                let etag = "lock-\(state.nextNumber)"
                let token = request.method == "LOCK" ? "files_lock/token" : nil
                state.entries[path]?.etag = etag
                state.entries[path]?.lockToken = token
                touchFolders(above: path)
                let lock = token.map { "\(Self.lockProperties(of: state.entries[path]!))<nc:lock-token>\($0)</nc:lock-token>" } ?? "<nc:lock></nc:lock>"
                let body = #"<?xml version="1.0"?><d:prop xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns">\#(lock)<d:getetag>&quot;\#(etag)&quot;</d:getetag></d:prop>"#
                return Reply(status: 200, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(body.utf8))
            case "MKCOL":
                guard entry == nil else { return Self.davError(405, "MethodNotAllowed") }
                guard state.entries[(path as NSString).deletingLastPathComponent] != nil else { return Self.davError(409, "Conflict") }
                state.nextNumber += 1
                let folder = Entry(number: state.nextNumber, directory: true, etag: "new-\(state.nextNumber)")
                state.entries[path] = folder
                touchFolders(above: path)
                return Reply(status: 201, headers: ["OC-FileId": folder.ocId])
            case "MOVE":
                guard entry != nil else { return Self.davError(404, "NotFound") }
                guard let destination = request.headers["Destination"].flatMap({ URL(string: $0)?.path(percentEncoded: false) }).flatMap(filePath) else {
                    return Self.davError(400, "BadRequest")
                }
                guard state.entries[destination] == nil else { return Self.davError(412, "PreconditionFailed") }
                for (key, value) in state.entries where key == path || key.hasPrefix(path + "/") {
                    state.entries[key] = nil
                    state.entries[destination + key.dropFirst(path.count)] = value
                }
                touchFolders(above: path)
                touchFolders(above: destination)
                return Reply(status: 201)
            case "PROPFIND":
                guard let entry else { return Self.davError(404, "NotFound") }
                let children = request.headers["Depth"] == "1"
                    ? state.entries.filter { !$0.key.isEmpty && ($0.key as NSString).deletingLastPathComponent == path }.sorted { $0.key < $1.key }
                    : []
                return multistatus([(key: path, value: entry)] + children)
            case "GET":
                guard let entry else { return Self.davError(404, "NotFound") }
                return Reply(status: 200, headers: ["ETag": "\"\(entry.etag)\"", "OC-ETag": "\"\(entry.etag)\""], body: entry.contents)
            case "DELETE":
                guard let entry else { return Self.davError(404, "NotFound") }
                if let condition = request.headers["If-Match"], condition != "\"\(entry.etag)\"" {
                    return Self.davError(412, "PreconditionFailed")
                }
                let deleted = state.entries.filter { $0.key == path || $0.key.hasPrefix(path + "/") }
                state.entries = state.entries.filter { deleted[$0.key] == nil }
                state.nextNumber += 1
                let deletedAt = 1_700_000_000 + state.nextNumber
                state.trash?["\((path as NSString).lastPathComponent).d\(deletedAt)"] = TrashedItem(
                    originalPath: path, deletedAt: deletedAt, entries: Dictionary(uniqueKeysWithValues: deleted.map { (String($0.key.dropFirst(path.count)), $0.value) })
                )
                touchFolders(above: path)
                return Reply(status: 204)
            case "PUT":
                let quotedETag = entry.map { "\"\($0.etag)\"" }
                if request.headers["If-None-Match"] == "*", entry != nil {
                    return Self.davError(412, "PreconditionFailed")
                }
                if let condition = request.headers["If-Match"], condition != quotedETag {
                    return Self.davError(412, "PreconditionFailed")
                }
                // `If: <url> (<token> ["etag"])`, as the assembly of chunks sends it.
                if let condition = request.headers["If"], let start = condition.range(of: "[\""), let end = condition.range(of: "\"]"),
                   String(condition[start.upperBound ..< end.lowerBound]) != entry?.etag
                {
                    return Self.davError(412, "PreconditionFailed")
                }
                guard state.entries[(path as NSString).deletingLastPathComponent] != nil else { return Self.davError(404, "NotFound") }
                state.nextNumber += 1
                var stored = entry ?? Entry(number: state.nextNumber, etag: "")
                stored.etag = "put-\(state.nextNumber)"
                stored.contents = request.body
                stored.checksum = request.headers["OC-Checksum"]
                stored.uploadTime = nil
                state.entries[path] = stored
                state.acceptedPuts += 1
                touchFolders(above: path)
                return Reply(status: entry == nil ? 201 : 204, headers: [
                    "OC-FileId": stored.ocId, "ETag": "\"\(stored.etag)\"", "OC-ETag": "\"\(stored.etag)\""
                ])
            default:
                return Self.davError(501, "NotImplemented")
        }
    }

    /// The upload which the MOVE of a complete set of chunks amounts to.
    private func assemble(_ request: Request, in uploads: inout [String: [String: Data]]) -> Request? {
        let parts = request.path.split(separator: "/")
        guard request.method == "MOVE", parts.last == ".file",
              let chunks = uploads.removeValue(forKey: String(parts[parts.count - 2])),
              let destination = request.headers["Destination"].flatMap({ URL(string: $0)?.path(percentEncoded: false) })
        else { return nil }
        let body = chunks.sorted { Int($0.key) ?? 0 < Int($1.key) ?? 0 }.reduce(into: Data()) { $0 += $1.value }
        var headers = request.headers
        if headers["Overwrite"] == "F" {
            headers["If-None-Match"] = "*"
        }
        return ("PUT", destination, headers, body)
    }

    private func answerUpload(_ request: Request, in uploads: inout [String: [String: Data]]) -> Reply {
        let parts = request.path.split(separator: "/").map(String.init)
        switch request.method {
            case "MKCOL" where uploads[parts[parts.count - 1]] != nil:
                return Self.davError(405, "MethodNotAllowed")
            case "MKCOL":
                uploads[parts[parts.count - 1]] = [:]
                return Reply(status: 201)
            case "PROPFIND" where uploads[parts[parts.count - 1]] != nil:
                let listing = """
                <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>\(request.path)/</d:href><d:propstat>\
                <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                """
                return Reply(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(listing.utf8))
            case "PUT":
                uploads[parts[parts.count - 2]]?[parts[parts.count - 1]] = request.body
                return Reply(status: 201)
            case "DELETE" where uploads.removeValue(forKey: parts[parts.count - 1]) != nil:
                return Reply(status: 204)
            default:
                return Self.davError(404, "NotFound")
        }
    }

    private static func restore(_ request: Request, in trash: inout [String: TrashedItem]?, to entries: inout [String: Entry]) -> Reply? {
        guard request.method == "MOVE" else { return nil }
        if let destination = request.headers["Destination"], destination.contains("/trashbin/"), !destination.contains("/restore/") {
            return refusal(of: request, in: trash, files: entries)
        }
        guard request.path.contains("/trashbin/") else { return nil }
        if let destination = request.headers["Destination"].flatMap({ URL(string: $0)?.path(percentEncoded: false) }), let files = destination.range(of: "/files/") {
            return takeOut(request, of: &trash, to: destination[files.upperBound...].split(separator: "/").dropFirst().joined(separator: "/"), in: &entries)
        }
        guard let item = trash?.removeValue(forKey: (request.path as NSString).lastPathComponent) else { return davError(404, "NotFound") }
        for (pathInItem, entry) in item.entries {
            entries[item.originalPath + pathInItem] = entry
        }
        return Reply(status: 201)
    }

    /// Nextcloud lets something in a trashed folder be moved into the files directly.
    private static func takeOut(_ request: Request, of trash: inout [String: TrashedItem]?, to destination: String, in files: inout [String: Entry]) -> Reply {
        let path = request.path.split(separator: "/").dropFirst(5)
        let name = path.first.map(String.init) ?? ""
        let pathInItem = path.dropFirst().map { "/" + $0 }.joined()
        guard let moved = trash?[name]?.entries.filter({ $0.key == pathInItem || $0.key.hasPrefix(pathInItem + "/") }), !moved.isEmpty else { return davError(404, "NotFound") }
        guard files[destination] == nil else { return davError(412, "PreconditionFailed") }
        for (key, entry) in moved {
            trash?[name]?.entries[key] = nil
            files[destination + key.dropFirst(pathInItem.count)] = entry
        }
        return Reply(status: 201)
    }

    /// Nextcloud 35 renames nothing in its trash and lets nothing be moved into it. It looks for the source first.
    private static func refusal(of request: Request, in trash: [String: TrashedItem]?, files: [String: Entry]) -> Reply {
        // `/remote.php/dav/files/user/…` or `/remote.php/dav/trashbin/user/trash/…`
        let isInTrash = request.path.contains("/trashbin/")
        let path = request.path.split(separator: "/").dropFirst(isInTrash ? 5 : 4)
        let isThere = if isInTrash {
            path.first.flatMap { trash?[String($0)] }?.entries[path.dropFirst().map { "/" + $0 }.joined()] != nil
        } else {
            files[path.joined(separator: "/")] != nil
        }
        return isThere ? davError(403, "Forbidden") : davError(404, "NotFound")
    }

    /// The trash names an item by its file ID alone and lists neither its ETag nor its checksum.
    private func answerTrash(_ request: Request, _ trash: [String: TrashedItem]) -> Reply? {
        let root = "/remote.php/dav/trashbin/" + account.id + "/trash"
        guard request.path.hasPrefix(root) else { return nil }
        let path = request.path.dropFirst(root.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let name = path.split(separator: "/").first.map(String.init)
        let pathInItem = name.map { String(path.dropFirst($0.count)) }

        func response(_ name: String, _ pathInItem: String) -> String {
            let item = trash[name]
            let entry = item?.entries[pathInItem]
            let href = root + "/" + (name + pathInItem).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
            let isFolder = entry?.directory ?? true
            return """
            <d:response><d:href>\(href)\(isFolder && !name.isEmpty ? "/" : "")</d:href><d:propstat><d:prop>\
            \(entry.map { "<oc:id>\($0.number)</oc:id><oc:fileid>\($0.number)</oc:fileid><oc:size>\($0.contents.count)</oc:size>" } ?? "")\
            \(isFolder ? "" : "<d:getcontentlength>\(entry?.contents.count ?? 0)</d:getcontentlength>")<d:getetag/><oc:permissions>GD</oc:permissions>\
            <nc:trashbin-filename>\(((item?.originalPath ?? "") + pathInItem as NSString).lastPathComponent)</nc:trashbin-filename>\
            <nc:trashbin-original-location>\(item?.originalPath ?? "")</nc:trashbin-original-location>\
            <nc:trashbin-deletion-time>\(item?.deletedAt ?? 0)</nc:trashbin-deletion-time><d:getlastmodified>Tue, 14 Nov 2023 22:13:20 GMT</d:getlastmodified>\
            <d:resourcetype>\(isFolder ? "<d:collection/>" : "")</d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            """
        }
        let responses: [String]
        if let name, let pathInItem {
            guard let entry = trash[name]?.entries[pathInItem] else { return Self.davError(404, "NotFound") }
            if request.method == "GET" {
                return Reply(status: 200, headers: ["ETag": ""], body: entry.contents)
            }
            let below = request.headers["Depth"] == "0" ? [] : trash[name]!.entries.keys.filter {
                $0.hasPrefix(pathInItem + "/") && (request.headers["Depth"] != "1" || ($0 as NSString).deletingLastPathComponent == (pathInItem.isEmpty ? "/" : pathInItem))
            }.sorted()
            responses = ([pathInItem] + below).map { response(name, $0) }
        } else {
            responses = [response("", "")] + trash.keys.sorted().map { response($0, "") }
        }
        guard request.method == "PROPFIND" else { return Self.davError(501, "NotImplemented") }
        let body = #"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">\#(responses.joined())</d:multistatus>"#
        return Reply(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(body.utf8))
    }

    private static func lockProperties(of entry: Entry) -> String {
        """
        <nc:lock>1</nc:lock><nc:lock-owner>\(entry.lockOwner)</nc:lock-owner><nc:lock-owner-displayname>User</nc:lock-owner-displayname>\
        <nc:lock-owner-type>\(entry.lockOwnerType)</nc:lock-owner-type><nc:lock-time>\(entry.lockTime)</nc:lock-time><nc:lock-timeout>\(entry.lockTimeout)</nc:lock-timeout>
        """
    }

    static func davError(_ status: Int, _ exception: String) -> Reply {
        let body = #"<?xml version="1.0" encoding="utf-8"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>Sabre\DAV\Exception\\#(exception)</s:exception><s:message/></d:error>"#
        return Reply(status: status, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(body.utf8))
    }

    /// A listing of a single item, for a reply in place of the server.
    func listing(of path: String, as entry: Entry) -> Reply {
        multistatus([(key: path, value: entry)])
    }

    /// A listing of the first path with the others in it.
    func listing(of paths: [String]) -> Reply {
        multistatus(paths.compactMap { path in self[path].map { (key: path, value: $0) } })
    }

    private func multistatus(_ entries: [(key: String, value: Entry)]) -> Reply {
        let responses = entries.map { path, entry in
            """
            <d:response><d:href>/remote.php/dav/files/\(account.id)/\(path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)\(entry.directory && !path.isEmpty ? "/" : "")</d:href>\
            <d:propstat><d:prop><oc:id>\(entry.ocId)</oc:id><oc:fileid>\(entry.number)</oc:fileid>\
            <d:getetag>&quot;\(entry.etag)&quot;</d:getetag><oc:permissions>\(entry.permissions ?? "RGDNVW" + (entry.directory ? "CK" : ""))</oc:permissions>\
            <oc:size>\(entry.contents.count)</oc:size><d:quota-available-bytes>-3</d:quota-available-bytes><d:getlastmodified>Tue, 14 Nov 2023 22:13:20 GMT</d:getlastmodified>\
            \(entry.directory ? "" : "<d:getcontentlength>\(entry.contents.count)</d:getcontentlength>")\
            \(entry.checksum.map { "<oc:checksums><oc:checksum>\($0)</oc:checksum></oc:checksums>" } ?? "")\
            \(entry.isExternal ? "<nc:mount-type>external</nc:mount-type>" : "")\(entry.lockToken == nil ? "" : Self.lockProperties(of: entry))\
            \(entry.uploadTime.map { "<nc:upload_time>\($0)</nc:upload_time>" } ?? "")\
            <d:resourcetype>\(entry.directory ? "<d:collection/>" : "")</d:resourcetype></d:prop>\
            <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            """
        }.joined()
        let body = #"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">\#(responses)</d:multistatus>"#
        return Reply(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(body.utf8))
    }
}
