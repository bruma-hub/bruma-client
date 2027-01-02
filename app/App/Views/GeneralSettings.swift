// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import SwiftUI

/// The General pane of Settings.
struct GeneralSettings: View {
    @Binding var deletionWarning: DeletionWarning
    let login: LoginItem
    @Binding var showsMenuBar: Bool
    let updates: Updates

    @State private var drag = SliderDrag<DeletionWarning>()

    private static let stops = DeletionWarning.allCases

    private var shown: DeletionWarning { drag.value ?? deletionWarning }

    private var stop: Binding<Double> {
        Binding(
            get: { Double(Self.stops.firstIndex(of: shown) ?? 0) },
            set: { apply(drag.move(to: Self.stops[Int($0.rounded())])) }
        )
    }

    private func apply(_ value: DeletionWarning?) {
        if let value { deletionWarning = value }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Open at login", isOn: Binding(get: { login.isOn }, set: { login.set($0) }))
                    .toggleStyle(.switch)
                    .disabled(!login.isAvailable)
                Toggle("Show in menu bar", isOn: $showsMenuBar)
                    .toggleStyle(.switch)
            }
            if updates.isAvailable {
                Section {
                    Toggle("Check for updates automatically", isOn: Binding(get: { updates.checksAutomatically }, set: { updates.checksAutomatically = $0 }))
                        .toggleStyle(.switch)
                } footer: {
                    Text("A check asks GitHub for the newest version. GitHub sees your IP address, your preferred language and the versions of Bruma and its updater. Nothing about your files or accounts is sent.")
                }
            }
            Section {
                LabeledContent("Warn when deleting more than", value: shown.title)
                Slider(value: stop, in: 0 ... Double(Self.stops.count - 1), step: 1) {
                    Text("Warn when deleting more than")
                } minimumValueLabel: {
                    Text(DeletionWarning.always.title)
                } maximumValueLabel: {
                    Text(DeletionWarning.never.title)
                } onEditingChanged: {
                    apply(drag.setDragging($0))
                }
                .labelsHidden()
                .accessibilityValue(shown.title)
            } footer: {
                Text(shown.explanation)
            }
            Section {
                LabeledContent("Notifications") {
                    Button("Notification Settings…") { SystemSettings.openNotifications() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            login.refresh()
            updates.refresh()
        }
        // Back from System Settings, where it can have been changed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login.refresh()
            updates.refresh()
        }
    }
}
