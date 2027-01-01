// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// The Advanced pane of Settings.
struct AdvancedSettings: View {
    @Binding var keepsChanges: Bool
    let isListDamaged: Bool

    var body: some View {
        Form {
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
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
