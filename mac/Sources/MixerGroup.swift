// One mixer per sound card, and the things that have to be shared between them.
//
// A bank may be routed to its own sound card, so a broadcaster can ride levels
// on a desk. Banks sharing a device share a mixer, so the common case of one
// output is still one stream. Ducking is shared through a DuckBus precisely so
// that routing the beds elsewhere does not silently disable it.

import Foundation
import CoreAudio

final class MixerGroup {

    private(set) var mixers: [String: Mixer] = [:]   // device key to mixer
    private(set) var bankMixer: [Int: Mixer] = [:]
    private(set) var primary: Mixer!

    let duckBus = DuckBus()

    /// Where the programme goes. Nothing is summed into it until something is
    /// listening, because building the air sum costs a second pass over every
    /// block and there is no reason to pay for it off air.
    let taps = Taps()
    private var cache: DecodeCache

    /// The presenter's headphones when one is set, the ordinary output when it
    /// is not. A cue is for the person running the show.
    ///
    /// **Until 3.7.1 this returned the main output whatever the board said.**
    /// Preferences has offered "Hear yourself through" since the microphone
    /// landed, it was saved, it was carried across a File Open, and nothing
    /// anywhere read it: monitoring came out of the main card every time. A
    /// setting that does nothing is worse than no setting, because somebody
    /// who cannot see it has no way to tell.
    var monitorMixer: Mixer { monitor ?? primary }

    /// The card the presenter listens on, when it is not one of the cards the
    /// show is already coming out of.
    private(set) var monitor: Mixer?
    private(set) var monitorUID: String?

    /// Does the monitor carry every card's show, or only what is routed to it.
    ///
    /// On by default. With one sound card it costs nothing at all: there are no
    /// other mixers, so there is no bus, no ring and no added latency anywhere
    /// near the path between a key and a sound.
    private(set) var monitorEverything = true
    private var monitorBus: AirBus?

    var isRunning: Bool { mixers.values.contains { $0.isRunning } }
    var lastError: String? { primary?.lastError ?? mixers.values.compactMap(\.lastError).first }
    var sampleRate: Double { primary?.sampleRate ?? C.defaultSampleRate }

    /// How a card is looked up. The self test hands in its own.
    let cards: Cards
    /// What this group is really built on, after a missing card was left out
    /// and a card that would not open fell back. `followBoardCards` compares a
    /// board's plan with this, and rebuilds only when they really differ.
    private(set) var plan = CardPlan()
    /// Cards present that would not open, one sentence each, in Windows'
    /// words. Set by `start`.
    private(set) var problems: [String] = []
    /// The monitor card would not open, so what you hear went to the system
    /// default. Remembered apart from "no monitor card", because that means
    /// "the same card as the soundboard" and the fallback must NOT mean that.
    private(set) var monitorFellBack = false
    /// What the last rebuild was asked for, before anything was looked up.
    private var asked = CardPlan()

    init(mainDeviceUID: String?, bankDevices: [Int: String],
         monitorDeviceUID: String? = nil, monitorEverything: Bool = true,
         cards: Cards = .live) {
        cache = DecodeCache(rate: C.defaultSampleRate)
        self.monitorEverything = monitorEverything
        self.cards = cards
        rebuild(mainDeviceUID: mainDeviceUID, bankDevices: bankDevices,
                monitorDeviceUID: monitorDeviceUID)
    }

