// What the app says about itself, and which keys are whose: Windows 4.0.1's
// words with the Mac's keys.
//
// Each sentence here has ONE source, the way Windows learned to keep it: why
// the microphone is kept out is `micOffAirReason` and nothing else, so what
// Command M says, what the status line shows and what the go live window warns
// about can never disagree with each other or with what goes out.

import AppKit
import Carbon.HIToolbox

/// What a pad command does, so the running order can answer the ones that
/// mean something there (Windows' `_focused_action`).
enum PadAction {
    case assign, folder, rename, level, hotkey, loop, clear, remove, properties
    /// Anything that is only ever about a pad.
    case other
}

extension MainWindow {

    // ------------------------------------------------------- the microphone ---

    /// Windows' reason for a solo, kept as a name so the warning that follows
    /// it can name the key that drops it.
    static let soloedReason = "a source is soloed"

    /// Why the microphone is kept out of what goes out, or "" when it is not.
    ///
    /// The ONE answer (Windows' `_mic_off_air_reason`). Command M, the status
    /// line, the go live window and the warnings all read it. Whether anything
    /// wants the air at all is the caller's half of the question.
    ///
    /// Two reasons rather than Windows' three: Source control on a Mac cannot
    /// mute the microphone, so "you are muted in Source control" never applies.
    /// A solo on another source does keep it out (`SourceGroup.audible`).
    var micOffAirReason: String {
        MainWindow.micOffAirReason(sendMic: board.stream.sendMic, soloed: sourceGroup.soloed)
    }

    static func micOffAirReason(sendMic: Bool, soloed: String?) -> String {
        if !sendMic { return "Send my microphone is off" }
        if let soloed, soloed != micDuckKey { return soloedReason }
        return ""
    }

    /// What Command M and Option Shift M say when the microphone opens
    /// (Windows' `_mic_on_line`). "Mic on", then only what is news: the device
    /// the first time, when it is not the one named last, or when the chosen
    /// one is missing. "Music ducked" only while ducking is on. While a
    /// stream, a recording or the send is running and the microphone does not
    /// reach it, that comes FIRST, with the reason, and the device waits for
    /// the next time. `named` is what to remember as named.
    static func micOnLine(name: String, lastNamed: String?, missing: String?,
                          keptOut: String, ducking: Bool) -> (line: String, named: String?) {
        var parts: [String]
        var named = lastNamed
        if !keptOut.isEmpty {
            parts = ["Mic on, but nobody else hears it: " + keptOut]
        } else {
            parts = [missing != nil || name != lastNamed ? "Mic on, \(name)" : "Mic on"]
            named = name
        }
        if ducking { parts.append("Music ducked") }
        var line = parts.joined(separator: ". ")
        if let missing { line += MicDiag.fellBack(missing) }
        return (line, named)
    }

    // ------------------------------------------------------------- the air ---

    /// The station or the platform by name, for "On air" (Windows'
    /// `_on_air_name`). No address: that is the setting, and the name is what
    /// its owner calls it. The two names are never borrowed one for the other.
    func onAirName(video: Bool) -> String {
        MainWindow.onAirName(video: video, stationName: board.stream.name,
                             channel: board.videoName,
                             platform: StreamServers.serverLabel(board.videoServer))
    }

    static func onAirName(video: Bool, stationName: String, channel: String,
                          platform: String) -> String {
        if video {
            let channel = channel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !channel.isEmpty && !platform.isEmpty { return "\(channel), on \(platform)" }
            if !channel.isEmpty { return channel }
            return platform.isEmpty ? "your video platform" : platform
        }
        let name = stationName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "your radio station" : name
    }

    // ------------------------------------------------------ the status line ---

    /// Everything the state half of the status line is made from.
    struct StatusFacts {
        var micOpen = false
        /// Open, going anywhere, and kept out all the same.
        var micKeptOut = false
        var radio: StreamState = .off
        var video: StreamState = .off
        var liveTo = C.liveToAudio
        var recording = false
        var recordingPaused = false
        var picture = false
        var picturePaused = false
        var sending = false
        var sendLosing = false
        var bypassed = false
    }

