// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudShareWire
import Observation
import OSLog

/// What the sheet asks the engine about one item.
protocol ShareService: Sendable {
    func info() async throws -> ShareSheetInfo
    func shares() async throws -> [ShareSummary]
    func sharees(matching text: String) async throws -> [Sharee]
    func create(_ draft: ShareDraft) async throws
    func update(_ change: ShareChange) async throws
    func delete(_ id: String) async throws
}

/// macOS hands the sheet identifiers of its own for the items of a replicated extension; the engine knows the provider's.
func providerIdentifier(
    of item: NSFileProviderItemIdentifier,
    locate: @Sendable (NSFileProviderItemIdentifier) async throws -> URL,
    identify: @Sendable (URL) async throws -> NSFileProviderItemIdentifier
) async -> NSFileProviderItemIdentifier {
    do {
        return try await identify(locate(item))
    } catch {
        return item
    }
}

/// What the person entered for a share, or for a new public link.
struct ShareEdit: Equatable {
    var allowsEditing: Bool
    var password = ""
    var isChangingPassword = false
    var removesPassword = false
    var expires: Bool
    var expiry: Date
    /// A password was asked for and has not been accepted yet, so nothing goes without one.
    var needsPassword = false

    mutating func emptyPasswordToSend() {
        guard !password.isEmpty else { return }
        needsPassword = true
        password = ""
    }
}

@MainActor @Observable final class ShareModel {
    enum Phase: Equatable {
        case loading, ready
        case failed(String)
    }

    private(set) var phase = Phase.loading
    private(set) var info: ShareSheetInfo?
    private(set) var shares: [ShareSummary] = []
    /// Why the last action did not happen.
    private(set) var message: String?
    private(set) var isBusy = false
    private(set) var found: [Sharee] = []
    /// The text the server has answered a search for.
    private(set) var searched = ""
    private(set) var needsSignIn = false
    var edits: [String: ShareEdit] = [:]
    var newLink: ShareEdit?
    var searchText = ""
    var newShareAllowsEditing = false