    func rebuild(mainDeviceUID asked: String?, bankDevices askedBanks: [Int: String],
                 monitorDeviceUID askedMonitor: String? = nil) {
        stop()
        mixers.removeAll()
        bankMixer.removeAll()
        monitor = nil
        monitorUID = askedMonitor
        monitorFellBack = false
        problems = []
        // Nothing is looked up here. This runs inside the window's init, which
        // is inside the launch event, where touching Core Audio can deadlock
        // the app before it draws (see MainWindow.startAudio). `settle`, at the
        // start of `start`, is where the cards are asked about.
        let mainDeviceUID = asked.flatMap { $0.isEmpty ? nil : $0 }
        let bankDevices = askedBanks.filter { !$0.value.isEmpty }
        let monitorDeviceUID = askedMonitor
        self.asked = CardPlan(main: mainDeviceUID, banks: bankDevices, monitor: askedMonitor)
        plan = self.asked

        let mainKey = mainDeviceUID ?? "default"
        let main = Mixer(key: mainKey, deviceUID: mainDeviceUID,
                         sampleRate: C.defaultSampleRate, duckBus: duckBus, cache: cache)
        mixers[mainKey] = main
        primary = main

        for bank in 1...C.bankCount {
            let uid = bankDevices[bank]
            let key = uid ?? mainKey
            if key == mainKey {
                bankMixer[bank] = main
            } else if let existing = mixers[key] {
                bankMixer[bank] = existing
            } else {
                let m = Mixer(key: key, deviceUID: uid, sampleRate: C.defaultSampleRate,
                              duckBus: duckBus, cache: cache)
                mixers[key] = m
                bankMixer[bank] = m
            }
        }
        wireMonitorMixer(monitorDeviceUID)
        for m in mixers.values { m.airSoftClip = airSoftClip }
    }

    /// Soft clip the air and send sums, on every mixer, new ones included.
    /// Off only while the on air sound is active. See `Mixer.airSoftClip`.
    var airSoftClip = true {
        didSet { for m in mixers.values { m.airSoftClip = airSoftClip } }
    }

    /// Give the presenter's own card a mixer, making one if the show is not
    /// already coming out of it.
    ///
    /// A monitor card that is ALSO a bank card is not a second mixer: it is
    /// that one. Two mixers on one device is two output streams fighting over
    /// the same hardware, which is the one arrangement Core Audio will let you
    /// build and will not let you hear.
    private func wireMonitorMixer(_ uid: String?) {
        guard let uid, !uid.isEmpty else { monitor = nil; return }
        if let existing = mixers[uid] { monitor = existing; return }
        let m = Mixer(key: uid, deviceUID: uid, sampleRate: C.defaultSampleRate,
                      duckBus: duckBus, cache: cache)
        mixers[uid] = m
        monitor = m
    }

    /// Give the card the presenter listens on every other card's show.
    ///
    /// One bus, written by every mixer except the monitor's own and drained by
    /// that one. The monitor mixer is left out of its own bus for the obvious
    /// reason: what it plays already comes out of the card it is playing on,
    /// and putting it through the ring as well would be a second copy of itself
    /// a few milliseconds late.
    ///
    /// **With one sound card this does nothing at all**, which is the ordinary
    /// case: there are no other mixers, so there is no bus, no ring and no
    /// added latency on the path between a key and a sound.
    func wireMonitor() {
        for m in mixers.values { m.monitorTap = nil; m.monitorFeed = nil }
        monitorBus = nil
        // **No monitor card, no gathering** (Windows 3.10.1). With none chosen
        // there is nowhere to gather the show: each card plays its own sounds
        // and nothing else. This used to hand the main card every other
        // card's show, so a bank sent to its own channel of a desk came out of
        // the main card as well, and nobody could ride it. A monitor card that
        // fell back to the default is still a monitor card.
        guard monitorEverything, let listening = monitor else { return }
        let others = mixers.values.filter { $0 !== listening }
        guard !others.isEmpty else { return }
        let bus = AirBus(sampleRate: listening.sampleRate,
                         seconds: C.monitorRingSeconds)
        monitorBus = bus
        listening.monitorFeed = bus
        for m in others { m.monitorTap = bus }
    }

    /// Turn the full programme monitor on or off, and rewire. True if it moved.
    @discardableResult
    func setMonitorEverything(_ on: Bool) -> Bool {
        guard on != monitorEverything else { return false }
        monitorEverything = on
        wireMonitor()
        return true
    }

