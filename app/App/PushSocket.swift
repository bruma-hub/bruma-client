// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Synchronization

/// A websocket to the server's push messages, with nothing stored and no redirect followed. It logs nothing.
final class URLSessionPushSocket: PushSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let pong = Mutex<(isClosed: Bool, answer: AsyncStream<Bool>.Continuation?)>((false, nil))

    init(url: URL, userAgent: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        // Nothing may arrive for hours. A dead connection is found by the pings.
        configuration.timeoutIntervalForRequest = 86400
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        task = session.webSocketTask(with: url)
        task.resume()
    }

    func send(_ text: String) async throws(ServerError) {
        do {
            try await task.send(.string(text))
        } catch {
            throw Self.failure(after: task.response as? HTTPURLResponse)
        }
    }

    func receive() async throws(ServerError) -> String {
        do {
            guard case let .string(text) = try await task.receive() else { return "" }
            return text
        } catch {
            throw Self.failure(after: task.response as? HTTPURLResponse)
        }
    }

    func ping() async throws(ServerError) {
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        let isClosed = pong.withLock {
            if !$0.isClosed { $0.answer = answer }
            return $0.isClosed
        }
        guard !isClosed else { throw .unreachable }
        // It can be called more than once, and not at all for a closed task, which `close` answers instead.
        task.sendPing { error in
            answer.yield(error == nil)
        }
        for await isAnswered in answers {
            if isAnswered { return }
            break
        }
        throw .unreachable
    }

    func close() {
        let waiting = pong.withLock {
            $0.isClosed = true
            return $0.answer
        }
        waiting?.finish()
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    /// Only a limit of the server is told apart: nothing else that fails here says anything about the password.
    static func failure(after response: HTTPURLResponse?) -> ServerError {
        guard let response, response.statusCode == 429 else { return .unreachable }
        return ServerError(response: response)
    }
}

// The app password is sent on this connection, so it stays with the address that was checked.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
