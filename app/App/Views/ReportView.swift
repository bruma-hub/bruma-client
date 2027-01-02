// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ClientCore
import SwiftUI

struct ReportView: View {
    @Binding var text: String
    @Binding var includesNames: Bool
    /// The name of the problem the report is about.
    var subject: String?
    var isCreating = false
    var isSaving = false
    var problem: String?
    var show: () -> Void = {}
    var save: () -> Void = {}
    var cancel: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let subject {
                Text("About “\(subject)”").lineLimit(2).truncationMode(.middle)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("What happened?").accessibilityHidden(true)
                DescriptionText(text: $text, label: "What happened?")
                    .frame(minHeight: 100)
                    .border(.separator)
                Text("What you type is included, and names in it can stay. Read the report before you share it.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Include file names and server address", isOn: $includesNames)
            Text("Nothing is sent. You decide who gets the file.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let problem {
                Text(problem).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if isCreating {
                    ProgressView().controlSize(.small).accessibilityLabel("Creating the report")
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                }
                Spacer()
                Group {
                    Button("Show Report", action: show)
                    Button("Save…", action: save).keyboardShortcut("s").disabled(isSaving)
                }
                .disabled(isCreating)
            }
        }
        .padding()
        .frame(width: 460)
    }
}

/// Not a `TextEditor`, which types Tab into the text, so that the keyboard cannot leave it.
struct DescriptionText: NSViewRepresentable {
    @Binding var text: String
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.delegate = context.coordinator
            view.isRichText = false
            view.allowsUndo = true
            view.font = .preferredFont(forTextStyle: .body)
            view.setAccessibilityLabel(label)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }

        // Option-Tab still types a tab.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
                case #selector(NSResponder.insertTab(_:)): textView.window?.selectNextKeyView(textView)
                case #selector(NSResponder.insertBacktab(_:)): textView.window?.selectPreviousKeyView(textView)
                default: return false
            }
            return true
        }
    }
}

/// The files of a report, as they are saved.
struct ReportContentsView: View {
    let report: Report
    @State private var selection: Report.File.ID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("File", selection: $selection) {
                ForEach(report.files) { Text($0.name).tag(Optional($0.id)) }
            }
            FileText(text: contents, label: selection ?? "")
                .border(.separator)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 640, height: 480)
        .onAppear { selection = report.files.first?.id }
    }

    private var contents: String {
        guard let file = report.files.first(where: { $0.id == selection }) else { return "" }
        return String(decoding: file.contents, as: UTF8.self)
    }
}

/// A text view, because it shows long texts quickly and can search them.
private struct FileText: NSViewRepresentable {
    let text, label: String

    func makeNSView(context _: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.usesFindBar = true
            view.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context _: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        view.setAccessibilityLabel(label)
        if view.string != text { view.string = text }
    }
}
