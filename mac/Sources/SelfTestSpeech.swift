// The checks for what the app says, its keys, its menus and the status line,
// brought level with Windows 4.0.1. Each decision is a pure function so it is
// held to its sentence with no window, no sound card and nothing live.

import AppKit
import Carbon.HIToolbox

extension SelfTest {

    func runSpeechChecks() {
        testMicReason()
        testStatusLineState()
        testMicInTheGoLiveWindow()
        testOnAirNames()
        testRemovingAboveTheTrackOnAir()
        testGlobalHotkeyRefusals()
        testPadsKeepTheirKeys()
        testPadKeysAreNotTheAppsKeys()
        testSpeechWords()
        testWhatsNewOnce()
        testSharedGlobalHotkey()
    }

    /// One global hotkey on two pads is the board's own doing, never blamed
    /// on another program (Windows 4.0.0). Registers F15 with every modifier
    /// for a moment and lets go at once.
    private func testSharedGlobalHotkey() {
        out.append("")
        out.append("One global hotkey on two pads (4.0.0)")
        let board = Board()
        let text = "Command+Option+Shift+F15"
        board.slots[60].globalHotkey = text
        board.slots[61].globalHotkey = text
        let keys = GlobalHotkeys()
        _ = keys.register(board)
        defer { keys.unregisterAll() }
        check("the second pad is noted as sharing, not refused",
              keys.shared.count == 1 && keys.shared.first?.first == 60
              && keys.shared.first?.other == 61, "\(keys.shared)")
        check("and is not blamed on another program",
              !keys.refused.contains(HotkeyCombination.parse(text)?.label ?? "?"), "\(keys.refused)")
        let said = MainWindow.sharedHotkeySentence(HotkeyCombination.parse(text)?.label ?? text,
                                                   first: board.slots[60], other: board.slots[61])
        check("said in Windows' words, naming both pads",
              said.contains("is the global hotkey for two pads on this board")
              && said.hasSuffix("so only \(board.slots[60].bankShort) \(board.slots[60].number) has it"),
              said)
    }

