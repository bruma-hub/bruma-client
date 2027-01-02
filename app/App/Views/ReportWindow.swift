// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ClientCore
import SwiftUI
import UniformTypeIdentifiers

/// The window of the running app.
struct ReportWindow: View {
    @Bindable var model: ReportModel
    @State private var shown: Report?
    @State private var window: NSWindow?

    var body: some View {
        ReportView(
            text: $model.text, includesNames: $model.includesNames, subject: model.subject?.name,
            isCreating: model.isCreating, isSaving: model.isSaving, problem: model.problem,
            show: { Task { shown = await model.create() } }, save: save, cancel: model.cancel
        )
        .background(WindowReader(window: $window))
        .sheet(item: $shown) { ReportContentsView(report: $0) }
        .onDisappear { model.close() }
    }

    private func save() {
        Task {
            await model.save(choosing: {
                guard let window else { return nil }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = Report.suggestedName(on: .now)
                panel.allowedContentTypes = [.zip]
                // A sheet, so that it belongs to the window and goes with it.
                return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
            })
        }
    }
}

/// "Report a Problem…" in the Help menu and in Advanced.
struct ReportCommand: View {
    let model: ReportModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Report a Problem…") {
            model.ask(about: nil)
            AppPresence.live.show { openWindow(id: "report") }
        }
    }
}