    private let service: any ShareService
    private let today: Date
    private let calendar: Calendar
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "", category: "ShareModel")

    init(service: any ShareService, today: Date = .now, calendar: Calendar = .current) {
        self.service = service
        self.today = today
        self.calendar = calendar
    }

    func load() async {
        phase = .loading
        needsSignIn = false
        do {
            let info = try await service.info()
            let shares = info.canShare ? try await service.shares() : []
            self.info = info
            newShareAllowsEditing = info.newShareAllowsEditing
            show(shares)
            phase = .ready
        } catch {
            phase = .failed(failure(error))
        }
    }

    // MARK: - Dates

    var expiryRange: ClosedRange<Date> {
        guard let info else { return today ... .distantFuture }
        return ShareRules.expiryRange(today: today, info, calendar: calendar)
    }

    func date(ofDay day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    // MARK: - The shares there are

    func edit(of share: ShareSummary) -> ShareEdit {
        edits[share.id] ?? initialEdit(of: share)
    }

    private func initialEdit(of share: ShareSummary) -> ShareEdit {
        let expiry = share.expiry.flatMap(date(ofDay:))
        return ShareEdit(allowsEditing: share.canEdit, expires: expiry != nil, expiry: expiry ?? expiryRange.upperBound.capped(from: expiryRange.lowerBound))
    }

    func offersEditing(_ share: ShareSummary) -> Bool {
        guard let info, share.canChangeEditing else { return false }
        // Editing which is on can always be switched off.
        return share.canEdit || (share.kind == .link ? info.linkEditingAllowed : info.editingAllowed)
    }

    /// Whether closing now would drop something entered.
    var hasUnsentChanges: Bool {
        newLink != nil || shares.contains { share in
            share.isMine && (change(of: share) != ShareChange(id: share.id) || edit(of: share).needsPassword)
        }
    }

    /// What was entered on a share, on top of what the server now lists. A value changed elsewhere is shown as it is there.
    private func rebased(_ edit: ShareEdit, from old: ShareSummary, to new: ShareSummary) -> ShareEdit {
        var result = initialEdit(of: new)
        if new.canEdit == old.canEdit { result.allowsEditing = edit.allowsEditing }
        if new.expiry == old.expiry {
            result.expires = edit.expires
            result.expiry = edit.expiry
        }
        // A share which has since got a password needs none from here.
        if old.hasPassword || !new.hasPassword {
            result.password = edit.password
            result.isChangingPassword = edit.isChangingPassword
            result.needsPassword = edit.needsPassword
        }
        if new.hasPassword == old.hasPassword { result.removesPassword = edit.removesPassword }
        return result
    }

    /// Only what differs from the share as the server listed it.
    private func change(of share: ShareSummary) -> ShareChange {
        let edit = edit(of: share)
        var change = ShareChange(id: share.id)
        if edit.allowsEditing != share.canEdit { change.allowsEditing = edit.allowsEditing }
        if edit.removesPassword {
            change.password = .remove
        } else if !edit.password.isEmpty {
            change.password = .set(Secret(edit.password))
        }
        if !edit.expires {
            if share.expiry != nil { change.expiry = .remove }
        } else {
            let day = ShareRules.day(edit.expiry, calendar: calendar)
            if day != share.expiry { change.expiry = .set(day) }
        }
        return change
    }

    func canSave(_ share: ShareSummary) -> Bool {
        guard let info, !isBusy, change(of: share) != ShareChange(id: share.id) else { return false }
        let edit = edit(of: share)
        if edit.needsPassword || (ShareRules.requiresPassword(share.kind, info) && !share.hasPassword), edit.password.isEmpty { return false }
        return edit.expires || !ShareRules.requiresExpiry(share.kind, info)
    }

    func save(_ share: ShareSummary) async {
        guard canSave(share) else { return }
        let change = change(of: share)
        edits[share.id]?.emptyPasswordToSend()
        await perform {
            try await service.update(change)
            edits[share.id] = nil
        }
    }

    func delete(_ share: ShareSummary) async {
        await perform {
            try await service.delete(share.id)
            edits[share.id] = nil
        }
    }

    // MARK: - New shares

    /// What the form of a new link shows and changes. SwiftUI can still read it after the form is gone, and what it writes then is dropped.
    var linkForm: ShareEdit {
        get { newLink ?? ShareEdit(allowsEditing: false, expires: false, expiry: expiryRange.lowerBound) }
        set {
            if newLink != nil { newLink = newValue }
        }
    }

    /// Creates the link at once, unless the server wants something entered first.
    func startNewLink() async {
        guard let info, info.linkAllowed else { return }
        let needsExpiry = ShareRules.requiresExpiry(.link, info)
        newLink = ShareEdit(allowsEditing: false, expires: needsExpiry, expiry: expiryRange.upperBound.capped(from: expiryRange.lowerBound))
        if !ShareRules.requiresPassword(.link, info), !needsExpiry {
            await createLink()
        }
    }

    var canCreateLink: Bool {
        guard let info, let newLink, !isBusy else { return false }
        if newLink.needsPassword || ShareRules.requiresPassword(.link, info), newLink.password.isEmpty { return false }
        return newLink.expires || !ShareRules.requiresExpiry(.link, info)
    }

    func createLink() async {
        guard canCreateLink, let link = newLink else { return }
        let draft = ShareDraft(
            kind: .link, allowsEditing: link.allowsEditing, password: link.password.isEmpty ? nil : Secret(link.password),
            expiry: link.expires ? ShareRules.day(link.expiry, calendar: calendar) : nil
        )
        newLink?.emptyPasswordToSend()
        await perform {
            try await service.create(draft)
            newLink = nil
        }
    }

    func search() async {
        let text = searchText
        guard let info, !text.isEmpty, text.count >= info.minimumSearchLength else {
            found = []
            return
        }
        do {
            let sharees = try await service.sharees(matching: text)
            // An older answer can arrive after a newer one.
            if text == searchText {
                found = sharees
                searched = text
            }
        } catch {
            if text == searchText { message = failure(error) }
        }
    }

    func share(with sharee: Sharee) async {
        await perform {
            try await service.create(ShareDraft(kind: sharee.kind, recipient: sharee.id, allowsEditing: newShareAllowsEditing))
            searchText = ""
            found = []
        }
    }

    // MARK: -

    /// Forgets what was entered, passwords first of all.
    func close() {
        edits = [:]
        newLink = nil
        searchText = ""
        found = []
    }

    private func perform(_ action: () async throws -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        message = nil
        needsSignIn = false
        do {
            try await action()
            show(try await service.shares())
        } catch {
            message = failure(error)
            // The server may have done it all the same, and a second try must not double it.
            if let listed = try? await service.shares() { show(listed) }
        }
    }

    private func show(_ listed: [ShareSummary]) {
        var kept: [String: ShareEdit] = [:]
        for new in listed {
            guard let edit = edits[new.id], let old = shares.first(where: { $0.id == new.id }) else { continue }
            kept[new.id] = rebased(edit, from: old, to: new)
        }
        shares = listed
        edits = kept
    }

    private func failure(_ error: any Error) -> String {
        Self.log(error)
        let reason = error as NSError
        if reason.domain == NSFileProviderErrorDomain, reason.code == NSFileProviderError.Code.notAuthenticated.rawValue {
            needsSignIn = true
        }
        return Self.message(for: error)
    }

    // A server's message can hold names, so only the code is logged.
    private static func log(_ error: any Error) {
        let error = error as NSError
        logger.error("A request about shares failed: \(error.domain, privacy: .public) \(error.code)")
    }

    static func message(for error: any Error) -> String {
        let error = error as NSError
        if error.domain == NSFileProviderErrorDomain, error.code == NSFileProviderError.Code.notAuthenticated.rawValue {
            return "Open Bruma and sign in again."
        }
        // The codes with which Foundation reports a connection that did not carry the request.
        if error.domain == NSCocoaErrorDomain, (NSXPCConnectionErrorMinimum ... NSXPCConnectionErrorMaximum).contains(error.code) {
            return "Bruma did not answer. Try again in a moment."
        }
        return error.localizedDescription
    }
}

private extension Date {
    /// The last day of a range without an end is no date to start a picker on.
    func capped(from start: Date) -> Date {
        self == .distantFuture ? start.addingTimeInterval(6 * 86400) : self
    }
}
