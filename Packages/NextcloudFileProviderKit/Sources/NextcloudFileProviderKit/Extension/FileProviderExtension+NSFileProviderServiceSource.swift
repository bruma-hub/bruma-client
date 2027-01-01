//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider

extension FileProviderExtension: NSFileProviderServiceSource {
    public var isRestricted: Bool {
        true
    }

    public func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        guard isActive else {
            throw CocoaError(.xpcConnectionInvalid)
        }

        logger.info("Making listener endpoint...")
        let requirement = try clientCodeRequirement()

        // Invalidate existing listener.
        listener.invalidate()

        // Set up a new listener.
        listener = NSXPCListener.anonymous()
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = self
        listener.resume()

        return listener.endpoint
    }
}
