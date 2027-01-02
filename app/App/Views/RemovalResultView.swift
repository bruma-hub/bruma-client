// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI

/// What there is to say after removals, in a window of its own that stays until it is answered.
struct RemovalResultView: View {
    /// True for a removal, a rebuild and a wipe alike.
    static let windowTitle = "Accounts and Folders"
    static let tallest: CGFloat = 480

    /// The oldest first.
    let results: [AccountRemoval.Result]
    var perform: (RemovalPrompt.Button, AccountRemoval.Result) -> Void = { _, _ in }

    /// The newest is at the top, where the window opens.
    var shown: [AccountRemoval.Result] { results.reversed() }

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView { list }
                .onChange(of: shown.first?.id) { _, newest in
                    if let newest { scroller.scrollTo(newest, anchor: .top) }
                }
        }
        .frame(width: 420)
        .frame(maxHeight: Self.tallest)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(shown) { result in
                VStack(alignment: .leading, spacing: 16) {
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
                    if result.id != shown.last?.id { Divider() }
                }
                .id(result.id)
            }
        }
        .padding(20)
    }
}
