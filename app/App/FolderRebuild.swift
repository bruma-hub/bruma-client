// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation

/// "Rebuild Finder Folder…" as the user does it: what is asked before, and what is said after.
extension AccountRemoval {
    func rebuild(_ session: AccountSession, with actions: Actions) async {
        let id = session.id
        guard !isAtWork, model.unfinishedFolders[id] == nil else { return }
        atWork = id
        defer {
            // Another account can have taken over while macOS held up this one.
            if atWork == id { (atWork, asking, removing, rebuilding) = (nil, nil, nil, nil) }
        }
        model.holdOrders(of: id)
        // After the rebuild, or after the user decided against it.
        defer { Task { [model] in await model.releaseOrders(of: id) } }
        asking = id
        let answer = await model.askAboutWipe(session)
        asking = nil
        let server = session.account.serverLabel
        if answer == .ordered {
            let keepsChanges = model.keepsChangesOnWipe
            _ = await actions.ask(.wipeAhead(name: model.dialogName(of: session), server: server, keepsChanges: keepsChanges))
            await model.carryOutOrder(session, keepingChanges: keepsChanges)
            return
        }
        guard await actions.ask(.rebuild(name: model.dialogName(of: session), server: server)) == .rebuild else { return }

        rebuilding = id
        let name = "\(model.dialogName(of: session)) — \(server)"
        do {
            let location = try await model.rebuildFolder(of: session, isServerAsked: true)
            let record = model.removalRecords[id]
            if let problem = record?.problem {
                let separate = record?.separateItems
                tell(.rebuiltIncompletely(problem, preserved: location, separateItems: separate), account: name, location: location ?? separate)
            } else if let location {
                tell(.preserved(in: location, holdsNoFiles: record?.holdsNoFiles == true), account: name, location: location)
            }
        } catch {
            // A rebuild that never began left the record of an earlier removal.
            let record = error is CancellationError ? nil : model.removalRecords[id]
            let location = record?.location
            var text = error is CancellationError
                ? "This account is being changed. Try again in a moment." : error.localizedDescription
            if let problem = record?.problem { text += " " + problem }
            tell(.rebuildFailed(text, preserved: location), account: name, location: location)
        }
    }
}
