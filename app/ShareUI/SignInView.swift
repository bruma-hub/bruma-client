// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// What Finder shows for an account that needs a new sign-in: the engine tries again with what it has.
struct SignInView: View {
    let service: EngineShareService?
    let close: () -> Void
    @State private var hasFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if hasFailed {
                Text("Open Bruma and sign in again.").font(.headline)
            } else {
                ProgressView("Authenticating…")
            }
            Spacer()
            HStack {
                Spacer()
                if hasFailed {
                    Button("Open Bruma") {
                        openContainingApp()
                        close()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                Button("Close", action: close).keyboardShortcut(hasFailed ? .cancelAction : .defaultAction)
            }
        }
        .padding(20)
        .task {
            do {
                if let service, try await service.authenticate() == nil {
                    close()
                    return
                }
            } catch {}
            hasFailed = true
        }
    }
}
