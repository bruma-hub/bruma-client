// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import ClientCore
import Foundation
import Testing

struct AccountSettingsTests {
    private let location = URL(filePath: "/Users/ana/kept")

    @Test func theStatusRowOffersWhatIsNeeded() {
        #expect(AccountButton.offered(in: .signInRequired).map(\.title) == ["Sign In Again…"])
        #expect(AccountButton.offered(in: .folderOff).map(\.title) == ["Open System Settings…", "Open Finder"])
        #expect(AccountButton.offered(in: .databaseProblem).map(\.title) == ["Show in Sync Activity"])
        #expect(AccountButton.offered(in: .needsAttention).map(\.title) == ["Show in Sync Activity"])
        #expect(AccountButton.offered(in: .folderMissing).isEmpty)
        #expect(AccountButton.offered(in: .upToDate).isEmpty)
        #expect(AccountButton.offered(in: .offline).isEmpty)
    }

    @Test func theConfirmationSaysWhatHappens() {
        let prompt = RemovalPrompt.confirmation(name: "Ana Ruiz", server: "cloud.example.com", folder: .on)
        #expect(prompt.title == "Remove the account “Ana Ruiz — cloud.example.com”?")
        #expect(prompt.message == "Your files stay on the server. Files and edits that were not uploaded are saved to a folder on this Mac. Deletions, renames and moves that did not reach the server are not carried out there. Downloaded copies of other files are removed from this Mac.")
        #expect(prompt.buttons == [.remove, .cancel])
    }

    @Test func aFolderThatIsTurnedOffIsSaidToBeUncheckedBeforeTheRemoval() {
        let prompt = RemovalPrompt.confirmation(name: "Ana Ruiz", server: "cloud.example.com", folder: .off)
        #expect(prompt.message.contains("links and empty folders in it cannot be checked"))
        #expect(prompt.message.contains("Turn it on first"))
        #expect(prompt.buttons == [.openSystemSettings, .openFinder, .remove, .cancel])
    }

    @Test(arguments: [false, true]) func aWipeSaysThatPartOfACutOffDownloadCanRemain(keeps: Bool) {
        let message = RemovalPrompt.wiped(name: "Ana Ruiz", server: "cloud.example.com", keptChanges: keeps, outcome: .init(preserved: nil))
        #expect(message.contains("If a download was cut off, part of that file can remain in a temporary folder that Bruma cannot reach, until macOS empties it."))
    }

    @Test func aWipeSaysWhatWasKeptOnlyWhenItIsKnown() {
        func message(_ outcome: PendingWipe.Outcome?, keeps: Bool = true) -> String {
            RemovalPrompt.wiped(name: "Ana Ruiz", server: "cloud.example.com", keptChanges: keeps, outcome: outcome)
        }
        let none = "macOS returned no folder"
        #expect(message(PendingWipe.Outcome(preserved: location)).contains("are in “/Users/ana/kept”."))
        #expect(message(PendingWipe.Outcome(preserved: nil)).contains(none))
        #expect(!message(PendingWipe.Outcome(preserved: nil, isLocationUnknown: true)).contains(none))
        #expect(!message(nil).contains(none))
        #expect(message(nil).contains("does not know"))
        #expect(message(PendingWipe.Outcome(preserved: nil, problem: "A link was lost.")).contains("A link was lost."))
        #expect(message(nil, keeps: false).contains("were erased"))
    }

    @Test func preservedFilesAreNamedWithTheirPlace() {
        let prompt = RemovalPrompt.preserved(in: location)
        #expect(prompt.title == "Some changes were not uploaded")
        #expect(prompt.message.contains("Files and edits that were not uploaded are in “/Users/ana/kept”."))
        #expect(prompt.message.contains(".Trash"))
        #expect(prompt.buttons == [.showInFinder, .done])
    }

    @Test func aFailureSaysWhetherTheAccountIsStillThere() {
        let kept = RemovalPrompt.failed("Refused.", isRemoved: false, preserved: nil)
        #expect(kept.title == "The account was not removed")
        #expect(kept.message == "Refused.")
        #expect(kept.buttons == [.ok])

        let removed = RemovalPrompt.failed("The account was removed. Something is missing.", isRemoved: true, preserved: location)
        #expect(removed.message.contains("Files and edits that were not uploaded are in “/Users/ana/kept”."))
        #expect(removed.message.hasSuffix(PreservedFiles.hiddenFilesNote))
        #expect(removed.buttons == [.showInFinder, .done])

        let named = "The account was removed. Look in “/Users/ana/kept”."
        #expect(RemovalPrompt.failed(named, isRemoved: true, preserved: location).message == named + " " + PreservedFiles.hiddenFilesNote)
    }

    @Test func linksAndEmptyFoldersAreCalledThat() {
        let expected = "Links and empty folders that were not uploaded are in “/Users/ana/kept”."
        #expect(RemovalPrompt.preserved(in: location, holdsNoFiles: true).message.hasPrefix(expected))
        let failed = RemovalPrompt.failed("Refused.", isRemoved: true, preserved: location, holdsNoFiles: true)
        #expect(failed.message.contains(expected))
        #expect(!failed.message.contains("Files and edits"))
    }

    @Test func theOutcomeIsSaidOnce() {
        for text in ["The account was removed. A link is missing.", "The account was not removed, because of a link."] {
            let prompt = RemovalPrompt.failed(text, isRemoved: text.contains("was removed"), preserved: nil)
            #expect(prompt.title == "Remove Account")
            #expect(prompt.message == text)
        }
        #expect(RemovalPrompt.failed("Refused.", isRemoved: true, preserved: nil).title == "The account was removed")
    }

    @Test func anAccountWithoutFolderGetsNoWarningAboutOne() {
        let prompt = RemovalPrompt.confirmation(name: "Ana Ruiz", server: "cloud.example.com", folder: .missing)
        #expect(prompt.message == "Your files stay on the server. This account has no folder in Finder.")
        #expect(prompt.buttons == [.remove, .cancel])
    }

    @Test func accountsThatWouldLookTheSameAreToldApart() {
        func account(_ userID: String, _ server: String, name: String = "Ana") -> Account {
            Account(server: URL(string: "https://\(server)")!, loginName: userID, userID: userID, displayName: name)
        }
        let alone = account("bea", "a.example", name: "Bea")
        let first = account("ana", "a.example"), second = account("ana2", "a.example")
        let elsewhere = account("ana", "b.example")

        #expect(alone.listName(among: [alone, first]) == "Bea")
        #expect(first.listName(among: [first, second]) == "Ana (ana)")
        #expect(second.listName(among: [first, second]) == "Ana (ana2)")
        #expect(first.listName(among: [first, elsewhere]) == "Ana (a.example)")
        #expect(first.listName(among: [first, second, elsewhere]) == "Ana (ana, a.example)")

        #expect(first.dialogName(among: [first, second]) == "Ana (ana)")
        #expect(first.dialogName(among: [first, elsewhere]) == "Ana")
    }

    @Test func aRebuildSaysWhatIsLostBeforeItStarts() {
        let prompt = RemovalPrompt.rebuild(name: "Ana Ruiz", server: "cloud.example.com")

        #expect(prompt.title == "Rebuild the Finder folder of “Ana Ruiz — cloud.example.com”?")
        #expect(prompt.message.contains("What you keep downloaded has to be chosen again."))
        #expect(prompt.message.contains("Deletions, renames and moves that did not reach the server are not carried out there."))
        #expect(prompt.buttons.map(\.title) == ["Rebuild", "Cancel"])
    }
}
