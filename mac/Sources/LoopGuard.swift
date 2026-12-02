// The send must never hear itself.
//
// Windows 4.0.0, `routing.loops_back` and `routing.captures_itself`. The send
// carries the microphone and every source, so an input on the far end of the
// cable the show goes into hears the show, puts it on the air, and the send
// carries it round again a cable's delay later: an echo that feeds itself.
//
// **Windows decides by NAME, and that is the wrong tool on a Mac.** A Mac
// virtual cable is ONE device with both directions under one UID, and so is a
// USB headset. So here both ends are resolved to Core Audio UIDs, an aggregate
// or multi output device is opened up into the cards inside it, and it is a
// loop only when the two share a card that is a cable: transport type virtual,
// or, for a driver that reports something else, a known cable's name (Drop
// Deck Audio, BlackHole, Loopback, Soundflower, VB-Cable, Background Music).
// **A built in, USB, Bluetooth or any other physical card is never refused**,
// for Windows' own reason: a false refusal takes a guest on a headset off the
// air, where a missed loop is an echo somebody hears and can stop. Windows'
// loopback channels on a physical interface are channels, not devices, and
// have no equivalent to check here.
//
// Program sources are never refused, as on Windows: a captured program is not
// an input on a card.

import Foundation
import CoreAudio

enum LoopGuard {

    /// What the guard needs to know about one device.
    struct Card {
        let uid: String
        let name: String
        let transport: UInt32
        /// The cards inside an aggregate or multi output device, by UID.
        let parts: [String]
    }

    /// How devices are looked up. The live one asks Core Audio; the self test
    /// hands in a table.
    struct Lookup {
        var card: (String) -> Card?
        var defaultOutput: () -> String?
        var defaultInput: () -> String?

        static let live = Lookup(
            card: { LoopGuard.liveCard($0) },
            defaultOutput: { AudioDevices.defaultOutput().flatMap { AudioDevices.info(for: $0)?.uid } },
            defaultInput: { AudioDevices.defaultInput().flatMap { AudioDevices.info(for: $0)?.uid } })
    }

    static let yourMicrophone = "Your microphone"
    /// A source's own error when it is refused, as Windows words it.
    static let refusedError = "refused, it would send your show back into itself"

    /// Names a cable goes by, for drivers that do not call themselves virtual.
    static let cableNames = ["drop deck audio", "blackhole", "loopback", "soundflower",
                             "vb-cable", "vb cable", "background music"]

    /// Cards that are hardware. Never a loop, whatever they are called.
    static let physical: Set<UInt32> = [
        kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypePCI,
        kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeFireWire,
        kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
        kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort,
        kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeAVB,
        kAudioDeviceTransportTypeThunderbolt,
        kAudioDeviceTransportTypeContinuityCaptureWired,
        kAudioDeviceTransportTypeContinuityCaptureWireless,
    ]

    /// Is this card a cable: whatever goes into it comes out of it.
    static func isCable(_ card: Card) -> Bool {
        if card.transport == kAudioDeviceTransportTypeVirtual { return true }
        if physical.contains(card.transport) { return false }
        if card.uid == VirtualDevice.uid { return true }
        let name = card.name.lowercased()
        return cableNames.contains { name.contains($0) }
    }

    /// A UID and every card inside it, if it is an aggregate.
    static func expand(_ uid: String, _ lookup: Lookup, depth: Int = 0) -> [String] {
        var out = [uid]
        guard depth < 3, let card = lookup.card(uid) else { return out }
        for part in card.parts where part != uid {
            out += expand(part, lookup, depth: depth + 1)
        }
        return out
    }

    /// Would recording `inputUID` pick up what is sent into `sendUID`. nil is
    /// the system default output, or input.
    static func loopsBack(sendUID: String?, inputUID: String?, lookup: Lookup = .live) -> Bool {
        guard let sent = sendUID ?? lookup.defaultOutput(),
              let heard = inputUID ?? lookup.defaultInput() else { return false }
        let into = Set(expand(sent, lookup))
        for uid in expand(heard, lookup) where into.contains(uid) {
            if let card = lookup.card(uid) {
                if isCable(card) { return true }
            } else if uid == VirtualDevice.uid {
                return true
            }
        }
        return false
    }

