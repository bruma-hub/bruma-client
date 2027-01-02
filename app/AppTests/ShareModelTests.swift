// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudShareWire
import Testing

private actor FakeShareService: ShareService {
    var sheet: ShareSheetInfo
    var listed: [ShareSummary]
    var failure: NSError?
    private(set) var drafts: [ShareDraft] = []
    private(set) var changes: [ShareChange] = []

    init(sheet: ShareSheetInfo, listed: [ShareSummary]) {
        self.sheet = sheet
        self.listed = listed
    }

    func fail(with failure: NSError) { self.failure = failure }

    /// Changes are refused, while everything can still be read.
    var refusal: NSError?
    func refuse(_ refusal: NSError?) { self.refusal = refusal }

    /// As somebody else would change the shares.
    func list(_ shares: [ShareSummary]) { listed = shares }

    func setSheet(_ sheet: ShareSheetInfo) { self.sheet = sheet }

    private func checkChange() throws {
        try check()
        if let refusal { throw refusal }
    }

    private func check() throws {
        if let failure { throw failure }
    }

    func info() throws -> ShareSheetInfo {
        try check()
        return sheet
    }

    func shares() throws -> [ShareSummary] {
        try check()
        return listed
    }

    func sharees(matching _: String) throws -> [Sharee] {
        try check()
        return [Sharee(kind: .user, id: "bo", name: "Bo")]
    }

    func create(_ draft: ShareDraft) throws {
        try checkChange()
        drafts.append(draft)
    }

    func update(_ change: ShareChange) throws {
        try checkChange()
        changes.append(change)
    }

    func delete(_ id: String) throws {
        try checkChange()
        listed.removeAll { $0.id == id }
    }
}

@MainActor struct ShareModelTests {
    private static let marker = "marker-4417"

    private let link = ShareSummary(
        id: "7", kind: .link, recipientName: "", canEdit: false, hasPassword: true, expiry: "2027-02-01",
        link: "https://example.invalid/s/abc", isMine: true
    )

    private func sheet(enforced: Bool = false) -> ShareSheetInfo {
        ShareSheetInfo(
            name: "Report.txt", isFolder: false, canShare: true, linkAllowed: true, editingAllowed: true,
            passwordEnforced: enforced, expiryEnforced: enforced, expiryDays: enforced ? 7 : nil, minimumSearchLength: 2
        )
    }

    private func loaded(_ service: FakeShareService) async -> ShareModel {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let model = ShareModel(service: service, today: Date(timeIntervalSince1970: 1_798_761_600), calendar: calendar)
        await model.load()
        return model
    }

    private func contents(of model: ShareModel) -> String {
        var text = ""
        dump(model, to: &text)
        return text
    }

    @Test func aChangeOfTheRightsKeepsPasswordAndDate() async {
        let service = FakeShareService(sheet: sheet(), listed: [link])
        let model = await loaded(service)
        #expect(!model.canSave(link))

        model.edits[link.id] = model.edit(of: link)
        model.edits[link.id]?.allowsEditing = true
        await model.save(link)

        #expect(await service.changes == [ShareChange(id: "7", allowsEditing: true)])
    }

    @Test func thePasswordFieldIsEmptyAfterSaving() async {
        let service = FakeShareService(sheet: sheet(), listed: [link])
        let model = await loaded(service)
        var edit = model.edit(of: link)
        edit.password = Self.marker
        model.edits[link.id] = edit

        await model.save(link)

        #expect(await service.changes == [ShareChange(id: "7", password: .set(Secret(Self.marker)))])
        #expect(!contents(of: model).contains(Self.marker))
    }

    @Test func thePasswordFieldIsEmptyAfterAnErrorAndTheRestStays() async {
        let service = FakeShareService(sheet: sheet(), listed: [link])
        let model = await loaded(service)
        var edit = model.edit(of: link)
        edit.password = Self.marker
        edit.allowsEditing = true
        model.edits[link.id] = edit
        await service.fail(with: NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError, userInfo: [NSLocalizedDescriptionKey: "Too short"]))

        await model.save(link)

