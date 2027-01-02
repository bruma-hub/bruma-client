//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Sends an ``OCSRequest``. Nothing of a request or its answer is logged, cached or stored.
enum OCSTransport {
    static func send(_ request: OCSRequest, account: Account, userAgent: String?, configuredAs other: URLSessionConfiguration?) async -> OCSResponse {
        guard var components = URLComponents(string: account.serverUrl + "/" + request.path) else {
            return OCSResponse(status: nil)
        }

        if !request.query.isEmpty {
            components.percentEncodedQuery = encoded(request.query)
        }

        guard let url = components.url else { return OCSResponse(status: nil) }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.setValue("Basic " + Data("\(account.username):\(account.password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        urlRequest.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        if !request.form.isEmpty {
            urlRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = Data(encoded(request.form).utf8)
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        // So that the account's own session decides how the server is reached, which in tests is a mock.
        configuration.protocolClasses = other?.protocolClasses
        let session = URLSession(configuration: configuration, delegate: RefusedRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        guard let (body, response) = try? await session.data(for: urlRequest), let response = response as? HTTPURLResponse else {
            return OCSResponse(status: nil)
        }

        return OCSResponse(status: response.statusCode, body: body, retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
    }

    /// Everything but the unreserved characters is encoded, because the server reads a "+" as a space.
    private static func encoded(_ items: [URLQueryItem]) -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        func encode(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
        return items.map { "\(encode($0.name))=\(encode($0.value ?? ""))" }.joined(separator: "&")
    }
}

/// Keeps the account's password and the request body from going where the server did not have them sent.
final class RefusedRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
