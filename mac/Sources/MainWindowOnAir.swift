// The window's half of the on air sound and loudness matching: putting the
// board's settings onto every chain, Option+Shift+P's quick compare, the
// sentences that say a compare was left bypassed, and the background pass
// that measures how loud every song and pad is.
//
// Ports of `ui._apply_onair`, `_on_onair_compare`, `_onair_label`,
// `_bypass_words`, `_pad_holding` and the loudness half of the background tag
// pass in dropdeck/ui.py. The keys are the Mac's: Command+R, Option+Shift+O,
// Command+Shift+H and Option+Shift+P.

import AppKit
import Carbon.HIToolbox

extension DuckBus: MusicDownSource {}

/// The background loudness pass's own state, held by the window.
final class LoudnessPass {
    fileprivate var busy = false
    fileprivate var again = false
    fileprivate var generation = -1
    fileprivate var flag = StopFlag()
    /// Stop whatever is being measured, within one 100 ms piece.
    func stop() { flag.set() }
}

/// Once a session, the hint about where to hear a compare.
private enum OnAirSession {
    static var toldCompareEar = false
}

extension MainWindow {

    /// The on air sound is processing what goes out right now.
    var onAirActive: Bool { board.onAirOn && !onAirBypassed }

    /// Put the board's on air sound on everything that carries the show.
    ///
    /// Every chain (the two streams, the two recorders and the send) follows
    /// `OnAirControl.shared` on its next block, so nothing here has to find
    /// them. The mixers stop soft clipping the air and send sums while it is
    /// on, because the ceiling does that on the summed show; the presenter's
    /// own output is bent either way. The playlist's matching and the
    /// microphone's talk detection ride along, because they come from the
    /// same board at the same moments.
    func applyOnAir() {
        let control = OnAirControl.shared
        control.source = group.duckBus
        control.set(on: onAirActive, even: board.onAirEven, ceilingDB: board.onAirCeilingDB)
        group.airSoftClip = !onAirActive
        player?.matchLoudness = board.matchLoudness
        mic?.talkDetect = board.talkDuck
        updateAirMenu()
    }

    /// Option+Shift+P. The on air sound off, and on again, to compare.
    ///
    /// Essential speech, because the answer is the whole point: somebody
    /// comparing needs to know which of the two they are hearing. It changes
    /// only what goes out, never what you hear, so it says so.
    func onAirCompare() {
        guard board.onAirOn else {
            speaker.announce("On air sound is switched off. Preferences, On air sound turns it on")
            return
        }
        onAirBypassed.toggle()
        applyOnAir()
        updateStatusLine()
        speaker.announce(onAirBypassed ? "On air sound bypassed, in what goes out"
                                       : "On air sound back on")
        if onAirBypassed && speaker.level == C.speechAll && !OnAirSession.toldCompareEar {
            // Once a session, queued: where to listen for the difference. A
            // recording carries the on air sound, so a minute of one is a way
            // to hear it with no send set up at all.
            OnAirSession.toldCompareEar = true
            speaker.announceHelp("To hear the difference, record a minute with Command+R, "
                + "or send the show with Option+Shift+O and press Command+Shift+H",
                interrupt: false)
        }
    }

    // --------------------------------------------- the key, and a pad on it ---

    /// The bank 4 pad that holds Option+Shift+P, or nil. A pad's key is the
    /// user's, chosen before the command had one, and a sound that will not
    /// play is worse than a command with no key. A pad taken off the board
    /// holds nothing.
    func padHoldingCompare() -> Slot? {
        let mods = UInt(optionKey | shiftKey)
        for slot in board.bankSlots(C.bankMisc) where !slot.hidden {
            if slot.macKeyCode == Int(kVK_ANSI_P) && slot.macModifiers == mods { return slot }
        }
        return nil
    }

    /// What reaches the compare: the key, or its menu while a pad has the key.
    func onAirCompareKey() -> String {
        padHoldingCompare() == nil ? "Option+Shift+P" : "Quick compare, on the On air menu,"
    }

    /// The On air menu item's words. The state, and whose the key is while a
    /// pad has it: "Option+Shift+P plays Applause".
    func onAirMenuTitle() -> String {
        let state = !board.onAirOn ? "switched off in Preferences"
            : onAirBypassed ? "off for now" : "on"
        let words = "Quick compare, on air sound is \(state)"
        guard let holder = padHoldingCompare() else { return words }
        let key = "Option+Shift+P"
        if holder.isAssigned { return "\(words). \(key) plays \(holder.displayName)" }
        return "\(words). \(key) is kept by \(holder.bankShort) \(holder.number), which is empty"
    }

    /// The menu item, with its key, or without it while a pad holds the key:
    /// the menu would otherwise take the key from the pad whenever a text box
    /// has the focus, which is the one time the key monitor stands aside.
    func dressOnAirCompareItem(_ item: NSMenuItem?) {
        guard let item else { return }
        item.title = onAirMenuTitle()
        if padHoldingCompare() == nil, let (key, mods) = KeyMap.menuKey(.onAirCompare) {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = mods
        } else {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
        }
    }

    /// "On air sound is bypassed. Option+Shift+P puts it back", or "" when it
    /// is not. Said in the go live summary, in Command+Shift+B's answer, and
    /// for the status line, because a compare left on sends the show out
    /// unprocessed and nothing else anywhere says so.
    func onAirBypassWords() -> String {
        guard board.onAirOn && onAirBypassed else { return "" }
        return "On air sound is bypassed. \(onAirCompareKey()) puts it back"
    }

