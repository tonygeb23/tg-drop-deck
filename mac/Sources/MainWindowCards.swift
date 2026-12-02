// The board's sound cards, followed and said.
//
// Windows 3.10.1 and 4.0.0: `_follow_board_cards`, `_cards_not_here`,
// `_follow_output_rate` and the startup line's card sentences.
//
//   * Opening a board moves the sound to the board's own cards, and only when
//     they really differ, because moving stops every sound and reopens them.
//   * A card the board names that is not plugged in is SAID, never a box, and
//     never silently swapped for the system default: a missing bank card is
//     on the main output and a missing monitor card is no monitor card.
//   * A card that is here and would not open falls back, and says so.
//   * After any rebuild the microphone and every source follow the main
//     output's rate, or they go out sharp or flat.

import Foundation

extension MainWindow {

    // ------------------------------------------------------------ the rate ---

    /// The microphone AND every source onto the main output's rate.
    ///
    /// Both are read by the main output, so both have to arrive at its rate.
    /// Nothing followed on the Mac, so after a change of card the microphone
    /// and every source went on at the old rate: sharp or flat on the air until
    /// something restarted them. Each moves only if its rate changed. Called
    /// after every rebuild of the cards.
    func followOutputRate() {
        let rate = group.sampleRate
        let wasOpen = mic.isOpen
        mic.setOutputRate(rate)
        if wasOpen && !mic.isOpen {
            // It was reopened at the new rate and would not come back. Said,
            // because a presenter talking into a closed microphone cannot see it.
            speaker.announceState("Microphone off. It would not open again on the new "
                + "sound card. \(mic.lastError ?? "")")
            updateStatusLine()
            updateAirMenu()
        }
        for source in sourceGroup.all {
            (source as? BaseSource)?.setOutputRate(rate)
        }
    }

    // ----------------------------------------------------------- the cards ---

    /// Every card the board names that is here, remembered by name, so a card
    /// unplugged tomorrow can still be called what it is.
    func rememberCardNames() {
        var uids = [board.deviceUID, board.micOutputUID].compactMap { $0 }
        uids += board.bankDevices.values
        for uid in uids where !uid.isEmpty {
            if let name = AudioDevices.name(forUID: uid) { CardNames.remember(uid, name) }
        }
    }

    /// The cards the open board asks for, on this machine.
    func boardCardPlan() -> CardPlan {
        MixerGroup.plan(main: board.deviceUID, banks: board.bankDevices,
                        monitor: board.micOutputUID, cards: group.cards)
    }

    /// A sentence for each card the board names that is not plugged in.
    /// Windows' `_cards_not_here`.
    func cardsNotHere() -> [String] {
        rememberCardNames()
        return MainWindow.cardsNotHere(plan: boardCardPlan(), board: board,
                                       remembered: CardNames.recall)
    }

    /// What the startup line and the Loaded line say about the cards: a card
    /// that would not open, then a card that is not here. Empty when all is
    /// well. **The Loaded line should carry these**, after `adopt`.
    func cardSentences() -> [String] {
        group.problems + cardsNotHere()
    }

    /// Open the board's own sound cards and monitor card, if they differ from
    /// the ones open. Returns what to say: never a box, because this runs
    /// inside Open, New and a reload. Windows' `_follow_board_cards`.
    @discardableResult
    func followBoardCards() -> [String] {
        let notes = cardsNotHere()
        guard !boardCardPlan().sameCards(as: group.plan) else { return notes }
        rebuildOutputs()
        return notes + group.problems
    }

    /// Close every card and open the board's, then put back everything that
    /// was reading or writing the old ones: the sources, the monitor, the
    /// playlist's monitor fader, the decode cache, the rate the inputs arrive
    /// at, and the send's taps.
    ///
    /// **A running send is not restarted.** Its own card is not one of these,
    /// so it carries on, and only its taps are put on the new mixers: a call
    /// on the other end of it never gaps. The stream and the recorders are on
    /// `group.taps`, which `start` puts on every new mixer.
    func rebuildOutputs() {
        group.stopAll(fadeOut: 0.0, atOnce: true)
        group.rebuild(mainDeviceUID: board.deviceUID,
                      bankDevices: board.bankDevices,
                      monitorDeviceUID: board.micOutputUID)
        group.apply(board)
        group.start()
        group.primary.airSource = sourceGroup
        group.monitorMixer.monitorSource = sourceMonitor
        for m in group.mixers.values { m.playlistMonitorOnly = board.playlistMonitorOnly }
        group.warmCache(board)
        followOutputRate()
        syncSend()
    }

    /// The sentences, apart from any window so the self test can ask them.
    /// `remembered` is what a card was called the last time it was here.
    static func cardsNotHere(plan: CardPlan, board: Board,
                             remembered: (String) -> String?) -> [String] {
        var said: [String] = []
        if let uid = plan.missingMain {
            let name = board.deviceName ?? remembered(uid) ?? "its own sound card"
            said.append("This board plays through \(name), which is not here, so it is "
                + "playing through the system default")
        }
        let windowsBanks = board.keptKey("bank_devices") as? [String: Any]
        for bank in plan.missingBanks.keys.sorted() {
            let uid = plan.missingBanks[bank]!
            let windows = (windowsBanks?[String(bank)] as? [String: Any])?["name"] as? String
            let name = remembered(uid) ?? windows ?? "a sound card of its own"
            said.append("\(board.bankName(bank)) goes to \(name), which is not here, so it "
                + "is on the main output")
        }
        if let uid = plan.missingMonitor {
            let windows = board.keptKey("mic_output_name") as? String
            let name = remembered(uid) ?? windows ?? "another sound card"
            said.append("What you hear was set to \(name), which is not here, so it is the "
                + "same as the soundboard")
        }
        return said
    }
}

/// What each card was called when it was last here, by UID, on this Mac.
///
/// The Mac saves a card by its UID, and Core Audio has no name for a card that
/// is not plugged in, so without this a missing card could only be called "a
/// sound card". Windows saves the name, and a board from Windows is read for it.
enum CardNames {
    private static let key = "rememberedCardNames"

    static func remember(_ uid: String, _ name: String) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        guard all[uid] != name else { return }
        all[uid] = name
        UserDefaults.standard.set(all, forKey: key)
    }

    static func recall(_ uid: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[uid]
    }
}
