//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-FileCopyrightText: 2026 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// Asking the server for one item, by its path or its file ID.
extension Item {
    enum FileIdSearchResult {
        case found(NKFile)
        case missing
        /// `.success` means that the reply could not be used.
        case undecided(NKError)
    }

    /// Check that the path still identifies this item before writing to it.
    ///
    /// - Parameters:
    ///   - path: Server path to verify.
    ///   - isDirectory: Whether the item is a directory. SabreDAV only honors If-Match on files.
    ///   - progress: Progress whose cancellation stops the lookup.
    ///   - taskHandler: Callback for the lookup's network task.
    /// - Returns: Success with a strong ETag for a file or no ETag for a directory. A lookup error or stale read prevents the write.
    func verifySourceETag(
        at path: String,
        isDirectory: Bool = false,
        progress: Progress = Progress(),
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> (etag: String?, error: NKError) {
        await NetworkOperationCancellation(log: logger.log).run(progress: progress) { [self] cancellation in
            let source = await readSourceFile(at: path, cancellation: cancellation, taskHandler: taskHandler)
            guard source.error == .success else { return (nil, source.error) }
            guard let file = source.file,
                  file.ocId.utf8.elementsEqual(itemIdentifier.rawValue.utf8),
                  file.directory == isDirectory
            else { return (nil, .staleRemoteRead) }
            if isDirectory {
                return (nil, .success)
            }
            guard let etag = etagForConditionalWrite(file.etag) else { return (nil, .staleRemoteRead) }
            return (etag, .success)
        }
    }

    /// Request fresh DAV metadata for one path. Accept a server-normalized path only when it matches the account and requested path.
    ///
    /// - Parameters:
    ///   - path: Server path of the entry to read.
    ///   - cancellation: Cancellation scope that owns the lookup.
    ///   - taskHandler: Callback for the lookup's network task.
    /// - Returns: The matching DAV entry, the raw properties for upload recovery, and the request result.
    func readSourceFile(
        at path: String,
        cancellation: NetworkOperationCancellation,
        taskHandler: @escaping @Sendable (URLSessionTask) -> Void
    ) async -> (file: NKFile?, responseBody: Data?, error: NKError) {
        let (_, files, response, error) = await remoteInterface.enumerate(
            remotePath: path,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(customHeader: ["Cache-Control": "no-cache"]),
            taskHandler: { task in
                cancellation.register(task: task)
                taskHandler(task)
            }
        )
        guard !cancellation.isCancelled else { return (nil, nil, .cancelled) }
        guard error == .success,
              files.count == 1,
              let file = files.first,
              !file.ocId.isEmpty
        else { return (nil, nil, error) }
        if !file.fullUrlMatches(path) {
            let metadata = file.toItemMetadata()
            let forms = account.davResponseForms(of: path, sourceMetadata: metadata)
            guard forms.contains(metadata.remotePath()) else { return (nil, nil, error) }
        }
        return (file, response?.data, .success)
    }

    /// Whether a search finds no file with the item's file ID in the account.
    func searchConfirmsDeletion(cancellation: NetworkOperationCancellation) async -> Bool {
        guard let fileId = await serverFileId(cancellation: cancellation) else { return false }
        if case .missing = await searchServer(forFileId: fileId, cancellation: cancellation) {
            return true
        }
        return false
    }

    /// Search the account's files, wherever they are, for a file ID.
    func searchServer(forFileId fileId: String, cancellation: NetworkOperationCancellation) async -> FileIdSearchResult {
        let (_, file, responseData, error) = await remoteInterface.getFileFromFileIdAsync(
            fileId: fileId,
            link: nil,
            account: account.ncKitAccount,
            options: .init(),
            taskHandler: { cancellation.register(task: $0) }
        )
        guard !cancellation.isCancelled, error == .success, responseData?.response?.statusCode == 207 else {
            logger.info("Could not search the server for the file of a pending edit.", [.item: itemIdentifier, .error: error])
            return .undecided(error)
        }
        if let file {
            return .found(file)
        }
        // A success reply which is no multistatus, such as a proxy's page or a truncated body, looks like a search without results.
        guard Self.isEmptyMultistatus(responseData?.data) else {
            logger.error("Could not read the reply to the search for the file of a pending edit.", [.item: itemIdentifier])
            return .undecided(.invalidResponseError)
        }
        return .missing
    }

    /// A search only confirms deletion when the multistatus is empty.
    private static func isEmptyMultistatus(_ body: Data?) -> Bool {
        let dav = "DAV:"
        guard let body,
              let root = try? XMLDocument(data: body, options: [.nodeLoadExternalEntitiesNever]).rootElement(),
              root.localName == "multistatus",
              root.uri == dav
        else { return false }
        return (root.children ?? []).allSatisfy { child in
            if child.kind == .comment { return true }
            return child.kind == .text && child.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
        }
    }

    /// The item's file ID on the server.
    /// A file created on this Mac has none stored until a listing refreshes it. Its item ID is the zero-padded file ID followed by the server's instance ID, which can begin with digits, so the parent folder's IDs tell where the file ID ends.
    private func serverFileId(cancellation: NetworkOperationCancellation) async -> String? {
        guard metadata.fileId.isEmpty else { return metadata.fileId }
        guard let parent = await readSourceFile(at: metadata.serverUrl, cancellation: cancellation, taskHandler: { _ in }).file else { return nil }
        return Self.instanceId(ofServerWith: parent).flatMap { Self.fileId(ofItem: metadata.ocId, instanceId: $0) }
    }

    /// The server's instance ID, which follows the zero-padded file ID in an item ID.
    static func instanceId(ofServerWith file: NKFile) -> String? {
        guard let fileId = Int(file.fileId) else { return nil }
        let paddedFileId = String(format: "%08ld", fileId)
        guard file.ocId.hasPrefix(paddedFileId), file.ocId != paddedFileId else { return nil }
        return String(file.ocId.dropFirst(paddedFileId.count))
    }

    static func fileId(ofItem ocId: String, instanceId: String) -> String? {
        guard ocId.hasSuffix(instanceId),
              let fileId = Int(ocId.dropLast(instanceId.count))
        else { return nil }
        return String(fileId)
    }

    /// Lets macOS show and cancel the network tasks for this item.
    func taskRegistration(with domain: NSFileProviderDomain?) -> @Sendable (URLSessionTask) -> Void {
        { [itemIdentifier] task in
            guard let domain else { return }
            NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: itemIdentifier, completionHandler: { _ in })
        }
    }
}
