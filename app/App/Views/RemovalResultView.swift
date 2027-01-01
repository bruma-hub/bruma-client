// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI

/// What there is to say after removals, in a window of its own that stays until it is answered.
struct RemovalResultView: View {
    let results: [AccountRemoval.Result]
    var perform: (RemovalPrompt.Button, AccountRemoval.Result) -> Void = { _, _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(results) { result in
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.prompt.title).font(.headline)
                    Text(result.account).font(.subheadline).foregroundStyle(.secondary)
                    Text(result.prompt.message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                HStack {
                    Spacer()
                    // The first button is the rightmost, as in an alert.
                    ForEach(result.prompt.buttons.reversed(), id: \.self) { button in
                        Button(button.title) { perform(button, result) }
                    }
                }
                if result.id != results.last?.id { Divider() }
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
