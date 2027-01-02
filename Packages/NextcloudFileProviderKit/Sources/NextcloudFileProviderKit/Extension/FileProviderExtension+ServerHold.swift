//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation

///
/// Nothing is sent while the server has new terms of service waiting or its version is not supported. It is held like a pause, for this domain only.
///
/// The app says so. Terms are also noticed here, by a request the server refuses, so that no such refusal is taken for a missing permission.
///
extension FileProviderExtension {
    var serverHold: ServerHoldReason? { serverHoldState.withLock { $0.reason } }

    var serverGate: ServerGate {
        ServerGate(
            isHeld: { [weak self] in self?.serverHold != nil },
            isRefusedForTerms: { [weak self] in await self?.isRefusedForTerms() ?? false }
        )
    }

    public func setServerHold(_ reason: String?, completionHandler: (@Sendable () -> Void)?) {
        let reason = reason.flatMap(ServerHoldReason.init)
        // An app which heard nothing of the terms, as after a reconnect, is not taken at its word.
        // Without an account nothing can be asked here, and the app says nil only after the server's answer.
        guard reason == nil, serverHold == .terms, ncAccount != nil else {
            setServerHold(reason)
            completionHandler?()
            return
        }
        Task {
            await endTermsHoldIfAccepted()
            if serverHold == .terms { app?.reportServerHold?(ServerHoldReason.terms.rawValue, forDomainIdentifier: domain.identifier.rawValue) }
            completionHandler?()
        }
    }

    func setServerHold(_ reason: ServerHoldReason?) {
        changeServerHold(to: reason) { _ in true }
    }

    /// One change at a time, with what follows from it.
    private func changeServerHold(to reason: ServerHoldReason?, if isAllowed: (ServerHoldReason?) -> Bool) {
        holdChanges.lock()
        defer { holdChanges.unlock() }

        let isChanged = serverHoldState.withLockUnchecked { state in
            guard isAllowed(state.reason), state.reason != reason else { return false }
            state.reason = reason
            state.termsCheck?.cancel()
            state.termsCheck = reason == .terms ? Task { [weak self] in await self?.awaitAcceptedTerms() } : nil
            return true
        }
        guard isChanged else { return }

        logger.info("Received why nothing is to be sent to the server.", [.name: reason?.rawValue ?? "nothing"])
        config.serverHold = reason?.rawValue
        if reason == .terms, let database = usableDatabase {
            withdrawPermissionQuestions(in: database)
        }
        if blockSync {
            runningOperations.hold()
        } else {
            resumeAfterBlock()
            // What was refused before the cause was known waits for this.
            Task { [repeatHeldChanges] in try? await repeatHeldChanges() }
        }
        app?.reportOpenFailuresChanged(forDomainIdentifier: domain.identifier.rawValue)
    }

    func withdrawPermissionQuestions(in database: FilesDatabaseManager) {
        do {
            try database.withdrawPermissionQuestions()
        } catch {
            logger.error("Could not withdraw the questions about permissions.", [.error: error])
        }
    }

    /// Only asked after a refusal. Without an answer it stays one about permissions, unless terms are known to be open.
    private func isRefusedForTerms() async -> Bool {
        if serverHold != nil { return true }
        guard let account = ncAccount, await termsAnswer(account, fresh: false) == .unsigned else { return false }

        // A hold for the version, set meanwhile, is not replaced, and an account removed meanwhile gets none.
        changeServerHold(to: .terms) { $0 == nil && ncAccount != nil }
        if serverHold == .terms { app?.reportServerHold?(ServerHoldReason.terms.rawValue, forDomainIdentifier: domain.identifier.rawValue) }
        return true
    }

    private func termsAnswer(_ account: Account, fresh: Bool) async -> TermsAnswer {
        // Through the rate limit, but not through the hold which it is to end.
        let server = RateLimitedRemote(ncKit, limit: rateLimit, requests: runningRequests)
        return await termsQuestion.answer(fresh: fresh) {
            TermsAnswer(await server.sendOCS(TermsAnswer.request, account: account))
        }
    }

    private func endTermsHoldIfAccepted() async {
        guard let account = ncAccount, await termsAnswer(account, fresh: true).allowsRequests else { return }
        changeServerHold(to: nil) { $0 == .terms }
    }

    /// Goes on without the app, which may not run.
    private func awaitAcceptedTerms() async {
        while !Task.isCancelled {
            await waitBeforeTermsCheck()
            guard !Task.isCancelled, isActive, serverHold == .terms else { return }
            // While paused nothing is asked.
            if config.blockSync != true { await endTermsHoldIfAccepted() }
        }
    }
}