    /// The state, first, each with the key that changes it (Windows'
    /// `_update_status`): whether you are heard, on air, recording or sending.
    /// It came last, after three volumes, so on screen it was cut off and a
    /// screen reader read it last; it is what the line is read for.
    static func stateParts(_ f: StatusFacts) -> [String] {
        var parts = [f.micKeptOut ? "Mic ON, not going out (Command+M)"
                     : f.micOpen ? "Mic ON (Command+M)" : "Mic off (Command+M)"]
        parts.append(airStatusKeyed(radio: f.radio, video: f.video, liveTo: f.liveTo))
        if f.recording {
            parts.append(f.recordingPaused ? "RECORDING PAUSED (Option+Shift+R)"
                                           : "RECORDING (Command+R)")
        }
        if f.picture {
            // A picture recording paused on its own says so with the key that
            // carries on; with a sound recording, the line above already has.
            parts.append(f.picturePaused && !f.recording
                ? "RECORDING PICTURE PAUSED (Option+Shift+R)"
                : "RECORDING PICTURE (Command+Shift+R)")
        }
        if f.sending {
            parts.append(f.sendLosing ? "SENDING, losing audio (Option+Shift+O)"
                                      : "SENDING (Option+Shift+O)")
        }
        if f.bypassed { parts.append("ON AIR SOUND BYPASSED (Option+Shift+P)") }
        return parts
    }

    /// `airStatus` with the key for where the show goes in brackets: off air,
    /// the key for the destination Streaming location points at; live, the
    /// key for each one that is on.
    static func airStatusKeyed(radio: StreamState, video: StreamState, liveTo: String) -> String {
        let words = airStatus(radio: radio, video: video)
        switch (radio == .off, video == .off) {
        case (true, true): return "\(words) (\(OnAir.keyWritten(liveTo)))"
        case (false, true): return "\(words) (\(OnAir.keyWritten(C.liveToAudio)))"
        case (true, false): return "\(words) (\(OnAir.keyWritten(C.liveToVideo)))"
        case (false, false):
            return "\(words) (\(OnAir.keyWritten(C.liveToAudio)), "
                 + "\(OnAir.keyWritten(C.liveToVideo)))"
        }
    }

    /// The facts as they are now.
    func statusFacts() -> StatusFacts {
        var f = StatusFacts()
        f.micOpen = mic?.isOpen == true
        f.micKeptOut = f.micOpen && goingAnywhere && !micOffAirReason.isEmpty
        f.radio = streamer.state
        f.video = videoStreamer.state
        f.liveTo = board.liveTo
        f.recording = recorder.isRecording
        f.recordingPaused = recorder.isPaused
        f.picture = videoRecorder.isRecording
        f.picturePaused = videoRecorder.isPaused
        if let send, send.isRunning {
            f.sending = true
            f.sendLosing = !send.keepingUp().0
        }
        // Only while the on air sound is switched on, or there is nothing
        // bypassed to warn about (Windows' `_onair_bypass_words`).
        f.bypassed = board.onAirOn && onAirBypassed
        return f
    }

    // ------------------------------------------------------------ the views ---

