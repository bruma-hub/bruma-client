//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudShareWire
import Testing

@Suite("Share rules")
struct ShareRulesTests {
    private static let file = 27
    private static let folder = 31

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static func date(_ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2027, month: 1, day: day))!
    }

    private func info(password: Bool = false, expiry: Bool = false, days: Int? = nil) -> ShareSheetInfo {
        .init(
            name: "a", isFolder: false, canShare: true, linkAllowed: true, editingAllowed: true,
            passwordEnforced: password, expiryEnforced: expiry, expiryDays: days, minimumSearchLength: 0
        )
    }

    @Test func theLettersOfAnItemBecomePermissionBits() {
        #expect(ShareRules.itemPermissions("RGDNVW") == Self.file)
        #expect(ShareRules.itemPermissions("SRGDNVCK") == Self.folder)
        #expect(ShareRules.itemPermissions("G") == 1)
        #expect(ShareRules.canEdit(19))
        #expect(!ShareRules.canEdit(17))
    }

    @Test func aPublicLinkReadsOrEdits() {
        #expect(ShareRules.linkPermissions(allowsEditing: false, item: Self.folder, isFolder: true) == 1)
        #expect(ShareRules.linkPermissions(allowsEditing: true, item: Self.folder, isFolder: true) == 15)
        #expect(ShareRules.linkPermissions(allowsEditing: true, item: Self.file, isFolder: false) == 3)
        #expect(ShareRules.linkPermissions(allowsEditing: true, item: 17, isFolder: false) == 1)
    }

    @Test func aPersonGetsTheDefaultRightsAsFarAsTheItemAllowsThem() {
        #expect(ShareRules.newRecipientPermissions(defaults: 31, allowsEditing: true, item: Self.folder, isFolder: true) == 31)
        #expect(ShareRules.newRecipientPermissions(defaults: 31, allowsEditing: false, item: Self.folder, isFolder: true) == 17)
        #expect(ShareRules.newRecipientPermissions(defaults: 31, allowsEditing: true, item: 31, isFolder: false) == 19)
        #expect(ShareRules.newRecipientPermissions(defaults: 1, allowsEditing: true, item: Self.file, isFolder: false) == 3)
        #expect(ShareRules.newRecipientPermissions(defaults: 31, allowsEditing: true, item: 17, isFolder: false) == 17)
    }

    @Test func aChangeOfEditingKeepsTheOtherRights() {
        #expect(ShareRules.changedPermissions(17, allowsEditing: true, item: Self.file, isFolder: false) == 19)
        #expect(ShareRules.changedPermissions(19, allowsEditing: false, item: Self.file, isFolder: false) == 17)
        #expect(ShareRules.changedPermissions(31, allowsEditing: false, item: Self.folder, isFolder: true) == 17)
        #expect(ShareRules.changedPermissions(1, allowsEditing: true, item: Self.folder, isFolder: true) == 15)
    }

    @Test(arguments: [false, true])
    func aLinkForUploadsOnlyNeverBecomesReadable(allowsEditing: Bool) {
        #expect(!ShareRules.canChangeEditing(4))
        #expect(ShareRules.canChangeEditing(1))
        #expect(ShareRules.changedPermissions(4, allowsEditing: allowsEditing, item: Self.folder, isFolder: true) == 4)
    }

    @Test func aDayOfAnotherCalendarIsWrittenWithTheYearTheServerCounts() {
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = Self.calendar.timeZone
        #expect(ShareRules.day(Self.date(5), calendar: buddhist) == "2027-01-05")
    }

    @Test func onlyALinkNeedsWhatTheServerEnforces() {
        let enforced = info(password: true, expiry: true)
        #expect(ShareRules.requiresPassword(.link, enforced))
        #expect(ShareRules.requiresExpiry(.link, enforced))
        #expect(!ShareRules.requiresPassword(.user, enforced))
        #expect(!ShareRules.requiresExpiry(.group, enforced))
        #expect(!ShareRules.requiresPassword(.link, info()))
    }

    @Test func theDateStaysWithinTheAllowedDays() {
        let limited = ShareRules.expiryRange(today: Self.date(1), info(expiry: true, days: 7), calendar: Self.calendar)
        #expect(limited == Self.date(2) ... Self.date(8))

        let free = ShareRules.expiryRange(today: Self.date(1), info(days: 7), calendar: Self.calendar)
        #expect(free == Self.date(2) ... .distantFuture)
    }

    @Test func aDayIsWrittenAsTheServerReadsIt() {
        #expect(ShareRules.day(Self.date(5), calendar: Self.calendar) == "2027-01-05")
    }

    @Test func aPasswordShowsItselfNowhere() throws {
        let draft = ShareDraft(kind: .link, allowsEditing: false, password: Secret("marker-9731"))
        var dumped = ""
        dump(draft, to: &dumped)

        for text in ["\(draft)", String(reflecting: draft), dumped, "\(draft.password!)", draft.password!.debugDescription] {
            #expect(!text.contains("marker-9731"))
        }
        #expect(try JSONDecoder().decode(ShareDraft.self, from: JSONEncoder().encode(draft)).password?.revealed == "marker-9731")
    }
}
