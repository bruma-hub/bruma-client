//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

extension NKRequestOptions {
    ///
    /// Request options for one page of a paginated listing.
    ///
    /// The page carries the token the server issued with the previous page, among other things. The server serves a page from its cached result set only for a token it knows; anything else makes it list the whole directory again and issue a new token.
    ///
    convenience init(page: NSFileProviderPage?, offset: Int? = nil, count: Int? = nil) {
        var token: String?
        if let page {
            // The item enumeration hands over the page it encoded, the token among other things; any other page is the token itself.
            token = (try? JSONDecoder().decode(EnumeratorPageResponse.self, from: page.rawValue))?.token
                ?? String(data: page.rawValue, encoding: .utf8)
        }
        self.init(
            paginate: true,
            paginateToken: token,
            paginateOffset: offset,
            paginateCount: count
        )
    }

    /// Replace all custom headers and keep the remaining request options.
    func withUploadHeaders(_ headers: [String: String]) -> NKRequestOptions {
        copy(customHeader: headers, removeProperties: removeProperties, queue: queue)
    }

    /// Properties of a file which nothing reads. Read one and it has to leave this list, else it arrives as a default value.
    private static var unreadProperties: [NKProperties] { [
        .displayname, .downloadLimit, .downloadURL, .datafingerprint, .quotausedbytes, .favorite, .commentsunread,
        .richworkspace, .note, .systemtags, .filemetadatasize, .filemetadatagps, .metadataphotosexif, .metadataphotosgps,
        .metadataphotosoriginaldatetime, .metadataphotoplace, .metadataphotossize, .metadatafileslivephoto, .hidden,
        .sharepermissionscollaboration, .sharepermissionscloudmesh
    ] }

    /// For a request whose callbacks have to arrive in the order in which NextcloudKit queues them.
    var inOrder: NKRequestOptions {
        copy(customHeader: customHeader, removeProperties: removeProperties, queue: DispatchQueue(label: "com.nextcloud.desktopclient.NextcloudKit.callbacks", target: queue))
    }

    /// These options as a request is sent: asking only for what is read, unless the caller named the properties.
    var forRequest: NKRequestOptions {
        copy(customHeader: customHeader, removeProperties: createProperties == nil ? Self.unreadProperties : removeProperties, queue: queue)
    }

    private func copy(customHeader: [String: String]?, removeProperties: [NKProperties], queue: DispatchQueue) -> NKRequestOptions {
        NKRequestOptions(
            endpoint: endpoint,
            version: version,
            customHeader: customHeader,
            customUserAgent: customUserAgent,
            contentType: contentType,
            e2eToken: e2eToken,
            timeout: timeout,
            taskDescription: taskDescription,
            createProperties: createProperties,
            removeProperties: removeProperties,
            checkInterceptor: checkInterceptor,
            paginate: paginate,
            paginateToken: paginateToken,
            paginateOffset: paginateOffset,
            paginateCount: paginateCount,
            queue: queue
        )
    }
}