    /// Times the monitor feed ran dry. A monitoring fault, never an air one.
    var monitorGaps: Int { mixers.values.reduce(0) { $0 + $1.monitorGaps } }

    // ------------------------------------------------------------ the send ---

    /// Where the whole show goes for another program on this machine, or nil.
    /// Set on EVERY mixer, because a bank on its own card is part of the show.
    var sendTap: ProgramTap? {
        get { primary?.sendTap }
        set { for m in mixers.values { m.sendTap = newValue } }
    }

    /// The one source the send leaves out. Only the mixer holding the sources
    /// can act on it, but it is set everywhere so nothing has to know which.
    var sendMinus: String? {
        get { primary?.sendMinus }
        set { for m in mixers.values { m.sendMinus = newValue } }
    }

    // ------------------------------------------------- are they keeping up ---

    var lateBlocks: Int { mixers.values.reduce(0) { $0 + $1.lateBlocks } }

    /// The worst answer any of the outputs gives, because one card stuttering
    /// is the whole show stuttering as far as a listener is concerned.
    func keepingUp() -> (Bool, String) {
        for m in mixers.values {
            let (ok, why) = m.keepingUp()
            if !ok { return (false, why) }
        }
        return (true, "keeping up")
    }

    func start() {
        settle()
        if !taps.isEmpty {
            for m in mixers.values { m.tap = taps }
        }
        var failed: [Mixer] = []
        for m in mixers.values {
            m.start()
            if m.deviceUID != nil && !m.isRunning && m !== primary { failed.append(m) }
            if m === primary && plan.main != nil && !m.isRunning { failed.append(m) }
        }
        problems = []
        fallBack(from: failed)
        // Everything cached was decoded for whatever rate we guessed before a
        // device answered. If the real one differs, throw it away once here
        // rather than have each voice discover it.
        if let rate = primary?.sampleRate, cache.rate != rate {
            cache.clear(newRate: rate)
        }
        // After `start`, because the ring is sized from the rate the card
        // really answered with rather than the one that was guessed.
        wireMonitor()
    }

    func stop() {
        for m in mixers.values { m.stop() }
    }

    /// Start feeding the programme bus. Called when a recording or a stream
    /// starts.
    func addAirBus(_ bus: AirBus) {
        taps.add(bus)
        for m in mixers.values { m.tap = taps }
    }

    func removeAirBus(_ bus: AirBus) {
        taps.remove(bus)
        syncTaps()
    }

    /// Feed the programme bus only while something is listening. Building the
    /// air sum costs a second pass over every block and there is no reason to
    /// pay for it off air.
    func syncTaps() {
        let wanted: ProgramTap? = taps.isEmpty ? nil : taps
        for m in mixers.values { m.tap = wanted }
    }

    func mixer(forSlot index: Int) -> Mixer {
        if index < C.totalSlots {
            return bankMixer[bankForIndex(index)] ?? primary
        }
        // The playlist decks, the cue and the preview all live on the main
        // output. They are not a bank and have no routing of their own.
        return primary
    }

    func apply(_ board: Board) {
        for m in mixers.values {
            m.sfxGain = board.sfxVolume
            m.bedGain = board.bedVolume
            m.playlistGain = board.playlistVolume
            m.ducking = board.ducking
            m.duckDB = board.duckDB
            m.talkDuck = board.talkDuck
            m.talkDuckDB = board.talkDuckDB
            m.bedFadeIn = board.bedFadeIn
            m.bedFadeOut = board.bedFadeOut
        }
        duckBus.ducking = board.ducking
    }

    func setBusGain(_ bus: String, _ value: Float) {
        for m in mixers.values { m.setBusGain(bus, value) }
    }

    var ducking: Bool {
        get { primary?.ducking ?? true }
        set { for m in mixers.values { m.ducking = newValue }; duckBus.ducking = newValue }
    }

