// What a change of board carries across, and what it says about it.
//
// Windows 4.0.1's `_adopt` takes over EVERYTHING a board holds and returns
// the sentences worth adding to the Loaded line, so nothing said on the way
// is cut off by that line. These are the Mac's halves of it: the sources
// with their mute and solo kept by name, the send carried on or started, the
// global hotkeys said, and opening a board refused while on air.
//
// Kept apart from `adopt` itself so the decisions are functions the self test
// can hold to Windows' words with nothing running.

import AppKit

extension MainWindow {

    // ------------------------------------------------------------ on air ---

    /// Another board while ON AIR: refused, and said. True when refused.
    ///
    /// Windows' `_refused_on_air`. A board carries its own streaming setup,
    /// so opening one mid broadcast would swap the destination under a live
    /// stream. A recording or a send is NOT a reason: neither belongs to a
    /// destination, and a send is often running all day.
    func refusedOnAir() -> Bool {
        guard streamer.isOn || videoStreamer.isOn else { return false }
        speaker.announce(MainWindow.onAirBoardRefusal(videoOn: videoStreamer.isOn,
                                                      radioOn: streamer.isOn,
                                                      liveTo: board.liveTo))
        return true
    }

    /// Windows' sentence, with the key for where the show really is.
    static func onAirBoardRefusal(videoOn: Bool, radioOn: Bool, liveTo: String) -> String {
        let live = OnAir.liveOn(videoOn: videoOn, radioOn: radioOn) ?? liveTo
        return "You are on air. Come off air first, \(OnAir.key(live)), then open another board"
    }

    /// Picking a saved station while on air, in Preferences or from the On
    /// air menu. Windows' words.
    static func stationRefusal(videoOn: Bool, radioOn: Bool, liveTo: String) -> String {
        let live = OnAir.liveOn(videoOn: videoOn, radioOn: radioOn) ?? liveTo
        return "Come off air first, \(OnAir.key(live)), then change station"
    }

    /// What loading a station says when it changes Put the microphone on the
    /// air. Windows' `station_mic_words`.
    static func stationMicWords(_ goesOut: Bool) -> String {
        goesOut ? "Your microphone goes out with this station"
                : "Your microphone is not sent with this station"
    }

    // ----------------------------------------------------------- sources ---

    /// Mute and solo of the sources running now, by NAME, for the board
    /// about to arrive. Windows' `apply_sources(keep_from:)`.
    struct SourceCarry {
        var muted: [String: Bool] = [:]
        /// The name of the source that was soloed, when it was one.
        var soloedName: String?
        /// The microphone was soloed. It is the same microphone on any board.
        var micSoloed = false
        var running: [SourceConfig] = []
    }

    func sourceCarry() -> SourceCarry {
        var carry = SourceCarry()
        for source in sourceGroup.all {
            carry.muted[source.config.name] = source.config.muted
            carry.running.append(source.config)
            if sourceGroup.soloed == source.config.id { carry.soloedName = source.config.name }
        }
        carry.micSoloed = sourceGroup.soloed == micDuckKey
        return carry
    }

    /// Two source lists that describe the same sources, ids and mute apart.
    static func sameSources(_ a: [SourceConfig], _ b: [SourceConfig]) -> Bool {
        guard a.count == b.count else { return false }
        for (left, right) in zip(a, b) {
            var l = left.toDict(), r = right.toDict()
            for key in ["id", "muted"] { l.removeValue(forKey: key); r.removeValue(forKey: key) }
            if !(l as NSDictionary).isEqual(to: r) { return false }
        }
        return true
    }

    /// The configs the new board's sources start with: its own, with the
    /// mute of a running source of the same name. **Not written to the
    /// board**, so arriving does not mark it changed.
    static func carriedConfigs(_ wanted: [SourceConfig], _ carry: SourceCarry) -> [SourceConfig] {
        wanted.map { config in
            var config = config
            if let muted = carry.muted[config.name] { config.muted = muted }
            return config
        }
    }

    /// Where solo points once the new board's sources are in: the
    /// microphone stays soloed, a source is followed by its name, and
    /// anything else is no solo at all. A solo left pointing at an id no
    /// source has silenced every source AND the microphone on air.
    static func carriedSolo(_ carry: SourceCarry, wanted: [SourceConfig],
                            micKey: String) -> String? {
        if carry.micSoloed { return micKey }
        guard let name = carry.soloedName else { return nil }
        return wanted.first { $0.name == name }?.id
    }

    /// This board's sources, keeping mute and solo, and what to say about
    /// the ones that would not open. A list that matches the one running is
    /// left running: rebuilding it drops every capture for a moment.
    func followBoardSources(_ carry: SourceCarry) -> [String] {
        let wanted = MainWindow.carriedConfigs(board.sources, carry)
        let solo = MainWindow.carriedSolo(carry, wanted: wanted, micKey: micDuckKey)
        if MainWindow.sameSources(carry.running, wanted) {
            // The same sources: the running ones take the board's ids, so
            // everything that looks a source up by id still finds it.
            for (source, config) in zip(sourceGroup.all, wanted) {
                source.config.id = config.id
            }
            sourceGroup.soloed = solo
            return []
        }
        // Solo first, so nothing that starts is heard alone, or not at all,
        // for a moment.
        sourceGroup.soloed = solo
        let trouble = sourceGroup.replace(with: wanted, outputRate: group.sampleRate)
        return sourceTroubleLines(trouble)
    }

