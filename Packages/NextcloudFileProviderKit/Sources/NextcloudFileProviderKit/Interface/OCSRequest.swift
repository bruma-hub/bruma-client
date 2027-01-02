//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// A request to the OCS API of the server. The engine sends it, follows no redirect and stores nothing.
///
/// A form can hold a password, so a request shows only its method.
///
public struct OCSRequest: Sendable, CustomStringConvertible, CustomReflectable {
    public var method: String
    /// Below the address of the server.
    public var path: String
    public var query: [URLQueryItem]
    public var form: [URLQueryItem]

    public init(method: String, path: String, query: [URLQueryItem] = [], form: [URLQueryItem] = []) {
        self.method = method
        self.path = path
        self.query = query
        self.form = form
    }

    public var description: String { "\(method) request" }
    public var customMirror: Mirror { Mirror(self, children: ["method": method]) }
}

public struct OCSResponse: Sendable {
    /// `nil` when the server did not answer.
    public var status: Int?
    public var body: Data
    public var retryAfter: String?

    public init(status: Int?, body: Data = Data(), retryAfter: String? = nil) {
        self.status = status
        self.body = body
        self.retryAfter = retryAfter
    }
}