    /// `atOnce` only for taking the cards down or rebuilding them. See
    /// `Mixer.stopAll`.
    @discardableResult
    func stopAll(fadeOut: Double? = nil, atOnce: Bool = false) -> Int {
        mixers.values.reduce(0) { $0 + $1.stopAll(fadeOut: fadeOut, atOnce: atOnce) }
    }

    @discardableResult
    func stopSlot(_ index: Int, fadeOut: Double? = nil, alsoReleasing: Bool = false) -> Int {
        mixers.values.reduce(0) {
            $0 + $1.stopSlot(index, fadeOut: fadeOut, alsoReleasing: alsoReleasing)
        }
    }

    func isPlaying(slotIndex: Int) -> Bool {
        mixers.values.contains { $0.isPlaying(slotIndex: slotIndex) }
    }

    var playingSlots: Set<Int> {
        Set(mixers.values.flatMap { $0.playingSlots })
    }

    var playingNames: [String] {
        mixers.values.flatMap { $0.playingNames }
    }

    /// Decode every short sound in the background, so the first press of a key
    /// costs nothing. Measured on the Windows copy: 87.5 ms cold, 0.6 ms warm.
    func warmCache(_ board: Board) {
        DispatchQueue.global(qos: .utility).async { [cache] in
            for slot in board.slots {
                guard let path = slot.filepath, !path.isEmpty else { continue }
                if slot.isFolder {
                    slot.scanFolder()
                    for file in slot.folderFileList.prefix(8) {
                        if let d = AudioFile.probe(file)?.duration, d <= C.preloadSeconds {
                            _ = cache.cached(file)
                        }
                    }
                    continue
                }
                guard let d = slot.duration ?? AudioFile.probe(path)?.duration else { continue }
                if d <= C.preloadSeconds { _ = cache.cached(path) }
            }
        }
    }
}

// ------------------------------------------------------------ which cards ---

/// How a card UID is turned into a device, and into a name to say. The live
/// one asks Core Audio; the self test hands in a table, so every rule here is
/// provable with no sound card at all.
struct Cards {
    /// The device a UID is on this machine, nil when it is not here. A nil UID
    /// asks for the system default output.
    var resolve: (String?) -> AudioDeviceID?
    /// What a card is called, when it is here.
    var name: (String) -> String?

    static let live = Cards(
        resolve: { uid in
            guard let uid else { return AudioDevices.defaultOutput() }
            return AudioDevices.deviceID(forUID: uid)
        },
        name: { AudioDevices.name(forUID: $0) })

    func present(_ uid: String) -> Bool { resolve(uid) != nil }
}

/// The cards a group is built on: what was asked for, less what is not here.
struct CardPlan: Equatable {
    /// nil is the system default.
    var main: String?
    /// Only banks on a card of their own.
    var banks: [Int: String] = [:]
    /// nil is no monitor card: what you hear is the soundboard's own card.
    var monitor: String?
    /// What was asked for and is not plugged in.
    var missingMain: String?
    var missingBanks: [Int: String] = [:]
    var missingMonitor: String?

    /// The same cards, whatever is missing. What `followBoardCards` asks.
    func sameCards(as other: CardPlan) -> Bool {
        main == other.main && banks == other.banks && monitor == other.monitor
    }
}

extension MixerGroup {

    /// The cards asked about, before anything opens. Called by `start`.
    ///
    /// **A card the board names and this Mac does not have is never handed to
    /// Core Audio**, which would quietly open the system default instead: a
    /// missing bank card plays on the main output and a missing monitor card
    /// is no monitor card, as Windows does (3.10.1). A missing MAIN card is
    /// the system default, which is what Core Audio gives it, and that one is
    /// said by `cardsNotHere`.
    ///
    /// **One card under two names is one mixer.** A bank or a monitor named by
    /// the default card's own UID, while the main output is the default, would
    /// otherwise be a second output stream on the same hardware.
    func settle() {
        plan = MixerGroup.plan(main: asked.main, banks: asked.banks, monitor: asked.monitor,
                               cards: cards)
        let mainCard = cards.resolve(plan.main)
        for (key, m) in mixers where m !== primary {
            guard let uid = m.deviceUID else { continue }
            let card = cards.resolve(uid)
            let missing = card == nil
            guard missing || card == mainCard else { continue }
            mixers.removeValue(forKey: key)
            for (bank, held) in bankMixer where held === m { bankMixer[bank] = primary }
            if monitor === m { monitor = missing ? nil : primary }
        }
    }