    /// Does focus sit inside this view (Windows' `_view_focused`).
    func viewHasFocus(_ view: View) -> Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: view == .board ? bankTabs : playlistView)
    }

    /// The running order's answer to a pad command, when the running order is
    /// what is in front of you. True when it answered.
    ///
    /// Delete means remove this track there and clear this pad on the board:
    /// one key, the thing in front of you. Properties is the track's own
    /// crossfade. The rest say they are for the soundboard and how to get back
    /// to it. Nothing at all while somebody is typing, except that a Delete
    /// reaching here from the menu deletes forward in the box, which is what
    /// the key is for there.
    func playlistAnswers(_ action: PadAction) -> Bool {
        if let typing = window?.firstResponder as? NSTextView {
            if action == .clear { typing.deleteForward(nil) }
            return action != .other
        }
        guard action != .other, currentView == .playlist, viewHasFocus(.playlist) else {
            return false
        }
        switch action {
        case .clear:
            playlistRemove(playlistView.selectedRow)
        case .properties:
            let row = playlistView.selectedRow
            if board.playlist.tracks.indices.contains(row) {
                playlistTrackCrossfade(row)
            } else {
                speaker.announce(board.playlist.isEmpty
                    ? "There is nothing in the running order yet" : "Move to a track first")
            }
        default:
            speaker.announce("That one is for the soundboard. "
                             + "Option Command Shift S goes back to it")
        }
        return true
    }

    // -------------------------------------------- keys a bank 4 pad may keep ---

    /// Keys of ours that bank 4 could already be given before the command had
    /// one, and that a pad on an older board may still hold (Windows'
    /// `_KEYS_PADS_KEEP`). The pad keeps it: its key is the user's, and a sound
    /// that will not play is worse than a command with no key. The command is
    /// then on its menu only, and its label and the startup line say so.
    static let keysPadsKeep: [(command: Command, what: String, menu: String)] = [
        (.onAirCompare, "the quick compare of the on air sound", "On air"),
        (.playlistAdd, "Add songs to the end", "Playlist"),
    ]

    /// The command's key as Carbon has it on a pad, or nil.
    static func carbonKey(_ command: Command) -> (code: UInt32, mods: UInt32)? {
        guard let (key, flags) = KeyMap.menuKey(command),
              let code = HotkeyCombination.namedKeys.first(where: {
                  $0.0.lowercased() == key.lowercased() })?.1 else { return nil }
        var mods: UInt32 = 0
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        return (code, mods)
    }

    /// The bank 4 pad that has this command's key, or nil. Whether or not it
    /// holds a sound: an emptied pad keeps its key. Not one taken off the
    /// board, whose key does nothing, so the command has it back.
    func padHolding(_ command: Command) -> Slot? {
        MainWindow.padHolding(command, in: board.bankSlots(C.bankMisc))
    }

    static func padHolding(_ command: Command, in slots: [Slot]) -> Slot? {
        guard let (code, mods) = carbonKey(command) else { return nil }
        return slots.first {
            !$0.hidden && $0.macKeyCode.map(UInt32.init) == code
                && $0.macModifiers.map(UInt32.init) == mods
        }
    }

    /// Whose a key is: "Option+Shift+A plays Applause". An emptied pad is
    /// named by its bank and number, because "plays Empty" says nothing.
    static func keyKeptBy(_ holder: Slot, key: String) -> String {
        holder.isAssigned ? "\(key) plays \(holder.displayName)"
                          : "\(key) is kept by \(holder.bankShort) \(holder.number), which is empty"
    }

    /// A menu title, and whether the item carries its key. With a pad holding
    /// the key the title says whose it is and the item carries none, or the
    /// menu would show a key that plays a sound.
    func keyedTitle(_ words: String, _ command: Command) -> (String, Bool) {
        MainWindow.keyedTitle(words, command, slots: board.bankSlots(C.bankMisc))
    }

    static func keyedTitle(_ words: String, _ command: Command,
                           slots: [Slot]) -> (String, Bool) {
        guard let holder = padHolding(command, in: slots),
              let (key, mods) = KeyMap.menuKey(command) else { return (words, true) }
        let written = KeyMap.spell(key: key, mods: mods)
        return (words + (words.hasSuffix(".") ? " " : ". ")
                + MainWindow.keyKeptBy(holder, key: written), false)
    }

    /// For the startup line, once each: which of our keys is a sound here.
    func padKeyNotes() -> [String] {
        MainWindow.padKeyNotes(slots: board.bankSlots(C.bankMisc))
    }

    static func padKeyNotes(slots: [Slot]) -> [String] {
        var notes: [String] = []
        for kept in keysPadsKeep {
            guard let holder = padHolding(kept.command, in: slots),
                  let (key, mods) = KeyMap.menuKey(kept.command) else { continue }
            let written = KeyMap.spell(key: key, mods: mods)
            if holder.isAssigned {
                notes.append("\(written) plays \(holder.displayName) on this board, so "
                             + "\(kept.what) has no key. It is on the \(kept.menu) menu")
            } else {
                notes.append("\(MainWindow.keyKeptBy(holder, key: written)), so \(kept.what) "
                             + "has no key. Clear that pad's hotkey to free it")
            }
        }
        return notes
    }

    // ------------------------------------------------------- global hotkeys ---

    /// This board's global hotkeys that are never registered, one sentence
    /// per reason (Windows' `_unsafe_hotkey_notes`). Said at startup, on the
    /// Loaded line and by Command G, the moments they would otherwise have
    /// been registered.
    func unsafeHotkeyNotes() -> [String] {
        var list: [(HotkeyCombination, Slot)] = []
        for slot in board.slots {
            guard let text = slot.globalHotkey, !text.isEmpty,
                  let combination = HotkeyCombination.parse(text) else { continue }
            list.append((combination, slot))
        }
        return GlobalRefusal.notes(list)
    }

    // ---------------------------------------------- a bank 4 pad's own key ---

    /// Every key this window answers, by `KeyMap.identity`, with the words
    /// that follow the key's name ("is Save board, on the File menu").
    ///
    /// From the REAL menu bar, so the Edit menu and Command Q, H and comma
    /// are covered, which `KeyMap.modifiedKeys` misses; then the aliases, the
    /// digit map and the keys the views answer themselves. Windows builds the
    /// same thing from its menu bar and its accelerator table
    /// (`_app_key_uses`). A pad given one of these would take it from the app
    /// without a word, because the window fires a pad before the menu.
    func appKeyUses() -> [String: String] {
        MainWindow.appKeyUses(bar: NSApp.mainMenu, board: board)
    }

    static func appKeyUses(bar: NSMenu?, board: Board) -> [String: String] {
        var uses: [String: String] = [:]
        var named: [Command: String] = [:]
        func walk(_ menu: NSMenu, _ title: String) {
            for item in menu.items where !item.isSeparatorItem {
                if let sub = item.submenu { walk(sub, title); continue }
                var words = item.title
                while words.hasSuffix(".") || words.hasSuffix(" ") { words.removeLast() }
                let said = "is \(words), on the \(title) menu"
                if let raw = item.representedObject as? String, let command = Command(rawValue: raw) {
                    named[command] = said
                }
                guard !item.keyEquivalent.isEmpty else { continue }
                let id = KeyMap.identity(key: item.keyEquivalent,
                                         mods: item.keyEquivalentModifierMask
                                            .intersection([.command, .option, .control, .shift]))
                if uses[id] == nil { uses[id] = said }
            }
        }
        for top in bar?.items ?? [] {
            guard let sub = top.submenu else { continue }
            walk(sub, sub.title.isEmpty ? C.appName : sub.title)
        }
        // Every alias goes where its command's menu item goes.
        for (command, list) in KeyMap.bindings {
            for b in list {
                let id = KeyMap.identity(key: b.key, mods: b.mods)
                if uses[id] == nil { uses[id] = named[command] ?? "is one of Drop Deck's own keys" }
            }
        }
        for (letter, command) in KeyMap.windowsAliases {
            let id = KeyMap.identity(key: letter, mods: [.control])
            if uses[id] == nil { uses[id] = named[command] ?? "is one of Drop Deck's own keys" }
        }
        // The digit map, with the literal Windows banks it still accepts.
        let digitMods: [NSEvent.ModifierFlags] = [
            [.shift], KeyMap.bank2Mods, KeyMap.bank2Mods.union(.shift),
            KeyMap.bank3Mods, KeyMap.bank3Mods.union(.shift),
            [.control], [.control, .shift], [.option, .control], [.option, .control, .shift],
        ]
        for mods in digitMods {
            for d in C.digits {
                let digit = String(d)
                guard let index = KeyMap.slotFor(characters: digit, mods: mods),
                      board.slots.indices.contains(index) else { continue }
                let id = KeyMap.identity(key: digit, mods: mods)
                let slot = board.slots[index]
                if uses[id] == nil { uses[id] = "plays \(slot.bankShort) \(slot.number)" }
            }
        }
        // The keys the running order and AppKit answer before any menu.
        let arrows: [(Int, String)] = [
            (NSUpArrowFunctionKey, "moves a track up the running order"),
            (NSDownArrowFunctionKey, "moves a track down the running order"),
            (NSHomeFunctionKey, "sends a track to the top of the running order"),
            (NSEndFunctionKey, "sends a track to the end of the running order"),
        ]
        for (key, words) in arrows {
            let id = KeyMap.identity(key: String(UnicodeScalar(key)!), mods: [.option])
            if uses[id] == nil { uses[id] = words }
        }
        let views: [(String, NSEvent.ModifierFlags, String)] = [
            ("a", [.shift], "ticks every track in the running order"),
            ("u", [.shift], "unticks every track in the running order"),
            ("\r", [.shift], "segues into a track in the running order"),
            ("\t", [.shift], "moves back between controls"),
        ]
        for (key, mods, words) in views {
            let id = KeyMap.identity(key: key, mods: mods)
            if uses[id] == nil { uses[id] = words }
        }
        return uses
    }

    /// Why a bank 4 pad may not have this key, as the whole sentence the
    /// hotkey window says, or nil. The pad's own current key is never
    /// refused: re-choosing it changes nothing.
    func padKeyRefusal(_ combination: HotkeyCombination, for slot: Slot) -> String? {
        MainWindow.padKeyRefusal(combination, for: slot, board: board, uses: { self.appKeyUses() })
    }

    static func padKeyRefusal(_ combination: HotkeyCombination, for slot: Slot, board: Board,
                              uses: () -> [String: String]) -> String? {
        if let current = slot.customHotkey, current == combination.label { return nil }
        let pick = "Pick another combination, or press Escape to leave this one alone."
        // Another pad on the board has it already.
        for other in board.bankSlots(C.bankMisc) where other !== slot && !other.hidden {
            if other.macKeyCode.map(UInt32.init) == combination.keyCode
                && other.macModifiers.map(UInt32.init) == combination.modifiers {
                return "\(combination.spoken) is already the hotkey for "
                     + "\(other.isAssigned ? other.displayName : "\(other.bankShort) \(other.number)"). "
                     + pick
            }
        }
        guard let (key, mods) = HotkeyClash.mapKey(combination) else { return nil }
        let id = KeyMap.identity(key: key, mods: mods)
        guard let words = uses()[id] else { return nil }
        return "\(combination.spoken) \(words). \(pick)"
    }
}
