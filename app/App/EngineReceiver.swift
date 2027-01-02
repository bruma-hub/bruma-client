// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import NextcloudFileProviderXPC

@MainActor protocol EngineEvents: AnyObject, Sendable {
    func engineReported(status: String, domain: String)
    func engineExcluded(path: String, name: String, reason: String, domain: String)
    func engineFailuresChanged(domain: String)
    /// The extension noticed by itself why nothing can be sent.
    func engineHeld(reason: String, domain: String)
    func openInBrowser(fileID: String, domain: String)
    func copyLink(fileID: String, domain: String)
}

/// Receives the extension's calls on XPC queues and passes them on in order on the main actor.
final class EngineReceiver: NSObject, AppProtocol, Sendable {
    private weak let events: (any EngineEvents)?

    init(events: any EngineEvents) {
        self.events = events
    }

    func reportSyncStatus(_ status: String, forDomainIdentifier domain: String) {
        forward { $0.engineReported(status: status, domain: domain) }
    }

    func reportItemExcluded(
        fromSync path: String, fileName name: String, reason: String, forDomainIdentifier domain: String
    ) {
        forward { $0.engineExcluded(path: path, name: name, reason: reason, domain: domain) }
    }

    func reportOpenFailuresChanged(forDomainIdentifier domain: String) {
        forward { $0.engineFailuresChanged(domain: domain) }
    }

    func reportServerHold(_ reason: String, forDomainIdentifier domain: String) {
        forward { $0.engineHeld(reason: reason, domain: domain) }
    }

    // The engine's list of failures contains the item.
    func reportInsufficientQuota(
        forItem _: String, fileName _: String, fileBytes _: NSNumber?, availableBytes _: NSNumber?,
        forDomainIdentifier _: String
    ) {}

    func openItemInBrowser(_ fileID: String, remoteItemPath _: String, forDomainIdentifier domain: String) {
        forward { $0.openInBrowser(fileID: fileID, domain: domain) }
    }

    func copyInternalLink(forItem fileID: String, remoteItemPath _: String, forDomainIdentifier domain: String) {
        forward { $0.copyLink(fileID: fileID, domain: domain) }
    }

    // The engine's list of failures contains every refused item.
    func reportInsufficientQuotaSummary(forDomainIdentifier _: String) {}

    // The extension's Info.plist does not offer the action that calls this.
    func presentFileActions(_: String, path _: String, remoteItemPath _: String, withDomainIdentifier _: String) {}

    // Only a File Provider UI extension calls this, and the app has none.
    func presentUnifiedSharing(
        forItem _: String, localPath _: String, remoteItemPath _: String, forDomainIdentifier _: String
    ) {}

    private func forward(_ event: @escaping @MainActor @Sendable (any EngineEvents) -> Void) {
        // The main queue keeps the order of the reports; separate tasks would not guarantee it.
        DispatchQueue.main.async { [self] in
            if let events { event(events) }
        }
    }
}
