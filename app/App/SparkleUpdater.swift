// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Sparkle

/// Sparkle with its standard windows. It asks the person before it checks by itself, and before it installs.
/// The delegate's methods are optional, so their selectors are spelled out: a misnamed one would never be called.
@MainActor final class SparkleUpdater: NSObject, UpdaterLink, SPUUpdaterDelegate {
    private let gate: RelaunchGate
    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)

    init(gate: RelaunchGate) {
        self.gate = gate
        super.init()
    }

    var checksAutomatically: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    func start() { controller.startUpdater() }
    func check() { controller.checkForUpdates(nil) }

    @objc(updater:mayPerformUpdateCheck:error:)
    func updater(_: SPUUpdater, mayPerform check: SPUUpdateCheck) throws {
        guard gate.mayShowUpdate(isAskedFor: check == .updates) else {
            throw NSError(
                domain: NSCocoaErrorDomain, code: NSUserCancelledError,
                userInfo: [NSLocalizedDescriptionKey: "An update is already waiting to be installed. Quit Bruma to install it sooner."]
            )
        }
    }

    // From here on Sparkle's installer waits for the app to end, however it ends.
    @objc(updater:willExtractUpdate:)
    func updater(_: SPUUpdater, willExtractUpdate _: SUAppcastItem) { gate.updateIsStaged() }

    @objc(updater:userDidMakeChoice:forUpdate:state:)
    func updater(_: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate _: SUAppcastItem, state _: SPUUserUpdateState) {
        if choice == .skip { gate.updateWasDropped() }
    }

    // After a failed extraction or installation nothing is left for a quit to install. Other errors, such as a check
    // that found no feed, leave the installer waiting.
    @objc(updater:didAbortWithError:)
    func updater(_: SPUUpdater, didAbortWithError error: any Error) {
        let error = error as NSError
        // The numbers of Sparkle's SUError: extraction and installation, and of these the installation put off.
        let unpackingOrInstalling = 3000 ..< 5000
        let putOff = 4008
        if error.domain == SUSparkleErrorDomain, unpackingOrInstalling.contains(error.code),
           error.code != putOff {
            gate.updateWasDropped()
        }
    }

    @objc(updater:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)
    func updater(_: SPUUpdater, shouldPostponeRelaunchForUpdate _: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        gate.release(installHandler)
        return true
    }
}
