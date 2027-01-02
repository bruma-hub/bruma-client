// SPDX-FileCopyrightText: 2027 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Testing

@MainActor struct AppPresenceTests {
    private final class Events {
        var all: [String] = []
    }

    private let events = Events()
    private let presence: AppPresence

    init() {
        let events = events
        presence = AppPresence(
            setDockIcon: { events.all.append($0 ? "dock" : "no dock") }, takeKeyboard: { events.all.append("keyboard") }
        )
    }

    @Test func aClickShowsTheDockIconBeforeTheWindowAndThenTakesTheKeyboard() {
        presence.show { events.all.append("open") }

        #expect(events.all == ["dock", "open", "keyboard"])
    }

    @Test func thePanelIsLeftBeforeTheWindowOpens() {
        presence.show(leaving: { events.all.append("leave panel") }) { events.all.append("open") }

        #expect(events.all == ["leave panel", "dock", "open", "keyboard"])
    }

    @Test func aWindowWhichAppearsByItselfDoesNotTakeTheKeyboard() {
        presence.windowAppeared()

        #expect(events.all == ["dock"])
    }

    @Test func theDockIconGoesWithTheLastWindow() {
        presence.windowAppeared()
        presence.windowAppeared()
        presence.windowDisappeared()
        #expect(events.all == ["dock", "dock"])

        presence.windowDisappeared()

        #expect(events.all.last == "no dock")
    }
}
