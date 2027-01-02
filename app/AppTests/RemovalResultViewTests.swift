// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI
import Testing

@MainActor @Suite("The window of what there is to say about folders")
struct RemovalResultViewTests {
    private let results = (1 ... 40).map {
        AccountRemoval.Result(prompt: .rebuildFailed("The Finder folder was not rebuilt, because the server did not answer.", preserved: nil), location: nil, account: "Account \($0)")
    }

    @Test func theNewestIsShownFirst() {
        #expect(RemovalResultView(results: results).shown.first == results.last)
    }

    @Test func manyEntriesDoNotMakeItTallerThanAScreen() {
        let height = NSHostingView(rootView: RemovalResultView(results: results)).fittingSize.height

        #expect(height > 100 && height <= RemovalResultView.tallest)
    }

    @Test func itsTitleIsTrueForARebuild() {
        #expect(!RemovalResultView.windowTitle.contains("Removal"))
    }
}