    /// Windows' sentence, with the Mac's names in it.
    static func sentence(who: String, heard: String, sentTo: String) -> String {
        "\(who) listens to \(heard), which hears everything sent into \(sentTo), "
            + "where your show is being sent. That would send the show back into itself, "
            + "round and round, so it is refused. Choose a different input for "
            + "\(object(who)), or send the show somewhere else."
    }

    /// "Your microphone" is "your microphone" mid sentence; a name is kept.
    static func object(_ who: String) -> String {
        who.hasPrefix("Your ") ? who.prefix(1).lowercased() + who.dropFirst() : who
    }

    /// Every input that would pick the send's own audio back up, one sentence
    /// each. `captures` is who and which input: the microphone and the sources.
    static func capturesItself(sendUID: String?, captures: [(who: String, uid: String?)],
                               lookup: Lookup = .live) -> [String] {
        var found: [String] = []
        for capture in captures where loopsBack(sendUID: sendUID, inputUID: capture.uid,
                                                lookup: lookup) {
            let heard = (capture.uid ?? lookup.defaultInput()).flatMap { lookup.card($0)?.name }
                ?? "the default input"
            let into = (sendUID ?? lookup.defaultOutput()).flatMap { lookup.card($0)?.name }
                ?? "the system default output"
            found.append(sentence(who: capture.who, heard: heard, sentTo: into))
        }
        return found
    }

    // ------------------------------------------- a source opening mid send ---
    //
    // A source can be opened from the window, from the retry tick or from the
    // program watcher, on more than one thread. So the send's card is handed
    // over here whenever the send starts or stops, and every sound card source
    // asks before it opens: see `DeviceSource.start`.

    private static let lock = NSLock()
    /// nil while nothing is being sent; otherwise the card it goes into, which
    /// is itself nil for the system default.
    private static var sendingInto: String??
    private static var said: Set<String> = []
    private static var onRefused: ((String) -> Void)?

    /// Called by the window on every start and stop of the send.
    static func setSending(_ into: String??, say: ((String) -> Void)?) {
        lock.lock()
        if into != sendingInto { said = [] }
        sendingInto = into
        onRefused = say
        lock.unlock()
    }

    /// Whether a sound card source must not open now, because it would put
    /// the show back into itself. Said once per source per send, not on every
    /// retry tick. Only a source set to go on air is asked: one you only hear
    /// is never sent. Windows' `start_sources`.
    static func refuses(_ config: SourceConfig, lookup: Lookup = .live) -> Bool {
        guard config.onAir, !config.isProcess,
              let uid = config.deviceUID, !uid.isEmpty else { return false }
        lock.lock()
        let into = sendingInto
        lock.unlock()
        guard let into else { return false }
        guard let line = capturesItself(sendUID: into, captures: [(config.name, uid)],
                                        lookup: lookup).first else { return false }
        lock.lock()
        let first = said.insert(config.id).inserted
        let say = onRefused
        lock.unlock()
        if first { say?(line) }
        return true
    }

    // ------------------------------------------------------------- live ---

    static func liveCard(_ uid: String) -> Card? {
        guard let id = AudioDevices.deviceID(forUID: uid),
              let info = AudioDevices.info(for: id) else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport) != noErr {
            transport = kAudioDeviceTransportTypeUnknown
        }
        var parts: [String] = []
        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyFullSubDeviceList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(id, &listAddr) {
            var list: CFArray?
            var listSize = UInt32(MemoryLayout<CFArray?>.size)
            let status = withUnsafeMutablePointer(to: &list) { ptr -> OSStatus in
                AudioObjectGetPropertyData(id, &listAddr, 0, nil, &listSize, ptr)
            }
            if status == noErr, let list, let uids = list as? [String] { parts = uids }
        }
        return Card(uid: uid, name: info.name, transport: transport, parts: parts)
    }
}