    /// A board's cards on this machine: a missing main card is the system
    /// default, a missing bank card is the main output, a missing monitor card
    /// is no monitor card. Windows' `_resolve_bank_devices` and friends, which
    /// turn a name that is not here into None.
    static func plan(main: String?, banks: [Int: String], monitor: String?,
                     cards: Cards) -> CardPlan {
        var plan = CardPlan()
        if let uid = main, !uid.isEmpty {
            if cards.present(uid) { plan.main = uid } else { plan.missingMain = uid }
        }
        for (bank, uid) in banks where !uid.isEmpty {
            if cards.present(uid) { plan.banks[bank] = uid } else { plan.missingBanks[bank] = uid }
        }
        if let uid = monitor, !uid.isEmpty {
            if cards.present(uid) { plan.monitor = uid } else { plan.missingMonitor = uid }
        }
        return plan
    }

    /// Every card that is here and would not open goes to the system default,
    /// and the reason is kept in `problems` for the startup line, Preferences
    /// and the Loaded line. Windows' `MixerGroup._build`.
    ///
    /// WHICH role was on that card decides what is said. **A monitor card that
    /// would not open is never handed to the main card**, which may be a
    /// virtual cable: the presenter's microphone and the end of track cue
    /// would go straight into whatever is listening to it. It goes to the
    /// default, and the sentence says check where that is. Found by Jackson on
    /// Windows, 10 September 2026, with a sleeping Bluetooth headset.
    ///
    /// `open` false is for the self test, which has no card to open.
    func fallBack(from failed: [Mixer], open: Bool = true) {
        for gone in failed.sorted(by: { $0.key < $1.key }) {
            guard let uid = gone.deviceUID else { continue }
            let wasBank = bankMixer.values.contains { $0 === gone }
            let wasMonitor = monitor === gone
            let where_ = cards.name(uid) ?? uid
            if wasMonitor && wasBank {
                problems.append("\(where_) could not be opened, so those sounds and what you "
                    + "hear are both going to the default output instead")
            } else if wasMonitor {
                problems.append("\(where_) could not be opened, so what you hear is going to "
                    + "the default output instead. Check where that is before you say "
                    + "anything you would not broadcast")
            } else {
                problems.append("\(where_) could not be opened, so those sounds are going to "
                    + "the default output instead")
            }
            // The default, which may already have a mixer: the main output on
            // nil, or a card named by the default's own UID. Never two mixers
            // on one device.
            let defaultCard = cards.resolve(nil)
            let onDefault: (Mixer) -> Bool = { m in
                m.deviceUID == nil || (m === self.primary && self.plan.main == nil)
                    || (defaultCard != nil && self.cards.resolve(m.deviceUID) == defaultCard)
            }
            let target: Mixer
            if let existing = mixers.values.first(where: { $0 !== gone && onDefault($0) }) {
                if open { gone.stop() }
                mixers.removeValue(forKey: gone.key)
                target = existing
            } else {
                // Moved in place, so everything set on it stays set.
                mixers.removeValue(forKey: gone.key)
                if open { gone.setDevice(uid: nil) }
                mixers["default"] = gone
                target = gone
            }
            for (bank, m) in bankMixer where m === gone { bankMixer[bank] = target }
            if primary === gone { primary = target }
            if wasMonitor {
                monitor = target
                monitorFellBack = true
            }
            if plan.main == uid { plan.main = nil }
            plan.banks = plan.banks.filter { $0.value != uid }
            if plan.monitor == uid { plan.monitor = nil }
        }
    }
}