    /// What to say about sources that would not open: the ones that failed,
    /// then the ones with no input chosen, in Windows' sentence.
    func sourceTroubleLines(_ trouble: [String]) -> [String] {
        let unchosen = sourceGroup.unchosen
        let missing = trouble.filter { !$0.hasSuffix(": " + SourceGroup.noInputChosen) }
        var lines: [String] = []
        if !missing.isEmpty {
            lines.append(missing.count == 1
                ? "This source would not open. \(missing[0])"
                : "These sources would not open. \(missing.joined(separator: ". "))")
        }
        if let sentence = MainWindow.unchosenSentence(unchosen) { lines.append(sentence) }
        return lines
    }

    /// Windows' "%s has no input chosen, so it is off. Alt+Shift+S chooses
    /// one", with the Mac's key for the Sources window.
    static func unchosenSentence(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let one = names.count == 1
        return "\(names.joined(separator: ", ")) \(one ? "has" : "have") no input chosen, so "
             + "\(one ? "it is" : "they are") off. Option Shift S chooses one"
    }

    // -------------------------------------------------------------- send ---

    /// The send, across a change of board. Windows' `_follow_board_send`.
    ///
    /// **A running send is never stopped by a board change.** It is very
    /// often carrying a call. With none running and the board's send on, it
    /// starts as it does at startup, and says the startup line's sentence.
    func followBoardSend() -> [String] {
        if sending, let send {
            // What it leaves out is found by name among THIS board's sources.
            syncSend()
            return ["Still sending your whole show to \(send.describe()), as before"]
        }
        guard board.sendOn else {
            sendFailed = ""
            return []
        }
        if startSend(quiet: true), let send {
            return ["Sending your whole show to \(send.describe()) for another program to pick up"]
        }
        return sendFailed.isEmpty ? [] : [sendFailed]
    }

    // ----------------------------------------------------- global hotkeys ---

    /// This board's global hotkeys, for the Loaded line. Windows'
    /// `_follow_board_hotkeys`, with the sentences this copy already has.
    func hotkeyNotes(wasOn: Bool) -> [String] {
        MainWindow.hotkeyNotes(wasOn: wasOn, on: hotkeys.enabled, count: hotkeys.count,
                               refused: hotkeys.refused,
                               clashes: sharedHotkeyNotes() + ownHotkeyClashes())
    }

    /// Two pads on this board with one global hotkey, said as the board's own
    /// doing rather than blamed on another program. Windows' words.
    func sharedHotkeyNotes() -> [String] {
        guard hotkeys.enabled else { return [] }
        return hotkeys.shared.compactMap { entry in
            guard board.slots.indices.contains(entry.first),
                  board.slots.indices.contains(entry.other) else { return nil }
            return MainWindow.sharedHotkeySentence(entry.label, first: board.slots[entry.first],
                                                   other: board.slots[entry.other])
        }
    }

    static func sharedHotkeySentence(_ label: String, first: Slot, other: Slot) -> String {
        "\(label) is the global hotkey for two pads on this board, "
            + "\(first.bankShort) \(first.number) and \(other.bankShort) \(other.number), "
            + "so only \(first.bankShort) \(first.number) has it"
    }

    static func hotkeyNotes(wasOn: Bool, on: Bool, count: Int, refused: [String],
                            clashes: [String]) -> [String] {
        guard on else { return wasOn ? ["Global hotkeys off"] : [] }
        var first = count > 0 ? "Global hotkeys on, \(count) active" : "Global hotkeys on, none assigned"
        // A clash line ends with advice of its own, so this is said once.
        if count > 0 && clashes.isEmpty { first += ". Command G turns them off" }
        var said = [first]
        if !refused.isEmpty {
            said.append("These global hotkeys could not be registered, most likely because "
                        + "another program already uses them: " + refused.joined(separator: ", "))
        }
        return said + clashes
    }
}

// ------------------------------------------------------------ stations ---

/// Everything loading a saved station can change, as it was when
/// Preferences opened, so Cancel can put it all back (Windows restores the
/// screen, the camera corner, the words and the colours too).
struct StationSnapshot {
    let stream: StreamSettings
    let videoServer: String, videoHost: String, videoName: String
    let videoKey: String, videoKeyFor: String, liveTo: String
    let picture: String, pictureFile: String, pictureClock: Bool, camera: String
    let screen: String, splitCorner: String
    let textPlaces: [String: [String: String]]
    let colourBackground: String, colourText: String, colourAccent: String
    let videoWidth: Int, videoHeight: Int, videoFPS: Int, videoBitrate: Int

    init(_ b: Board) {
        stream = b.stream
        videoServer = b.videoServer; videoHost = b.videoHost; videoName = b.videoName
        videoKey = b.videoKey; videoKeyFor = b.videoKeyFor; liveTo = b.liveTo
        picture = b.picture; pictureFile = b.pictureFile; pictureClock = b.pictureClock
        camera = b.camera; screen = b.screen; splitCorner = b.splitCorner
        textPlaces = b.textPlaces
        colourBackground = b.colourBackground; colourText = b.colourText
        colourAccent = b.colourAccent
        videoWidth = b.videoWidth; videoHeight = b.videoHeight
        videoFPS = b.videoFPS; videoBitrate = b.videoBitrate
    }

    func restore(to b: Board) {
        b.stream = stream
        b.videoServer = videoServer; b.videoHost = videoHost; b.videoName = videoName
        b.videoKey = videoKey; b.videoKeyFor = videoKeyFor; b.liveTo = liveTo
        b.picture = picture; b.pictureFile = pictureFile; b.pictureClock = pictureClock
        b.camera = camera; b.screen = screen; b.splitCorner = splitCorner
        b.textPlaces = textPlaces
        b.colourBackground = colourBackground; b.colourText = colourText
        b.colourAccent = colourAccent
        b.videoWidth = videoWidth; b.videoHeight = videoHeight
        b.videoFPS = videoFPS; b.videoBitrate = videoBitrate
    }
}