    /// The first start of 4.0.1 says what moved, once a Mac, only when true.
    private func testWhatsNewOnce() {
        out.append("")
        out.append("What is new, said once a Mac (4.0.1)")
        let folder = NSTemporaryDirectory() + "dropdeck-selftest/whatsnew-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let first = MainWindow.whatsNewOnce(configDir: folder, demo: false, onAirOn: false)
        check("an updated board with On air sound off is told", first == MainWindow.whatsNewSentence)
        check("and only once", MainWindow.whatsNewOnce(configDir: folder, demo: false,
                                                       onAirOn: false) == nil)
        let kept = MachineState.load(configDir: folder)
        check("written down in this computer.json",
              kept.data["told_onair_and_mic_moved"] as? Bool == true)
        let other = folder + "-b"
        try? FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: other) }
        check("never over the demo",
              MainWindow.whatsNewOnce(configDir: other, demo: true, onAirOn: false) == nil)
        check("and the demo used it up, so it is not said later either",
              MainWindow.whatsNewOnce(configDir: other, demo: false, onAirOn: false) == nil)
        let third = folder + "-c"
        try? FileManager.default.createDirectory(atPath: third, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: third) }
        check("never on a board that already has On air sound on",
              MainWindow.whatsNewOnce(configDir: third, demo: false, onAirOn: true) == nil)
        check("in Windows' words with the Mac's old name for the box",
              MainWindow.whatsNewSentence.contains("Put the microphone on the air is now Send my microphone"))
    }

    // ------------------------------------------------------- the microphone ---

    private func testMicReason() {
        out.append("")
        out.append("One reason the microphone is kept out, and Mic on says it first (4.0.1)")

        check("Send my microphone off is the reason",
              MainWindow.micOffAirReason(sendMic: false, soloed: "guest")
              == "Send my microphone is off")
        check("another source soloed keeps it out",
              MainWindow.micOffAirReason(sendMic: true, soloed: "guest") == "a source is soloed")
        check("the microphone soloed itself does not",
              MainWindow.micOffAirReason(sendMic: true, soloed: micDuckKey).isEmpty
              && MainWindow.micOffAirReason(sendMic: true, soloed: nil).isEmpty)

        let first = MainWindow.micOnLine(name: "Shure", lastNamed: nil, missing: nil,
                                         keptOut: "", ducking: false)
        check("the first Mic on names the microphone",
              first.line == "Mic on, Shure" && first.named == "Shure", first.line)
        let again = MainWindow.micOnLine(name: "Shure", lastNamed: "Shure", missing: nil,
                                         keptOut: "", ducking: false)
        check("and the same one again is just Mic on", again.line == "Mic on", again.line)
        let other = MainWindow.micOnLine(name: "MacBook", lastNamed: "Shure", missing: nil,
                                         keptOut: "", ducking: true)
        check("another one is named, and Music ducked only while ducking is on",
              other.line == "Mic on, MacBook. Music ducked", other.line)
        let kept = MainWindow.micOnLine(name: "MacBook", lastNamed: "Shure", missing: nil,
                                        keptOut: "Send my microphone is off", ducking: false)
        check("kept out, that comes first with the reason, and the device waits",
              kept.line == "Mic on, but nobody else hears it: Send my microphone is off"
              && kept.named == "Shure", kept.line)
        check("the warning on a recording names the solo key for a solo",
              MainWindow.micOffAirNote(reason: "a source is soloed", streaming: false,
                                       recording: true)
              == "Your microphone is NOT going to the recording: a source is soloed. "
                 + "Option Command S drops the solo")
        check("and Check my audio sources says why too",
              SourceHealth.report([], micOnAir: true, micOpen: true,
                                  micKeptOut: "a source is soloed")
                  .contains("it is NOT going out: a source is soloed."))
    }

    // ------------------------------------------------------ the status line ---

    private func testStatusLineState() {
        out.append("")
        out.append("The status line says the state first, each with its key (4.0.1)")

        var f = MainWindow.StatusFacts()
        check("off air, the mic and the air come first with their keys",
              MainWindow.stateParts(f) == ["Mic off (Command+M)", "Off air (Option+Shift+B)"],
              MainWindow.stateParts(f).joined(separator: " | "))
        f.liveTo = C.liveToVideo
        check("off air pointed at video names Command+B",
              MainWindow.stateParts(f)[1] == "Off air (Command+B)")
        f.micOpen = true
        check("an open mic is Mic ON", MainWindow.stateParts(f)[0] == "Mic ON (Command+M)")
        f.micKeptOut = true
        check("and kept out, not going out",
              MainWindow.stateParts(f)[0] == "Mic ON, not going out (Command+M)")
        check("radio live", MainWindow.airStatusKeyed(radio: .live, video: .off,
                                                     liveTo: C.liveToVideo)
              == "ON AIR (Option+Shift+B)")
        check("video live", MainWindow.airStatusKeyed(radio: .off, video: .live,
                                                     liveTo: C.liveToAudio)
              == "VIDEO ON AIR (Command+B)")
        check("both live, the radio's words then each key",
              MainWindow.airStatusKeyed(radio: .live, video: .live, liveTo: C.liveToAudio)
              == "ON AIR, RADIO AND VIDEO (Option+Shift+B, Command+B)")
        f = MainWindow.StatusFacts()
        f.recording = true
        f.recordingPaused = true
        f.picture = true
        f.sending = true
        f.sendLosing = true
        f.bypassed = true
        check("recording, picture, sending and the bypass, in Windows' order",
              Array(MainWindow.stateParts(f).dropFirst(2))
              == ["RECORDING PAUSED (Option+Shift+R)", "RECORDING PICTURE (Command+Shift+R)",
                  "SENDING, losing audio (Option+Shift+O)",
                  "ON AIR SOUND BYPASSED (Option+Shift+P)"],
              MainWindow.stateParts(f).joined(separator: " | "))
    }

    // -------------------------------------------------- the go live window ---

    private func testMicInTheGoLiveWindow() {
        out.append("")
        out.append("The go live window says why the mic is not going out, and where to fix it")

        var settings = PreflightSettings()
        settings.host = "radio.example.com"
        settings.password = "secret"
        var board = PreflightBoard()
        board.streamMic = false
        let off = Preflighter.check(settings: settings, board: board)
        check("Send my microphone off goes to the Microphone page",
              off.warnings.contains { $0.text == "Microphone: NOT going out, Send my microphone "
                                        + "is off" && $0.fix == C.fixMic })
        board.streamMic = true
        let solo = Preflighter.check(settings: settings, board: board,
                                     micKeptOff: "a source is soloed")
        check("a solo goes to Source control",
              solo.lines.contains { $0.label == "Microphone"
                  && $0.value == "NOT going out, a source is soloed" }
              && solo.warnings.contains { $0.fix == C.fixSourceControl })
        let fine = Preflighter.check(settings: settings, board: board, micOpen: true)
        check("and going out it says so",
              fine.lines.contains { $0.label == "Microphone" && $0.value == "on the air" })

        var video = PreflightBoard()
        video.liveTo = C.liveToVideo
        video.hasRadio = true
        let nowhere = Preflighter.check(settings: PreflightSettings(), board: video)
        check("Command B with no platform and a radio station names the radio key",
              nowhere.stops.first?.text == "There is no video platform set up yet. "
                  + "For your radio station, press Option+Shift+B",
              nowhere.stops.first?.text ?? "")
        video.hasRadio = false
        check("and not when there is no radio station",
              Preflighter.check(settings: PreflightSettings(), board: video).stops.first?.text
              == "There is no video platform set up yet")
    }

    // ------------------------------------------------------------- the air ---

    private func testOnAirNames() {
        out.append("")
        out.append("On air names the station or the platform, never the other (4.0.1)")

        check("the radio station by name",
              MainWindow.onAirName(video: false, stationName: "Blindside Radio",
                                   channel: "Tony", platform: "YouTube Live")
              == "Blindside Radio")
        check("or your radio station",
              MainWindow.onAirName(video: false, stationName: " ", channel: "",
                                   platform: "") == "your radio station")
        check("a channel on a platform",
              MainWindow.onAirName(video: true, stationName: "Blindside Radio",
                                   channel: "Tony's Tunes", platform: "YouTube Live")
              == "Tony's Tunes, on YouTube Live")
        check("the platform alone, never the radio station's name",
              MainWindow.onAirName(video: true, stationName: "Blindside Radio",
                                   channel: "", platform: "YouTube Live") == "YouTube Live")
        check("or your video platform",
              MainWindow.onAirName(video: true, stationName: "", channel: "",
                                   platform: "") == "your video platform")
    }

    // ------------------------------------------------------- the playlist ---

    private func testRemovingAboveTheTrackOnAir() {
        out.append("")
        out.append("Removing a track above the one on air keeps the player on it (4.0.1)")

        let tone = NSTemporaryDirectory() + "dropdeck-selftest/deck-one.wav"
        guard FileManager.default.fileExists(atPath: tone) else {
            check("the handover check left a tone to play", false, tone)
            return
        }
        let group = MixerGroup(mainDeviceUID: nil, bankDevices: [:])
        let list = Playlist()
        for _ in 0..<4 {
            let t = Track(filepath: tone)
            t.duration = 4.0
            t.tailSilence = 0.0
            list.tracks.append(t)
        }
        let player = PlaylistPlayer(playlist: list, group: group)
        guard player.play(from: 2) else {
            check("the player starts", false, player.lastError ?? "")
            return
        }
        let onAir = list.tracks[2]
        list.tracks.remove(at: 0)
        player.removed(at: 0)
        check("a row above moves the index up with it",
              player.index == 1 && player.currentTrack === onAir, "\(player.index)")
        list.tracks.remove(at: 2)
        player.removed(at: 2)
        check("a row below leaves it alone",
              player.index == 1 && player.currentTrack === onAir, "\(player.index)")
        // A move round the track on air, which Windows adjusts by hand in
        // each move path: the Mac finds the same track again.
        for _ in 0..<2 { list.tracks.append(Track(filepath: tone)) }
        // Now [b, ON AIR, x, y]: y goes to the top.
        let moving = list.tracks.remove(at: list.tracks.count - 1)
        list.tracks.insert(moving, at: 0)
        player.resync()
        check("a track moved above the one on air moves the index down with it",
              player.index == 2 && player.currentTrack === onAir, "\(player.index)")
        let first = list.tracks.remove(at: 0)
        list.tracks.append(first)
        player.resync()
        check("and moved away below it, back up",
              player.index == 1 && player.currentTrack === onAir, "\(player.index)")
        let drop = Track(filepath: tone)
        list.tracks.insert(drop, at: 0)
        player.rowsInserted(at: 0, count: 1)
        check("a row put in above it is counted once, not twice",
              player.index == 2 && player.currentTrack === onAir, "\(player.index)")
        player.stop(fadeOut: 0, quiet: true)
        check("a Delete on the track on air waits ten seconds for the second",
              C.deleteOnAirWindowSeconds == 10)
    }

    // ------------------------------------------------------- global hotkeys ---

    private func testGlobalHotkeyRefusals() {
        out.append("")
        out.append("A global hotkey every program needs is never registered (4.0.1)")

        func why(_ text: String) -> String {
            HotkeyCombination.parse(text).map { GlobalRefusal.whyNot($0) } ?? "unparsed"
        }
        check("Command C is copy", why("Cmd+C") == "is copy in nearly every program")
        check("Command Shift Z is redo", why("Cmd+Shift+Z") == "is redo in nearly every program")
        check("Command Space is Spotlight", why("Cmd+Space") == "opens Spotlight")
        check("Command Shift 4 is a screenshot", why("Cmd+Shift+4") == "takes a screenshot")
        check("Command F5 is VoiceOver itself", why("Cmd+F5") == "turns VoiceOver on and off")
        check("Control Option anything is VoiceOver's",
              why("Ctrl+Opt+F9") == GlobalRefusal.voiceOver)
        check("Shift and a letter types", why("Shift+A") == GlobalRefusal.types)
        check("Option and a digit types too", why("Opt+1") == GlobalRefusal.optionTypes)
        check("Option Left edits text", why("Opt+Left") == "moves or selects in nearly every program")
        check("a function key with Command and Shift is fine", why("Cmd+Shift+F9").isEmpty)
        check("and Command Option and a letter that is nobody's", why("Opt+Cmd+J").isEmpty)
        check("the refusal says the safest choice",
              HotkeyCombination.parse("Cmd+C").flatMap { GlobalRefusal.refusal($0) }
              == "Command C cannot be a global hotkey, because it is copy in nearly every "
                 + "program. A function key with Command and Shift is the safest choice.")

        let board = Board()
        let misc = board.bankSlots(C.bankMisc)
        let list = (0..<3).map { (HotkeyCombination.parse("Ctrl+Opt+\($0 + 1)")!, misc[$0]) }
            + [(HotkeyCombination.parse("Cmd+V")!, misc[5])]
        let notes = GlobalRefusal.notes(list)
        let bank = misc[0].bankShort
        check("one sentence per reason, the keys and pads run together",
              notes == ["Control Option 1, 2 and 3, on \(bank) 1 to 3, are not used: each is "
                        + "VoiceOver's own key, so VoiceOver takes it first. Sounds, Assign a "
                        + "global hotkey changes it",
                        "Command V on \(bank) 6 is not used: it is paste in nearly every "
                        + "program. Sounds, Assign a global hotkey changes it"],
              notes.joined(separator: " | "))
        check("pads across banks get the comma before the last bank",
              GlobalRefusal.padsWords([("SFX", 1), ("SFX", 5), ("Misc", 2)])
              == "SFX 1 and 5, and Misc 2")
    }

    // ---------------------------------------- keys a bank 4 pad keeps ---

    private func testPadsKeepTheirKeys() {
        out.append("")
        out.append("Add songs to the end is Option Shift A, unless a pad had it first (4.0.1)")

        let key = KeyMap.menuKey(.playlistAdd)
        check("Option Shift A adds songs",
              key?.0 == "a" && key?.1 == [.option, .shift])
        var on = 0
        let wanted = KeyMap.identity(key: "a", mods: [.option, .shift])
        for (_, list) in KeyMap.bindings {
            on += list.filter { KeyMap.identity(key: $0.key, mods: $0.mods) == wanted }.count
        }
        check("and nothing else is on it", on == 1, "\(on)")

        let board = Board()
        let misc = board.bankSlots(C.bankMisc)
        check("no pad holding it, the menu carries the key",
              MainWindow.keyedTitle("Add songs to the end...", .playlistAdd, slots: misc)
              == ("Add songs to the end...", true))
        let pad = misc[2]
        pad.macKeyCode = kVK_ANSI_A
        pad.macModifiers = UInt(optionKey | shiftKey)
        pad.filepath = "/nowhere/applause.wav"
        pad.name = "Applause"
        let held = MainWindow.keyedTitle("Add songs to the end...", .playlistAdd, slots: misc)
        check("a pad holding it, the label says whose and the item has no key",
              held == ("Add songs to the end... Option+Shift+A plays Applause", false), held.0)
        check("and the startup line says so",
              MainWindow.padKeyNotes(slots: misc)
              == ["Option+Shift+A plays Applause on this board, so Add songs to the end has no "
                  + "key. It is on the Playlist menu"])
        pad.filepath = nil
        pad.name = nil
        check("an emptied pad keeps it, named by bank and number",
              MainWindow.padKeyNotes(slots: misc)
              == ["Option+Shift+A is kept by \(pad.bankShort) 3, which is empty, so Add songs "
                  + "to the end has no key. Clear that pad's hotkey to free it"],
              MainWindow.padKeyNotes(slots: misc).joined())
        pad.hidden = true
        check("a pad taken off the board holds nothing",
              MainWindow.padHolding(.playlistAdd, in: misc) == nil)
    }

    private func testPadKeysAreNotTheAppsKeys() {
        out.append("")
        out.append("A bank 4 hotkey cannot take the app's own keys (4.0.1)")

        let board = Board()
        let bar = NSMenu()
        let fileItem = NSMenuItem()
        let file = NSMenu(title: "File")
        let save = NSMenuItem(title: "Save board", action: nil, keyEquivalent: "s")
        save.keyEquivalentModifierMask = [.command]
        file.addItem(save)
        fileItem.submenu = file
        bar.addItem(fileItem)
        let uses = MainWindow.appKeyUses(bar: bar, board: board)
        let slot = board.bankSlots(C.bankMisc)[0]
        func refusal(_ text: String) -> String? {
            MainWindow.padKeyRefusal(HotkeyCombination.parse(text)!, for: slot, board: board,
                                     uses: { uses })
        }
        check("Command S is Save board, on the File menu",
              refusal("Cmd+S") == "Command S is Save board, on the File menu. Pick another "
                  + "combination, or press Escape to leave this one alone.",
              refusal("Cmd+S") ?? "nil")
        check("Command 1 plays a drop", refusal("Cmd+1")?.hasPrefix("Command 1 plays ") == true,
              refusal("Cmd+1") ?? "nil")
        check("Option Up moves a track", refusal("Opt+Up")?.contains("running order") == true)
        check("a key nobody has is fine", refusal("Ctrl+Shift+F9") == nil)
        slot.customHotkey = "Cmd+S"
        check("and the pad's own key is never refused", refusal("Cmd+S") == nil)
    }

    // ------------------------------------------------------------ the words ---

    private func testSpeechWords() {
        out.append("")
        out.append("The words that changed in 4.0.1")

        check("the go live box says what it does",
              VideoPrefs.askLabel == "Say what is going out before going live")
        check("the search count", SearchPanel.countWords(0) == "No matches"
              && SearchPanel.countWords(1) == "1 match" && SearchPanel.countWords(3) == "3 matches")
        let help = KeyboardHelp.chapters()
        check("F1 teaches Option Shift A and the crossfade key",
              help.contains("Option Shift A") && help.contains("Crossfade for this track"))
        check("F1 says Delete twice on the track on air",
              help.contains("press twice within ten seconds"))
        check("F1 calls the item Microphone, and the beep plays on What I listen on",
              help.contains("Microphone in the On air menu") && help.contains("What I listen on")
              && !help.contains("where\n          you hear yourself"))
    }
}
