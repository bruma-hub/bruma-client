//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import os

/// Why nothing is sent to the server of an account for the time being.
public enum ServerHoldReason: String, Sendable {
    /// New terms of service wait to be accepted in the browser.
    case terms
    case unsupportedVersion
}

/// What the server says about its terms of service.
enum TermsAnswer: Equatable {
    /// `absent` is a server without the app for terms; `unknown` is every answer which says nothing.
    case unsigned, signed, absent, unknown

    static let request = OCSRequest(method: "GET", path: "ocs/v2.php/apps/terms_of_service/terms")

    init(_ response: OCSResponse) {
        struct Body: Decodable {
            struct OCS: Decodable { let data: Terms }
            struct Terms: Decodable { let hasSigned: Bool }
            let ocs: OCS
        }
        switch response.status {
            case 200:
                let hasSigned = (try? JSONDecoder().decode(Body.self, from: response.body))?.ocs.data.hasSigned
                self = hasSigned.map { $0 ? .signed : .unsigned } ?? .unknown
            case 404:
                self = .absent
            default:
                self = .unknown
        }
    }

    var allowsRequests: Bool { self == .signed || self == .absent }
}

/// Asks about the terms of one account with one question under way at most.
final class TermsQuestion: Sendable {
    /// Refusals come in bursts, which one answer serves; new terms are still noticed within a minute.
    private static let kept = Duration.seconds(30)

    private let state = OSAllocatedUnfairLock(initialState: (running: Task<TermsAnswer, Never>?.none, last: (answer: TermsAnswer, at: ContinuousClock.Instant)?.none))

    /// - Parameter fresh: Do not take an answer given earlier.
    func answer(fresh: Bool, asking ask: @escaping @Sendable () async -> TermsAnswer) async -> TermsAnswer {
        let (earlier, question) = state.withLock { state -> (TermsAnswer?, Task<TermsAnswer, Never>?) in
            if let running = state.running { return (nil, running) }
            if !fresh, let last = state.last, last.at.duration(to: .now) < Self.kept { return (last.answer, nil) }
            let question = Task {
                let answer = await ask()
                self.state.withLock { $0 = (nil, (answer, .now)) }
                return answer
            }
            state.running = question
            return (nil, question)
        }
        if let earlier { return earlier }
        return await question?.value ?? .unknown
    }
}

/// What the requests of the extension ask before and after they are sent.
struct ServerGate: Sendable {
    var isHeld: @Sendable () -> Bool = { false }
    /// Whether a refusal with the status 403 says nothing about permissions.
    var isRefusedForTerms: @Sendable () async -> Bool = { false }
}
