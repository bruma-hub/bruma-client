// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import FileProviderUI
import SwiftUI

/// The sheet Finder opens for an action of this extension, and when the account needs a new sign-in.
final class ActionViewController: FPUIActionExtensionViewController {
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 520))
    }

    override func prepare(forAction _: String, itemIdentifiers: [NSFileProviderItemIdentifier]) {
        guard let domain = extensionContext.domainIdentifier, let item = itemIdentifiers.first else {
            extensionContext.cancelRequest(withError: CocoaError(.featureUnsupported))
            return
        }
        let model = ShareModel(service: EngineShareService(domain: domain, item: item))
        show(ShareView(model: model) { [weak self] in self?.extensionContext.completeRequest() })
    }

    override func prepare(forError _: any Error) {
        let service = extensionContext.domainIdentifier.map { EngineShareService(domain: $0, item: .rootContainer) }
        show(SignInView(service: service) { [weak self] in self?.extensionContext.completeRequest() })
    }

    private func show(_ content: some View) {
        let host = NSHostingView(rootView: content)
        host.frame = view.bounds
        host.autoresizingMask = [.width, .height]
        view.addSubview(host)
    }
}
