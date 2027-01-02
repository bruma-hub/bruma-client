// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import NextcloudShareWire
import SwiftUI

struct ShareView: View {
    @Bindable var model: ShareModel
    let done: () -> Void
    @State private var asksToDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.phase {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message):
                    VStack(spacing: 8) {
                        Text(message)
                        Button("Try Again") { Task { await model.load() } }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready:
                    if let info = model.info { content(info) }
            }
            if let message = model.message {
                Text(message).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if model.isBusy { ProgressView().controlSize(.small) }
                Spacer()
                if model.needsSignIn {
                    Button("Open Bruma") {
                        openContainingApp()
                        close()
                    }
                }
                // Not the default button: Return in a field must never close the sheet.
                Button("Done") {
                    if model.hasUnsentChanges { asksToDiscard = true } else { close() }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isBusy)
            }
        }
        .padding(20)
        .task { await model.load() }
        .task(id: model.searchText) {
            // Not a request for every letter.
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            await model.search()
        }
        .onDisappear { model.close() }
        .alert("Discard your changes?", isPresented: $asksToDiscard) {
            Button("Discard", role: .destructive, action: close)
            Button("Keep Editing", role: .cancel) {}
        }
    }

    private func close() {
        model.close()
        done()
    }

    @ViewBuilder private func content(_ info: ShareSheetInfo) -> some View {
        Text(info.name).font(.headline).lineLimit(1).truncationMode(.middle)
        if info.canShare {
            Form {
                ForEach(model.shares) { share in
                    Section { ShareRow(model: model, info: info, share: share) }
                }
                if info.linkAllowed { linkSection(info) }
                peopleSection
            }
            .formStyle(.grouped)
            .disabled(model.isBusy)
        } else {
            Text("This server does not support sharing.").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        if info.otherShares > 0 {
            HStack {
                Text("Also shared in other ways")
                Spacer()
                if let link = info.browserLink.flatMap(URL.init(string:)) {
                    Button("Open in Browser") { NSWorkspace.shared.open(link) }
                }
            }
        }
    }

    private func linkSection(_ info: ShareSheetInfo) -> some View {
        Section {
            if model.newLink != nil {
                // Not `Binding($model.newLink)`, which traps when it is read after the link was created or cancelled.
                let link = $model.linkForm
                if info.linkEditingAllowed { Toggle("Allow editing", isOn: link.allowsEditing) }
                SecureField("Password", text: link.password)
                    .onSubmit { Task { await model.createLink() } }
                if link.wrappedValue.needsPassword { PasswordAgain() }
                ExpiryFields(edit: link, range: model.expiryRange, isRequired: ShareRules.requiresExpiry(.link, info))
                HStack {
                    Spacer()
                    Button("Cancel") { model.newLink = nil }
                    Button("Create Link") { Task { await model.createLink() } }.disabled(!model.canCreateLink)
                }
            } else {
                Button("New Public Link") { Task { await model.startNewLink() } }
            }
        }
    }

    private var peopleSection: some View {
        Section {
            TextField("Person or group", text: $model.searchText)
            if !model.searchText.isEmpty, model.searched == model.searchText, model.found.isEmpty {
                Text("No results").foregroundStyle(.secondary)
            }
            if model.info?.editingAllowed == true {
                Toggle("Allow editing", isOn: $model.newShareAllowsEditing)
            }
            // A person and a group can have the same identifier.
            ForEach(Array(model.found.enumerated()), id: \.offset) { _, sharee in
                LabeledContent {
                    Button("Share") { Task { await model.share(with: sharee) } }
                } label: {
                    Label(sharee.name, systemImage: sharee.kind == .group ? "person.2" : "person")
                }
            }
        }
    }
}

@MainActor func openContainingApp() {
    // The extension is in the app's Contents/PlugIns.
    let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
}

private struct ShareRow: View {
    let model: ShareModel
    let info: ShareSheetInfo
    let share: ShareSummary
    @State private var asksToDelete = false

    private var edit: Binding<ShareEdit> {
        Binding(get: { model.edit(of: share) }, set: { model.edits[share.id] = $0 })
    }

    var body: some View {
        LabeledContent {
            if share.isMine, let link = share.link {
                Button("Copy Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                }
            }
        } label: {
            Label(share.kind == .link ? "Public Link" : share.recipientName, systemImage: symbol)
        }
        if share.isMine {
            if model.offersEditing(share) { Toggle("Allow editing", isOn: edit.allowsEditing) }
            if share.kind == .link { password }
            ExpiryFields(edit: edit, range: dates, isRequired: ShareRules.requiresExpiry(share.kind, info))
            HStack {
                Button("Delete", role: .destructive) { asksToDelete = true }
                    .confirmationDialog("Delete this share?", isPresented: $asksToDelete) {
                        Button("Delete", role: .destructive) { Task { await model.delete(share) } }
                    } message: {
                        Text(share.kind == .link ? "The link stops working and cannot be brought back." : "\(share.recipientName) loses access.")
                    }
                Spacer()
                Button("Save") { Task { await model.save(share) } }.disabled(!model.canSave(share))
            }
        }
    }

    /// With the date the share has, which can be before what may be chosen now.
    private var dates: ClosedRange<Date> {
        let range = model.expiryRange
        guard let current = share.expiry.flatMap(model.date(ofDay:)) else { return range }
        return min(current, range.lowerBound) ... max(current, range.upperBound)
    }

    private var symbol: String {
        switch share.kind {
            case .link: "link"
            case .group: "person.2"
            case .user: "person"
        }
    }

    @ViewBuilder private var password: some View {
        if edit.wrappedValue.removesPassword {
            LabeledContent("Password") {
                Text("Removed when saved")
                Button("Keep") { edit.wrappedValue.removesPassword = false }
            }
        } else if share.hasPassword, !edit.wrappedValue.isChangingPassword, !edit.wrappedValue.needsPassword {
            LabeledContent("Password") {
                Text("Set")
                Button("Change…") { edit.wrappedValue.isChangingPassword = true }
                if !ShareRules.requiresPassword(share.kind, info) {
                    Button("Remove") { edit.wrappedValue.removesPassword = true }
                }
            }
        } else {
            SecureField("Password", text: edit.password)
                .onSubmit { Task { await model.save(share) } }
            if edit.wrappedValue.needsPassword {
                PasswordAgain()
                Button("Don’t Change Password") {
                    edit.wrappedValue.password = ""
                    edit.wrappedValue.needsPassword = false
                    edit.wrappedValue.isChangingPassword = false
                }
            }
        }
    }
}

private struct PasswordAgain: View {
    var body: some View {
        Text("The password was not accepted yet. Type it again.").font(.caption).foregroundStyle(.secondary)
    }
}

private struct ExpiryFields: View {
    @Binding var edit: ShareEdit
    let range: ClosedRange<Date>
    let isRequired: Bool

    var body: some View {
        Toggle("Expiration date", isOn: $edit.expires).disabled(isRequired && edit.expires)
        if edit.expires {
            DatePicker("Expires on", selection: $edit.expiry, in: range, displayedComponents: .date)
        }
    }
}
