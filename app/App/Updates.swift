// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Observation

/// What the app asks of the updater.
@MainActor protocol UpdaterLink: AnyObject {
    var checksAutomatically: Bool { get set }
    /// Starts the checks the person agreed to. Before that it asks nothing of the feed.
    func start()
    func check()
}

/// Whether this build can update itself. Where it cannot, no updater is made, so nothing asks for a feed.
@MainActor @Observable final class Updates {
    let isAvailable: Bool
    var checksAutomatically: Bool {
        get { chosen }
        set {
            link?.checksAutomatically = newValue
            refresh()
        }
    }

    private var chosen = false
    @ObservationIgnored private let link: (any UpdaterLink)?

    init(feed: String, publicKey: String, isDebug: Bool, make: () -> any UpdaterLink) {
        let address = URL(string: feed)
        // An EdDSA public key is 32 bytes. With anything else the updater only fails at every start.
        isAvailable = !isDebug && Data(base64Encoded: publicKey)?.count == 32 && address?.scheme == "https" && address?.host()?.isEmpty == false
        link = isAvailable ? make() : nil
        refresh()
    }

    func start() { link?.start() }
    func check() { link?.check() }

    /// The updater's own question to the person changes the choice too.
    func refresh() { chosen = link?.checksAutomatically ?? false }
}

/// Whether files are being uploaded.
enum Uploads: Equatable {
    case idle, running
    /// An engine did not answer, so an upload can be running.
    case unknown

    /// - Parameter changes: For every account, what its engine is doing besides downloading.
    @MainActor static func read(_ changes: [@MainActor () async throws -> [QueueItem]]) async -> Uploads {
        var found = idle
        for read in changes {
            do {
                if try await read().contains(where: { $0.kind == .upload && $0.state == .inProgress }) { return running }
            } catch {
                found = unknown
            }
        }
        return found
    }
}

/// Keeps an update from being installed while it would interrupt the person or an upload. The updater installs whenever
/// the app ends, so quitting is held to the same questions as restarting.
@MainActor final class RelaunchGate {
    private let isAsking: () -> Bool
    private let uploads: () async -> Uploads
    private let installsNow: (Uploads, _ isQuitting: Bool) -> Bool
    private let saysToAnswerFirst: () -> Void
    private let pause: () async -> Void
    private(set) var isHolding = false
    /// An update is on this Mac and will be installed when the app ends.
    private var isStaged = false
    private var mayEnd = false

    /// - Parameter isAsking: Whether a question about files is open, or its answer is being carried out.
    /// - Parameter installsNow: Asks the person whether to install although files are, or may be, being uploaded.
    /// - Parameter saysToAnswerFirst: Says why the app does not quit.
    init(
        isAsking: @escaping () -> Bool, uploads: @escaping () async -> Uploads,
        installsNow: @escaping (Uploads, Bool) -> Bool, saysToAnswerFirst: @escaping () -> Void,
        pause: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(2)) }
    ) {
        self.isAsking = isAsking
        self.uploads = uploads
        self.installsNow = installsNow
        self.saysToAnswerFirst = saysToAnswerFirst
        self.pause = pause
    }

    /// A check the person asked for may open its window over a question; one the updater starts by itself may not.
    func mayShowUpdate(isAskedFor: Bool) -> Bool { !isHolding && (isAskedFor || !isAsking()) }

    func updateIsStaged() {
        isStaged = true
        mayEnd = false
    }

    func updateWasDropped() { isStaged = false }

    var mustAskBeforeQuit: Bool { isStaged && !mayEnd }

    /// Calls `install`, which restarts the app, once nothing stands in the way.
    func release(_ install: @escaping () -> Void) {
        isHolding = true
        // An earlier restart that did not happen gives no leave for this one.
        mayEnd = false
        Task {
            await waitForTheMoment()
            isHolding = false
            mayEnd = true
            install()
        }
    }

    /// Whether the app may end now, and with it the staged update be installed.
    func mayQuit() async -> Bool {
        guard mustAskBeforeQuit else { return true }
        if !isAsking() {
            let uploads = await uploads()
            // A question can have come up while the uploads were asked about.
            if !isAsking() {
                mayEnd = uploads == .idle || installsNow(uploads, true)
                return mayEnd
            }
        }
        saysToAnswerFirst()
        return false
    }

    private func waitForTheMoment() async {
        var hasAsked = false
        // Quitting can settle it meanwhile.
        while !mayEnd {
            if !isAsking() {
                let uploads = await uploads()
                if !isAsking() {
                    if uploads == .idle { return }
                    if !hasAsked {
                        if installsNow(uploads, false) { return }
                        hasAsked = true
                    }
                }
            }
            await pause()
        }
    }
}