        #expect(model.message == "Too short")
        #expect(model.edit(of: link).password.isEmpty)
        #expect(model.edit(of: link).allowsEditing)
        #expect(!contents(of: model).contains(Self.marker))
    }

    @Test func closingForgetsAPasswordNotYetSent() async {
        let model = await loaded(FakeShareService(sheet: sheet(enforced: true), listed: []))
        await model.startNewLink()
        model.newLink?.password = Self.marker

        model.close()

        #expect(!contents(of: model).contains(Self.marker))
    }

    @Test func requiredFieldsBlockANewLink() async {
        let service = FakeShareService(sheet: sheet(enforced: true), listed: [])
        let model = await loaded(service)

        await model.startNewLink()
        #expect(!model.canCreateLink)
        await model.createLink()
        #expect(await service.drafts.isEmpty)
        model.newLink?.password = Self.marker
        await model.createLink()

        #expect(await service.drafts == [ShareDraft(kind: .link, allowsEditing: false, password: Secret(Self.marker), expiry: "2027-01-08")])
        #expect(model.newLink == nil)
    }

    @Test func aLinkWithoutRequiredFieldsIsCreatedAtOnce() async {
        let service = FakeShareService(sheet: sheet(), listed: [])
        let model = await loaded(service)

        await model.startNewLink()

        #expect(await service.drafts == [ShareDraft(kind: .link, allowsEditing: false)])
    }

    @Test func switchingTheDateOffRemovesIt() async {
        let service = FakeShareService(sheet: sheet(), listed: [link])
        let model = await loaded(service)
        var edit = model.edit(of: link)
        edit.expires = false
        model.edits[link.id] = edit

        await model.save(link)

        #expect(await service.changes == [ShareChange(id: "7", expiry: .remove)])
    }

    @Test func aFailedDeleteKeepsTheRow() async {
        let service = FakeShareService(sheet: sheet(), listed: [link])
        let model = await loaded(service)
        await service.fail(with: NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInterrupted))

        await model.delete(link)

        #expect(model.shares == [link])
        #expect(model.message == "Bruma did not answer. Try again in a moment.")
    }

    @Test func anAccountWhichNeedsSignInSaysSo() async {
        let service = FakeShareService(sheet: sheet(), listed: [])
        await service.fail(with: NSFileProviderError(.notAuthenticated) as NSError)

        let model = await loaded(service)

        #expect(model.phase == .failed("Open Bruma and sign in again."))
    }

    private let refusal = NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError, userInfo: [NSLocalizedDescriptionKey: "Refused"])

    private var openLink: ShareSummary {
        var share = link
        share.hasPassword = false
        return share
    }

    @Test func aSecondClickDoesNotCreateALinkWithoutThePasswordAskedFor() async {
        let service = FakeShareService(sheet: sheet(), listed: [])
        let model = await loaded(service)
        model.newLink = ShareEdit(allowsEditing: false, password: Self.marker, expires: false, expiry: .distantPast)
        await service.refuse(refusal)
        await model.createLink()
        await service.refuse(nil)

        #expect(!model.canCreateLink)
        await model.createLink()

        #expect(await service.drafts.isEmpty)
        model.newLink?.password = Self.marker
        await model.createLink()
        #expect(await service.drafts == [ShareDraft(kind: .link, allowsEditing: false, password: Secret(Self.marker))])
    }

    @Test func aSecondSaveDoesNotGoWithoutThePasswordAskedFor() async {
        let service = FakeShareService(sheet: sheet(), listed: [openLink])
        let model = await loaded(service)
        var edit = model.edit(of: openLink)
        edit.password = Self.marker
        edit.allowsEditing = true
        model.edits[openLink.id] = edit
        await service.refuse(refusal)
        await model.save(openLink)
        await service.refuse(nil)

        #expect(!model.canSave(openLink))
        #expect(model.hasUnsentChanges)
        await model.save(openLink)

        #expect(await service.changes.isEmpty)
    }

    @Test func whatWasChangedElsewhereIsNotPutBack() async {
        let other = ShareSummary(id: "9", kind: .user, recipientName: "Bo", canEdit: false, hasPassword: false, expiry: nil, link: nil, isMine: true)
        let service = FakeShareService(sheet: sheet(), listed: [link, other])
        let model = await loaded(service)
        var edit = model.edit(of: link)
        edit.allowsEditing = true
        model.edits[link.id] = edit
        var elsewhere = link
        elsewhere.expiry = "2027-03-01"
        await service.list([elsewhere, other])

        await model.delete(other)
        await model.save(elsewhere)

        #expect(await service.changes == [ShareChange(id: "7", allowsEditing: true)])
    }

    @Test func aValueAlsoChangedElsewhereShowsTheNewState() async {
        let service = FakeShareService(sheet: sheet(), listed: [link])
        let model = await loaded(service)
        var edit = model.edit(of: link)
        edit.expiry = model.date(ofDay: "2027-04-01")!
        model.edits[link.id] = edit
        var elsewhere = link
        elsewhere.expiry = "2027-03-01"
        await service.list([elsewhere])

        await model.share(with: Sharee(kind: .user, id: "bo", name: "Bo"))

        #expect(model.edit(of: elsewhere).expiry == model.date(ofDay: "2027-03-01"))
        #expect(!model.canSave(elsewhere))
    }

    @Test func aRevokedSignInOffersToSignIn() async {
        let service = FakeShareService(sheet: sheet(), listed: [link])
        let model = await loaded(service)
        await service.refuse(NSFileProviderError(.notAuthenticated) as NSError)

        await model.delete(link)

        #expect(model.needsSignIn)
        #expect(model.message == "Open Bruma and sign in again.")
    }

    @Test func editingWhichIsOnCanBeSwitchedOffWhereItIsNoLongerOffered() async {
        var info = sheet()
        info.linkEditingAllowed = false
        var editable = link
        editable.canEdit = true
        let model = await loaded(FakeShareService(sheet: info, listed: [editable]))

        #expect(model.offersEditing(editable))
        #expect(!model.offersEditing(link))
    }

    @Test func sharingWithAPersonFollowsTheToggle() async {
        let service = FakeShareService(sheet: sheet(), listed: [])
        let model = await loaded(service)
        model.newShareAllowsEditing = true
        model.searchText = "bo"
        await model.search()

        await model.share(with: model.found[0])

        #expect(await service.drafts == [ShareDraft(kind: .user, recipient: "bo", allowsEditing: true)])
        #expect(model.searchText.isEmpty)
        #expect(model.found.isEmpty)
    }

    @Test func aShortSearchAsksNothing() async {
        let model = await loaded(FakeShareService(sheet: sheet(), listed: []))
        model.searchText = "b"

        await model.search()

        #expect(model.found.isEmpty)
        #expect(model.searched.isEmpty)
    }

    @Test func aServerWithoutSharingListsNothing() async {
        var info = sheet()
        info.canShare = false
        let model = await loaded(FakeShareService(sheet: info, listed: [link]))

        #expect(model.phase == .ready)
        #expect(model.shares.isEmpty)
    }

    @Test func theFormOfANewLinkCanStillBeReadOnceItIsGone() async {
        let service = FakeShareService(sheet: sheet(), listed: [])
        let model = await loaded(service)
        await model.startNewLink()
        #expect(model.newLink == nil)

        var late = model.linkForm
        late.password = Self.marker
        model.linkForm = late

        #expect(model.newLink == nil)
        #expect(!contents(of: model).contains(Self.marker))
    }

    @Test func theEngineIsAskedWithTheProvidersIdentifier() async {
        let found = await providerIdentifier(of: .init("__fp/fs/docID(12)")) { _ in
            URL(filePath: "/Bruma/Report.txt")
        } identify: { url in
            .init(url.lastPathComponent == "Report.txt" ? "00011416" : "other")
        }

        #expect(found == .init("00011416"))
    }

    @Test func anItemWhichCannotBeLocatedKeepsItsIdentifier() async {
        let found = await providerIdentifier(of: .init("00011416")) { _ in
            throw NSFileProviderError(.noSuchItem)
        } identify: { _ in
            .init("other")
        }

        #expect(found == .init("00011416"))
    }
}
