// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI

/// The Advanced pane of Settings.
struct AdvancedSettings: View {
    let patterns: IgnoredPatterns
    /// Nil if the pattern was added.
    let addPattern: (String) -> IgnoredPatterns.Refusal?
    let removePattern: (String) -> Void
    @Binding var keepsChanges: Bool
    let isListDamaged: Bool
    let report: ReportModel

    var body: some View {
        Form {
            IgnoredFilesSection(patterns: patterns, add: addPattern, remove: removePattern)
            Section {
                Picker("If the server administrator erases this Mac", selection: $keepsChanges) {
                    Text("Erase everything").tag(false)
                    Text("Keep changes not yet uploaded").tag(true)
                }
            } footer: {
                if isListDamaged {
                    Text("Bruma’s list of wipes was damaged, so changes not yet uploaded are kept, whatever was chosen before. Choose an option to set this again.")
                } else {
                    Text("The account the server names is removed from this Mac. With “Erase everything”, its changes not yet uploaded are lost.")
                }
            }
            Section {
                ReportCommand(model: report)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct IgnoredFilesSection: View {
    let patterns: IgnoredPatterns
    let add: (String) -> IgnoredPatterns.Refusal?
    let remove: (String) -> Void

    @State private var selection: String?
    /// The new pattern while it is typed.
    @State private var draft: String?
    @State private var refusal: IgnoredPatterns.Refusal?
    @FocusState private var isTyping: Bool

    private struct Row: Identifiable {
        /// No pattern has a NUL.
        static let draftID = "\0"
        let id: String
        var isBuiltIn = false
    }

    /// The person's own first, where a new one is in sight.
    private var rows: [Row] {
        patterns.added.map { Row(id: $0) } + (draft == nil ? [] : [Row(id: Row.draftID)])
            + patterns.builtIn.map { Row(id: $0, isBuiltIn: true) }
    }

    var body: some View {
        Section {
            Table(rows, selection: $selection) {
                TableColumn("Pattern") { row in
                    if row.id == Row.draftID {
                        TextField("Pattern", text: Binding(get: { draft ?? "" }, set: { draft = $0 }))
                            .labelsHidden()
                            .focused($isTyping)
                            .onAppear { isTyping = true }
                            .onSubmit { if !commit() { isTyping = true } }
                            .onExitCommand { discard() }
                    } else {
                        Text(IgnoredPatterns.shown(row.id)).foregroundStyle(row.isBuiltIn ? .secondary : .primary)
                            // The dimmed colour says it only to the eye.
                            .accessibilityValue(row.isBuiltIn ? "Built in" : "")
                    }
                }
            }
            .tableColumnHeaders(.hidden)
            .frame(height: 160)
            .onDeleteCommand { removeSelected() }
            // Leaving the field ends the entry as Return does.
            .onChange(of: isTyping) { if !isTyping { _ = commit() } }
            HStack {
                Button("Add Pattern", systemImage: "plus") {
                    if draft == nil { draft = "" }
                    isTyping = true
                }
                Button("Remove Pattern", systemImage: "minus") { removeSelected() }
                    .disabled(draft == nil && !patterns.added.contains(selection ?? ""))
                Spacer()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        } header: {
            Text("Ignored files")
        } footer: {
            VStack(alignment: .leading) {
                if let refusal { Text(refusal.message).foregroundStyle(.red) }
                Text("Items matching these patterns are not uploaded.")
            }
        }
    }

    /// A refused entry stays in edit. False if it was refused.
    private func commit() -> Bool {
        guard let draft else { return true }
        if draft.isEmpty {
            discard()
            return true
        }
        refusal = add(draft)
        if let refusal {
            AccessibilityNotification.Announcement(refusal.message).post()
        } else {
            self.draft = nil
        }
        return refusal == nil
    }

    private func discard() {
        draft = nil
        refusal = nil
    }

    private func removeSelected() {
        if let selection, patterns.added.contains(selection) {
            remove(selection)
            self.selection = nil
        } else if draft != nil {
            discard()
        }
    }
}