    /// The same, as a note for the go live summary. The key puts it back, so
    /// there is no page to send anybody to.
    func onAirPreflightNotes() -> [PreflightNote] {
        let words = onAirBypassWords()
        return words.isEmpty ? [] : [PreflightNote(.warn, words)]
    }

    // ------------------------------------------------- the loudness pass ---

    /// Measure every song and every pad with a file, in the background, when
    /// the board matches loudness. Again when the app becomes active and when
    /// matching is turned on.
    ///
    /// The stat and the decoding happen on a utility thread; every change to a
    /// pad or a track is made back on the main thread, where a keypress reads
    /// them, and only for the board it was measured on (`boardGeneration`,
    /// the same guard `measureTails` keeps). Numbers that still match the file
    /// are marked checked; numbers for a file that has changed are dropped at
    /// once, before the new measurement, so the sound plays as recorded rather
    /// than at a trim measured on something else.
    func measureLoudness() {
        guard board.matchLoudness else { return }
        let pass = loudnessPass
        if pass.busy && pass.generation == boardGeneration {
            pass.again = true
            return
        }
        // A pass still running for the board that left stops.
        pass.flag.set()
        let flag = StopFlag()
        pass.flag = flag
        pass.busy = true
        pass.again = false
        pass.generation = boardGeneration
        let generation = boardGeneration

        struct Job {
            let item: LoudnessItem
            let path: String
            let heldFor: String?
            let heldStamp: [Int64]?
            let verified: Bool
        }
        let items: [LoudnessItem] = board.playlist.tracks
            + board.slots.filter { $0.isAssigned }
        let jobs: [Job] = items.compactMap { item in
            guard let path = item.loudnessPath, !path.isEmpty else { return nil }
            return Job(item: item, path: path, heldFor: item.loudnessFor,
                       heldStamp: item.loudnessStamp, verified: item.loudnessVerified)
        }
        final class Count { var applied = 0 }
        let count = Count()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            func onMain(_ body: @escaping (MainWindow) -> Void) {
                DispatchQueue.main.async {
                    guard let self, generation == self.boardGeneration else { return }
                    body(self)
                }
            }
            for job in jobs {
                if flag.isSet { break }
                // A folder or a file that is not there has no stamp, and its
                // numbers are left exactly as they are.
                guard let stamp = Loudness.fileStamp(job.path) else { continue }
                if job.heldFor == job.path && job.heldStamp == stamp {
                    if !job.verified {
                        onMain { _ in
                            let item = job.item
                            if item.loudnessPath == job.path && item.loudnessFor == job.path
                                && item.loudnessStamp == stamp {
                                item.loudnessVerified = true
                            }
                        }
                    }
                    continue
                }
                if job.heldFor != nil {
                    onMain { _ in
                        if job.item.loudnessFor == job.heldFor { Loudness.forget(job.item) }
                    }
                }
                let (level, peak) = Loudness.measure(path: job.path, stop: { flag.isSet })
                // A measurement that was stopped is not kept.
                if flag.isSet { break }
                onMain { _ in
                    guard job.item.loudnessPath == job.path else { return }
                    Loudness.take(job.item, path: job.path, level: level, peak: peak,
                                  stamp: stamp)
                    count.applied += 1
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.loudnessPass.flag === flag { self.loudnessPass.busy = false }
                guard generation == self.boardGeneration else { return }
                if count.applied > 0 && !(self.keeper.unstarted && !self.board.dirty) {
                    self.touch()
                }
                if self.loudnessPass.again && self.loudnessPass.flag === flag {
                    self.loudnessPass.again = false
                    self.measureLoudness()
                }
            }
        }
    }
}

// ------------------------------------------------------- what is new, once ---

extension MainWindow {

    /// The sentence the first start of this version says, once a machine.
    static let whatsNewSentence = "New in this version: On air sound, which evens out "
        + "the music your listeners get, is not switched on for this board yet. "
        + "Put the microphone on the air is now Send my microphone, on the "
        + "Microphone page"

    /// The first start of this version on a Mac says what moved. Windows'
    /// `_tell_whats_new_once`, word for word but for the old box's Mac name.
    ///
    /// Two things somebody updating would otherwise find out in the middle of
    /// a show: their board has On air sound off until they turn it on, and
    /// the box they knew as Put the microphone on the air has a new name on
    /// another page. Queued behind the startup line.
    ///
    /// Only when it is TRUE, which is an update: never over the demo, and
    /// never on a board that already has On air sound on, which one made by
    /// this version does. **Written down first, and not said if that fails**,
    /// so a settings folder that cannot be written is not told it at every
    /// start. Returns what it said, for the self test.
    @discardableResult
    func tellWhatsNewOnce(configDir: String = Board.configDir()) -> String? {
        guard let said = MainWindow.whatsNewOnce(configDir: configDir, demo: loadedDemo,
                                                 onAirOn: board.onAirOn) else { return nil }
        speaker.announce(said, interrupt: false)
        return said
    }

    /// The decision, apart from the window so the self test can drive it on
    /// a scratch settings folder.
    static func whatsNewOnce(configDir: String, demo: Bool, onAirOn: Bool) -> String? {
        var state = MachineState.load(configDir: configDir)
        if state.data["told_onair_and_mic_moved"] as? Bool == true { return nil }
        state.set("told_onair_and_mic_moved", true)
        guard state.save(configDir: configDir) else { return nil }
        if demo || onAirOn { return nil }
        return whatsNewSentence
    }
}
