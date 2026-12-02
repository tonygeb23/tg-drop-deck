// Other audio on the air with you.
//
// Two kinds, and they look the same once they are running: a sound card or a
// cable, which is a co-host's microphone or a hardware mixer, and ONE PROGRAM,
// captured straight from it with no cable in the middle and nothing to install.
//
// Your screen reader is in that list. VoiceOver is an ordinary audio process as
// far as Core Audio is concerned, so a demonstration or a tutorial goes out the
// way any other program does. The tap is created with muteBehavior .unmuted on
// purpose: the presenter goes on hearing VoiceOver in their own ears while it
// also goes to air, and muting it locally the moment the encoder started
// reading would be catastrophic for a blind presenter.
//
// Extra sources are never processed and never ducked. Both of those belong to
// the microphone.

import Foundation
import AudioToolbox
import CoreAudio

// ------------------------------------------------------------- what it is ---

struct SourceConfig {
    var id: String = UUID().uuidString
    var name: String = "Source"
    /// "device" or "process".
    var kind: String = "device"
    var deviceUID: String?
    var bundleID: String?
    var channel: MicChannel = .mix
    var gainDB: Float = 0
    var onAir: Bool = true
    var monitor: Bool = false
    var muted: Bool = false
    /// How far this source is held back, in milliseconds. Darrell, a listener,
    /// 10 September 2026, on a capture card: "in obs, we can adjust the offset
    /// for the source, so it does not lag as much." Zero is the default and
    /// costs nothing at all. See `DelayLine`.
    var delayMS: Double = 0
    /// What a source row holds that this build does not know: Windows'
    /// `device_name`, `device_hostapi` and `program` among them. Written back
    /// as it came, so a Mac save never takes a Windows source's input away
    /// (board audit, item 8). `kind` is kept exactly as read for the same
    /// reason, Windows' "program" included.
    var unknown: [String: Any] = [:]

    var isProcess: Bool { kind == "process" }

    static let knownKeys: Set<String> = [
        "id", "name", "kind", "device_uid", "bundle_id", "channel", "gain_db",
        "on_air", "monitor", "muted", "delay_ms",
    ]

    func toDict() -> [String: Any] {
        unknown.merging([
            "id": id, "name": name, "kind": kind,
            "device_uid": deviceUID as Any? ?? NSNull(),
            "bundle_id": bundleID as Any? ?? NSNull(),
            "channel": channel.rawValue,
            "gain_db": Double(gainDB),
            "on_air": onAir, "monitor": monitor, "muted": muted,
            // The Windows spelling, because a board moves between the copies.
            "delay_ms": delayMS,
        ]) { _, mine in mine }
    }

    static func fromDict(_ d: [String: Any]) -> SourceConfig? {
        var c = SourceConfig()
        c.unknown = d.filter { !knownKeys.contains($0.key) }
        c.id = d["id"] as? String ?? UUID().uuidString
        c.name = d["name"] as? String ?? "Source"
        c.kind = d["kind"] as? String ?? "device"
        c.deviceUID = d["device_uid"] as? String
        c.bundleID = d["bundle_id"] as? String
        if let ch = d["channel"] as? String, let parsed = MicChannel(rawValue: ch) {
            c.channel = parsed
        }
        c.gainDB = Float(d["gain_db"] as? Double ?? 0)
        c.onAir = d["on_air"] as? Bool ?? true
        c.monitor = d["monitor"] as? Bool ?? false
        c.muted = d["muted"] as? Bool ?? false
        // Clamped on the way in, the same as every other board number, because
        // a source file from anywhere may carry anything and this one ends up
        // as an allocation.
        let delay = d["delay_ms"] as? Double ?? 0
        c.delayMS = delay.isFinite ? min(Double(C.maxSourceDelayMS), max(0, delay)) : 0
        return c
    }
}

// ------------------------------------------------------ holding one back ---

/// Holds a source back by a fixed number of frames.
///
/// Darrell, a listener, 10 September 2026: "when using external audio sources,
/// there is some lag there. For example, I would stream my capture card as an
/// audio or video source for game audio. In obs, we can adjust the offset for
/// the source, so it does not lag as much. Could this be done in drop deck?"
///
/// Yes, and this is it. A capture card, a console, a games call over a cable:
/// each arrives whenever its own hardware gets round to it, and nothing in the
/// world lines them up for you.
///
/// **What this can and cannot do, said plainly because the panel has to say it
/// too.** It can only ever make a source LATER. Nothing can make live audio
/// arrive earlier than it does, so a source that is running behind is corrected
/// by delaying everything it is out with, not by delaying it. That is also how
/// OBS works and it surprises everybody once.
///
/// One line per source rather than one per tap, which is the one place this
/// differs from the Windows copy and is better rather than merely different.
/// There the delay sits on the READ side, so what you hear and what goes out
/// need a line each; here both rings are filled from a single block on the way
/// in, so one line ahead of the push delays both by exactly the same amount and
/// cannot drift.
///
/// It is a circular buffer of the delay's own length, swapped a frame at a
/// time: what comes out is what went in that many frames ago. **Nothing here
/// allocates and nothing here can block**, because it runs inside a capture
/// callback, which is why it is not the "concatenate and slice" shape the
/// Windows copy can afford in numpy. The first version of this file was that
/// shape and it allocated two arrays per block.
final class DelayLine {

    private var frames = 0
    private var held: UnsafeMutablePointer<Float>
    private var capacity = 2
    private var position = 0

    init() {
        held = .allocate(capacity: capacity)
        held.update(repeating: 0, count: capacity)
    }

    deinit { held.deallocate() }

    var heldFrames: Int { frames }

    /// How long the delay is. Allocation happens HERE, on the settings thread,
    /// and never on the audio one.
    func set(frames wanted: Int) {
        let want = max(0, wanted)
        if want == frames { return }
        frames = want
        let need = max(2, want * 2)
        if need > capacity {
            held.deallocate()
            capacity = need
            held = .allocate(capacity: capacity)
        }
        // Start again rather than stretch what is held: a delay changed mid
        // show is somebody lining a source up by ear, and a click while they
        // do it is better than an answer that keeps sliding.
        held.update(repeating: 0, count: capacity)
        position = 0
    }

    /// Delay `count` frames of interleaved stereo, in place.
    func feed(_ block: UnsafeMutablePointer<Float>, frames count: Int) {
        guard frames > 0, count > 0 else { return }
        let ring = frames * 2
        var p = position
        var i = 0
        let n = count * 2
        while i < n {
            let left = held[p]
            let right = held[p + 1]
            held[p] = block[i]
            held[p + 1] = block[i + 1]
            block[i] = left
            block[i + 1] = right
            p += 2
            if p >= ring { p = 0 }
            i += 2
        }
        position = p
    }
}

protocol RunningSource: AnyObject {
    var config: SourceConfig { get set }
    var isRunning: Bool { get }
    var lastError: String? { get }
    var peak: Float { get }
    @discardableResult func start(outputRate: Double) -> Bool
    func stop()
    /// Stopped for good: taken out of the show. A start that was already on
    /// its way, on the sources' work queue, opens nothing after this.
    func retire()
    func readAir(frames: Int, into out: UnsafeMutablePointer<Float>)
    func readMonitor(frames: Int, into out: UnsafeMutablePointer<Float>)
}

extension RunningSource {
    func retire() { stop() }
}

/// Everything both kinds share: gain, channel choice, rate conversion and the
/// two rings.
class BaseSource: RunningSource {
    var config: SourceConfig
    private(set) var lastError: String?
    private(set) var peak: Float = 0
    /// How much audio has actually arrived from the capture, and how loud the
    /// loudest of it was. Only for the diagnostics: it separates "nothing is
    /// arriving" from "it arrives and then does not survive the way here",
    /// which look identical from the far end and have nothing in common.
    private(set) var framesIn = 0
    private(set) var peakIn: Float = 0
    /// Whether the two channels have ever differed. A program folded to mono
    /// puts the same number in both ears for ever, and that is invisible from
    /// a level meter, which is how a stereo mix went out flat without anybody
    /// being able to point at where.
    private(set) var sawStereo = false
    var isRunning: Bool { false }

    let monitorRing = AudioRing(frames: C.micRingFrames)
    let airRing = AudioRing(frames: C.micRingFrames)
    /// The main output's rate, which both rings are read at. Setting it
    /// re-rates and empties them, so a source never primes against the last
    /// card's numbers. See `setOutputRate`.
    var outputRate: Double = C.defaultSampleRate {
        didSet { monitorRing.clear(rate: outputRate); airRing.clear(rate: outputRate) }
    }
    /// The fill both rings keep. A sound card's is a microphone's; a captured
    /// program overrides it. Windows 4.0.1.
    var ringMargin: Double { C.ringMarginSeconds }
    var resampler: RTResampler?
    /// One line, ahead of BOTH rings. See `DelayLine` for why that is one and
    /// not two. It is resized here, on the settings thread, and never inside
    /// the capture callback.
    let delayLine = DelayLine()

    var stereo: UnsafeMutablePointer<Float>
    var resampled: UnsafeMutablePointer<Float>
    var capacity = 8192

    init(config: SourceConfig) {
        self.config = config
        stereo = .allocate(capacity: capacity * 2)
        resampled = .allocate(capacity: capacity * 4)
        monitorRing.marginSeconds = ringMargin
        airRing.marginSeconds = ringMargin
    }

    deinit { stereo.deallocate(); resampled.deallocate() }

    func setError(_ message: String?) { lastError = message }

    /// Held across every start and stop (audit 2, finding 5). Starts run on
    /// the window's source queue and stops on the main thread, and a program
    /// capture's tap and aggregate device were changed from both with nothing
    /// between them, which can leak a tap or destroy one twice. Recursive,
    /// because `retire` stops inside it.
    let lifecycle = NSRecursiveLock()
    /// Taken out of the show. A start refuses once this is set.
    private(set) var retired = false

    func retire() {
        lifecycle.lock(); defer { lifecycle.unlock() }
        retired = true
        stop()
    }

    /// Start the arriving-audio meter again, for a fresh look at a source.
    func resetMeter() { framesIn = 0; peakIn = 0; sawStereo = false }

    /// Line the delay up with the rate this source is really running at.
    /// Called after `start`, because that is where `outputRate` is settled.
    func syncDelay() {
        let ms = min(Double(C.maxSourceDelayMS), max(0, config.delayMS))
        delayLine.set(frames: Int((ms / 1000.0) * outputRate))
    }

    /// How the incoming channels are folded down to the two that go out.
    ///
    /// The board's choice, for a device: a microphone on one leg of a stereo
    /// interface has to be mixed or picked, and "both, mixed together" is the
    /// right default for one. A captured PROGRAM overrides it, because there
    /// is nothing to choose: see `ProcessSource`.
    /// A source never picks a side: "voice" is the plain average, as Windows'
    /// sources do it, and the board keeps the word it read.
    var foldChannel: MicChannel { config.channel == .voice ? .mix : config.channel }

    func grow(_ frames: Int) {
        guard frames > capacity else { return }
        stereo.deallocate(); resampled.deallocate()
        capacity = frames * 2
        stereo = .allocate(capacity: capacity * 2)
        resampled = .allocate(capacity: capacity * 4)
    }

    /// Common tail of both capture paths.
    func deliver(_ raw: UnsafePointer<Float>, frames: Int, channels: UInt32,
                 captureRate: Double) {
        grow(frames)
        let gain = config.muted ? 0 : dbToGain(config.gainDB)
        peak = foldToStereo(raw, frames: frames, channels: channels,
                            channel: foldChannel, gain: gain, into: stereo)
        framesIn += frames
        peakIn = max(peakIn, peak)
        // Sampled rather than every frame: this runs in the audio callback and
        // one difference anywhere is the whole answer.
        if !sawStereo {
            var i = 0
            while i < frames {
                if stereo[i * 2] != stereo[i * 2 + 1] { sawStereo = true; break }
                i += 64
            }
        }

        var out = stereo
        var count = frames
        if abs(captureRate - outputRate) > 0.5 {
            if resampler == nil {
                resampler = RTResampler(from: captureRate, to: outputRate)
            }
            resampler?.set(from: captureRate, to: outputRate)
            let produced = resampler!.convert(stereo, frames: frames,
                                              into: resampled, capacity: capacity * 2)
            guard produced > 0 else { return }
            out = resampled
            count = produced
        }
        // Held back, if the user has lined this source up against the others.
        // Ahead of both rings, so what is heard and what goes out are late by
        // exactly the same amount and can never drift apart.
        delayLine.feed(out, frames: count)

        // An extra source is never processed and never ducked: both of those
        // belong to the microphone.
        if config.monitor { monitorRing.push(out, count: count) }
        if config.onAir { airRing.push(out, count: count) }
    }

    @discardableResult func start(outputRate: Double) -> Bool { false }
    func stop() {}

    func readAir(frames: Int, into out: UnsafeMutablePointer<Float>) {
        guard isRunning, config.onAir, !config.muted else {
            airRing.forget()
            out.update(repeating: 0, count: frames * 2)
            return
        }
        airRing.pull(out, count: frames)
    }

    func readMonitor(frames: Int, into out: UnsafeMutablePointer<Float>) {
        guard isRunning, config.monitor, !config.muted else {
            monitorRing.forget()
            out.update(repeating: 0, count: frames * 2)
            return
        }
        monitorRing.pull(out, count: frames)
    }
}

// ------------------------------------------------------ a card or a cable ---

final class DeviceSource: BaseSource {
    private let input = InputUnit()
    override var isRunning: Bool { input.isOpen }

    override init(config: SourceConfig) {
        super.init(config: config)
        input.onCapture = { [weak self] raw, frames, channels in
            guard let self else { return }
            self.deliver(raw, frames: frames, channels: channels,
                         captureRate: self.input.captureRate)
        }
    }

    @discardableResult
    override func start(outputRate: Double) -> Bool {
        lifecycle.lock(); defer { lifecycle.unlock() }
        guard !retired else { return false }
        guard !isRunning else { return true }
        self.outputRate = outputRate
        // A named device that is not there is a failure, NOT a reason to open
        // the built in microphone instead. The layer below falls back to the
        // default input, which is right for the microphone and wrong here: a
        // source set to a mixer on a desk would quietly become the laptop lid,
        // sound perfectly healthy, and put the wrong thing on the air. Windows
        // refuses the same way, with the same words.
        // **No input chosen opens nothing** (Windows 4.0.1, NO_INPUT_CHOSEN).
        // The layer below opens the default input for a nil device, which is
        // the microphone, so a board with an unfinished source, or any
        // source written on Windows (it names its card by name, not by a
        // Core Audio UID, or captures a Windows program), opened the
        // microphone the moment it was opened, with no key pressed.
        guard config.kind == "device", !(config.deviceUID ?? "").isEmpty else {
            setError(SourceGroup.noInputChosen)
            return false
        }
        if let uid = config.deviceUID, !uid.isEmpty,
           AudioDevices.deviceID(forUID: uid) == nil {
            setError("\(AudioDevices.name(forUID: uid) ?? "That device") is not plugged in")
            return false
        }
        // On the far end of the cable the show is being sent into, it would put
        // the show back into itself. Asked before anything opens; see LoopGuard.
        if LoopGuard.refuses(config) {
            setError(LoopGuard.refusedError)
            return false
        }
        guard input.open(deviceUID: config.deviceUID) else {
            setError(input.lastError)
            return false
        }
        setError(nil)
        resampler = nil
        monitorRing.clear(); airRing.clear()
        return true
    }

    override func stop() {
        lifecycle.lock(); defer { lifecycle.unlock() }
        input.close()
        monitorRing.clear(); airRing.clear()
    }
}

// ---------------------------------------------------------- one program ---

/// One program that could be put on the air.
///
/// `isPlaying` means it is making a noise this second. `isKnownToCoreAudio`
/// means Core Audio has an object for it, which on macOS 25 and earlier is what
/// a tap needs; from macOS 26 a tap is described by bundle id and a program that
/// has not made a sound yet can still be chosen.
struct AudioProcessInfo {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String
    let name: String
    let isPlaying: Bool
    var isKnownToCoreAudio: Bool = true
}

enum AudioProcesses {

    static func all() -> [AudioProcessInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &addr, 0, nil, &size) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &addr, 0, nil, &size, &ids) == noErr else { return [] }

        var out: [AudioProcessInfo] = []
        for id in ids {
            guard let bundle = string(id, kAudioProcessPropertyBundleID), !bundle.isEmpty
            else { continue }
            let pid = integer(id, kAudioProcessPropertyPID) ?? 0
            let playing = (integer(id, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0
            out.append(AudioProcessInfo(objectID: id, pid: pid_t(pid),
                                        bundleID: bundle,
                                        name: friendlyName(bundle: bundle, pid: pid_t(pid)),
                                        isPlaying: playing))
        }
        // AND EVERY OTHER PROGRAM THAT IS RUNNING.
        //
        // Core Audio's process list only holds programs that have already
        // opened audio. Spotify sitting there paused, or just launched, is not
        // in it, and the first report of this was exactly that: "when adding a
        // source to a broadcast Spotify does not show up in the list". From
        // macOS 26 the tap is described by bundle id, so a program can be
        // chosen before it has made a sound and the tap picks it up when it
        // does. Anything already found above wins, because that entry carries
        // the object id an older macOS needs.
        let known = Set(out.map(\.bundleID))
        for app in NSRunningApplicationShim.running() where !known.contains(app.bundleID) {
            out.append(AudioProcessInfo(objectID: 0, pid: app.pid,
                                        bundleID: app.bundleID, name: app.name,
                                        isPlaying: false, isKnownToCoreAudio: false))
        }

        // A program that is making a noise right now is the one somebody is
        // looking for, so those come first, then everything Core Audio already
        // knows, then the rest of what is running, each set by name.
        func rank(_ p: AudioProcessInfo) -> Int {
            p.isPlaying ? 0 : (p.isKnownToCoreAudio ? 1 : 2)
        }
        return out.sorted {
            rank($0) != rank($1) ? rank($0) < rank($1)
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    static func find(bundleID: String) -> AudioProcessInfo? {
        all().first { $0.bundleID == bundleID }
    }

    private static func friendlyName(bundle: String, pid: pid_t) -> String {
        if let app = NSRunningApplicationShim.name(forPID: pid), !app.isEmpty { return app }
        // The last component of a bundle id is a decent fallback and is what
        // somebody would recognise: com.apple.VoiceOver becomes VoiceOver.
        return bundle.components(separatedBy: ".").last ?? bundle
    }

    private static func string(_ id: AudioObjectID,
                               _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr -> OSStatus in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let v = value else { return nil }
        return v as String
    }

    private static func integer(_ id: AudioObjectID,
                                _ selector: AudioObjectPropertySelector) -> Int? {
        var addr = AudioObjectPropertyAddress(mSelector: selector,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Int32 = 0
        var size = UInt32(MemoryLayout<Int32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr
        else { return nil }
        return Int(value)
    }
}

/// A tiny shim so this file does not have to import AppKit.
enum NSRunningApplicationShim {
    static var lookup: ((pid_t) -> String?)?
    static func name(forPID pid: pid_t) -> String? { lookup?(pid) }

    /// Every program running right now that could plausibly make a noise.
    /// Set by the window; empty until it is, which is what the self test sees.
    static var runningApps: (() -> [(pid: pid_t, bundleID: String, name: String)])?
    static func running() -> [(pid: pid_t, bundleID: String, name: String)] {
        runningApps?() ?? []
    }
}

/// One program's audio, captured with a Core Audio process tap.
///
/// This is the direct equivalent of the Windows WASAPI application loopback,
/// and it is better in one way that matters here: macOS 26 lets the tap be
/// described by BUNDLE ID and restore itself when the program is restarted, so
/// a tap on VoiceOver survives VoiceOver being relaunched mid show. Without
/// that the tap would quietly go dead and nothing would say so.
final class ProcessSource: BaseSource {

    private var tapID: AudioObjectID = 0
    private var aggregateID: AudioDeviceID = 0
    private var ioProc: AudioDeviceIOProcID?
    private var running = false
    private var captureRate: Double = C.defaultSampleRate

    override var isRunning: Bool { running }

    /// **A captured program is always kept in stereo.**
    ///
    /// The tap is a stereo mixdown of that program's own output, so the two
    /// channels are already exactly what the program is playing. Folding them
    /// together would throw away half of a stereo mix for no reason, and there
    /// is no microphone-on-one-leg case here to fold for.
    ///
    /// This is also what Windows does, though it arrives there by accident:
    /// its channel setting is only ever applied to a device, because a program
    /// source uses `ProcessCapture`, which has no channel attribute at all.
    /// The Mac applied the board's channel to both, and the board's default is
    /// "both, mixed together", so **every captured program went out in mono**
    /// while the panel would not even let you change it: the channel popup is
    /// disabled for a program, correctly, because the setting does not apply.
    /// Reported by Tony: Logic Pro arrived on YouTube in mono.
    override var foldChannel: MicChannel { .stereo }

    /// **A program's ring keeps 30 ms, not 5** (Windows 4.0.1). Its delay is
    /// heard by nobody live, and a game keeps its capture thread waiting for
    /// longer than 5 ms: simulated, 36 splices and half a hole a minute at
    /// 5 ms, none at 30. A splice on game music is a tick.
    override var ringMargin: Double { C.programRingMarginSeconds }

    /// How a tap is asked for. **The only place it is built**, because getting
    /// this wrong is silent.
    ///
    /// It MUST use one of the initialisers that takes the processes up front.
    /// A plain `CATapDescription()` with the processes or the bundle ids set
    /// afterwards is refused without saying so: Core Audio returns noErr and
    /// hands back tap object 0, nothing is captured, and every layer above
    /// goes on reporting the source as on the air. That is not documented
    /// anywhere. It is measured, on the machine in front of you, by
    /// `--tap-probe`, which builds every form and reports which ones make a
    /// tap and which ones actually carry sound:
    ///
    ///     init(stereoMixdownOfProcesses:)                  tap, sound
    ///     init(stereoMixdownOfProcesses:) + bundleIDs      tap, sound
    ///     init(stereoMixdownOfProcesses: []) + bundleIDs   tap, sound
    ///     CATapDescription() then set bundleIDs            NO TAP
    ///     CATapDescription() then set processes            NO TAP
    ///
    /// Do not shorten this to the plain initialiser. It is the reason two
    /// sources that were on the air went out as silence.
    @available(macOS 14.2, *)
    static func describeTap(bundle: String, sourceName: String,
                            processes: [AudioObjectID]) -> CATapDescription {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.name = "\(C.appName) tap for \(sourceName)"
        description.isPrivate = true
        // The presenter goes on hearing the program in their own ears while it
        // also goes to air. Muting it locally would be catastrophic when the
        // program is the screen reader.
        description.muteBehavior = .unmuted
        if #available(macOS 26.0, *) {
            // From macOS 26 the tap can also name the program by bundle id,
            // which is what lets a program be chosen before it has ever made a
            // sound, and what lets the tap pick the program up again when it
            // restarts. VoiceOver does get restarted.
            description.bundleIDs = [bundle]
            description.isProcessRestoreEnabled = true
        }
        return description
    }

    @discardableResult
    override func start(outputRate: Double) -> Bool {
        lifecycle.lock(); defer { lifecycle.unlock() }
        guard !retired else { return false }
        guard !running else { return true }
        guard #available(macOS 14.2, *) else {
            setError("Capturing one program's audio needs macOS 14.2 or later")
            return false
        }
        guard let bundle = config.bundleID, !bundle.isEmpty else {
            setError("No program chosen")
            return false
        }
        self.outputRate = outputRate

        // The tap MUST be built with one of the initialisers that takes the
        // processes up front. A plain CATapDescription() with the processes or
        // the bundle ids set afterwards is silently refused: Core Audio returns
        // noErr and hands back tap object 0, so nothing is captured and nothing
        // says why. That is not documented anywhere. It is measured, on this
        // machine, by `--tap-probe`, which builds every form and reports which
        // ones make a tap and which ones actually carry sound:
        //
        //   init(stereoMixdownOfProcesses:)                  tap, sound
        //   init(stereoMixdownOfProcesses:) + bundleIDs      tap, sound
        //   init(stereoMixdownOfProcesses: []) + bundleIDs   tap, sound
        //   CATapDescription() then set bundleIDs            NO TAP
        //   CATapDescription() then set processes            NO TAP
        //
        // Do not shorten this to the plain initialiser. It is the reason two
        // sources that were on the air went out as silence.
        let known = AudioProcesses.find(bundleID: bundle)
        // objectID 0 means the program is running but has never opened audio,
        // so Core Audio has no object for it yet and there is nothing to pass.
        let ids: [AudioObjectID] = (known?.objectID).flatMap { $0 == 0 ? nil : [$0] } ?? []
        if #unavailable(macOS 26.0), ids.isEmpty {
            setError("\(config.name) has not played any audio yet. Play something in it, "
                     + "then switch this source off and on again.")
            return false
        }
        let description = ProcessSource.describeTap(bundle: bundle, sourceName: config.name,
                                                    processes: ids)

        var tap: AudioObjectID = 0
        let status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr, tap != 0 else {
            setError(status == kAudioHardwareIllegalOperationError
                     ? "macOS refused to capture that program. Allow \(C.appName) under "
                       + "Privacy and Security, Screen and System Audio Recording."
                     : status == noErr
                       ? "macOS would not capture \(config.name) and gave no reason."
                       : "That program's audio could not be captured (\(status))")
            return false
        }
        tapID = tap

        guard let uid = tapUID(tap) else {
            AudioHardwareDestroyProcessTap(tap)
            tapID = 0
            setError("The capture was created but could not be read")
            return false
        }

        // The tap is read through a private aggregate device, which is the only
        // way Core Audio offers to get at one.
        // The name has to be unique for THIS capture, not just for this source.
        // A fixed name collides with the same source in a second copy of the
        // app, and with one left behind by a copy that was force quit, and Core
        // Audio answers that collision with kAudioHardwareIllegalOperationError
        // and no explanation. The source then reports "it did not start" and
        // the program goes out as silence, which is the same ending as the tap
        // fault this replaced and just as hard to see.
        let aggregateUID = "app.tgstudios.dropdeck.tap.\(config.id).\(UUID().uuidString)"
        let description2: [String: Any] = [
            kAudioAggregateDeviceNameKey: "\(C.appName) \(config.name)",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: uid]],
        ]
        var aggregate: AudioDeviceID = 0
        let created = AudioHardwareCreateAggregateDevice(description2 as CFDictionary, &aggregate)
        guard created == noErr, aggregate != 0 else {
            AudioHardwareDestroyProcessTap(tap)
            tapID = 0
            setError(created == kAudioHardwareIllegalOperationError
                     ? "macOS would not make a capture device for \(config.name). "
                       + "Another copy of \(C.appName) may already be capturing it."
                     : "The capture device could not be made (\(created))")
            return false
        }
        aggregateID = aggregate
        captureRate = AudioDevices.nominalRate(aggregate) ?? outputRate

        var proc: AudioDeviceIOProcID?
        let attached = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) {
            [weak self] _, inInputData, _, _, _ in
            guard let self else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(
                UnsafeMutablePointer(mutating: inInputData))
            guard let first = buffers.first,
                  let data = first.mData?.assumingMemoryBound(to: Float.self)
            else { return }
            let channels = first.mNumberChannels
            let frames = channels > 0
                ? Int(first.mDataByteSize) / (4 * Int(channels)) : 0
            guard frames > 0 else { return }
            self.deliver(data, frames: frames, channels: channels,
                         captureRate: self.captureRate)
        }
        guard attached == noErr, let proc else {
            cleanUp()
            setError("The capture could not be started (\(attached))")
            return false
        }
        ioProc = proc
        guard AudioDeviceStart(aggregate, proc) == noErr else {
            cleanUp()
            setError("The capture would not start")
            return false
        }
        running = true
        setError(nil)
        resampler = nil
        monitorRing.clear(); airRing.clear()
        return true
    }

    private func tapUID(_ tap: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr -> OSStatus in
            AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let v = value else { return nil }
        return v as String
    }

    private func cleanUp() {
        if aggregateID != 0 {
            if let proc = ioProc {
                AudioDeviceStop(aggregateID, proc)
                AudioDeviceDestroyIOProcID(aggregateID, proc)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != 0, #available(macOS 14.2, *) {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioProc = nil
        aggregateID = 0
        tapID = 0
        running = false
    }

    override func stop() {
        lifecycle.lock(); defer { lifecycle.unlock() }
        cleanUp()
        monitorRing.clear(); airRing.clear()
    }
}

// --------------------------------------------------------------- the sum ---

/// The microphone and every extra source, summed for the programme.
///
/// Only the primary mixer reads this. Every mixer reading it would take the
/// same audio away from each other and the voice would arrive in pieces.
final class SourceGroup: AudioSource {

    var mic: MicInput?
    private(set) var sources: [RunningSource] = []
    /// Members that are not the user's sources and are heard rather than sent.
    /// Today that is the send's confidence feed, and the reason it is a member
    /// here rather than anything cleverer is that this class already sums
    /// `readMonitor` into what the presenter hears and `readAir` into what goes
    /// out. A member answering silence to the second one is heard and never
    /// sent, which is what makes hearing the send unable to put the send inside
    /// itself. See `Confidence`.
    var extras: [RunningSource] = []
    /// While one source is soloed everything else is silent, which is the
    /// fastest way to find out what a noise is mid link.
    var soloed: String?

    /// What `lastError` holds for a sound card source with no input chosen.
    /// Its own value, so it can be said as THAT rather than "would not open".
    static let noInputChosen = "no input chosen"

    /// The wanted sources that are off because no input is chosen, by name.
    var unchosen: [String] {
        all.filter { ($0.config.onAir || $0.config.monitor) && !$0.isRunning
                     && $0.lastError == SourceGroup.noInputChosen }
           .map { $0.config.name }
    }

    private var scratch: UnsafeMutablePointer<Float>
    private var capacity = 8192
    private let lock = NSLock()
    /// One rate converter per member that is not at the monitor card's rate.
    /// Touched only by the monitor card's own callback. See
    /// `readMonitor(frames:rate:into:)`.
    private var adapters: [ObjectIdentifier: RateAdapter] = [:]
    private var monitorBlocks = 0

    init() { scratch = .allocate(capacity: capacity * 2) }
    deinit { scratch.deallocate() }

    @discardableResult
    func replace(with configs: [SourceConfig], outputRate: Double) -> [String] {
        stopAll()
        lock.lock()
        sources = configs.map { config -> RunningSource in
            config.isProcess ? ProcessSource(config: config) : DeviceSource(config: config)
        }
        let list = sources
        lock.unlock()
        for source in list {
            source.start(outputRate: outputRate)
            (source as? BaseSource)?.syncDelay()
        }
        return trouble
    }

    /// The wanted sources that are not actually running, each with its reason.
    ///
    /// **Nothing else in the app noticed that a source had failed.** Two
    /// sources sat there marked on air, reading as on air, and went out as
    /// silence, because the only place that ever looked was the sources panel
    /// and only on the way out of it. Windows says "These sources would not
    /// open" every time it opens them; this is that list.
    var trouble: [String] {
        all.filter { ($0.config.onAir || $0.config.monitor) && !$0.isRunning }
           .map { source in
               let why = source.lastError ?? "it would not open"
               return "\(source.config.name): \(why)"
           }
    }

    /// Sources that are perfectly healthy and will still be silent.
    ///
    /// From macOS 26 a tap can be made for a program BEFORE that program is
    /// running, and it waits for it. That is the right behaviour, and it is
    /// also a new way for a source to pass every check and send nothing: the
    /// capture is fine, the program simply is not there. Said before going
    /// live rather than discovered afterwards on somebody's phone.
    var waitingForAProgram: [String] {
        all.compactMap { source in
            let c = source.config
            guard c.isProcess, c.onAir, source.isRunning,
                  let bundle = c.bundleID, !bundle.isEmpty,
                  AudioProcesses.find(bundleID: bundle) == nil else { return nil }
            let program = bundle.components(separatedBy: ".").last ?? bundle
            return "\(c.name) is set to capture \(program), which is not running"
        }
    }

    /// Try the ones that are not running again.
    ///
    /// A program can be chosen before it is open, and somebody who starts
    /// Logic after going on air should not have to know to go back into a
    /// dialog. Only the failed ones are touched, so a running capture is never
    /// interrupted by the retry.
    ///
    /// **Called OFF the main thread** (W383-27): opening a capture is a round
    /// trip to coreaudiod and holding the window for it is a frozen
    /// soundboard mid show. `skip` is the programs that have just been opened
    /// again and are being given time to settle, which `MainWindow` starts and
    /// announces itself. A source replaced while it was being started is
    /// stopped again, so nothing is left capturing for nobody.
    func retryFailed(outputRate: Double, skip: Set<String> = []) -> [RunningSource] {
        var cameOn: [RunningSource] = []
        for source in all where !source.isRunning {
            guard source.config.onAir || source.config.monitor else { continue }
            if let bundle = source.config.bundleID, skip.contains(bundle) { continue }
            guard source.start(outputRate: outputRate) else { continue }
            (source as? BaseSource)?.syncDelay()
            if all.contains(where: { $0 === source }) {
                cameOn.append(source)
            } else {
                source.stop()
            }
        }
        return cameOn
    }

    /// The wanted program sources capturing one program, by bundle id.
    func sources(forBundle bundle: String) -> [RunningSource] {
        all.filter { source in
            source.config.isProcess && source.config.bundleID == bundle
                && (source.config.onAir || source.config.monitor)
        }
    }

    /// Put stand-in members in without opening a single device.
    ///
    /// For the self test only, which is why it takes `RunningSource` rather
    /// than a list of configs: the properties worth proving here are about the
    /// SUM, and a real device would make them untestable on a machine with no
    /// sound card in it.
    func useForTesting(_ members: [RunningSource]) {
        lock.lock(); sources = members; lock.unlock()
    }

    /// Take one source out of the show for good: out of the sum, stopped, and
    /// no longer soloed. Returns it, or nil when there is nothing by that id.
    ///
    /// Out of the list BEFORE it is stopped, so the audio thread never reads
    /// a capture that is being torn down underneath it.
    @discardableResult
    func remove(id: String) -> RunningSource? {
        lock.lock()
        guard let at = sources.firstIndex(where: { $0.config.id == id }) else {
            lock.unlock()
            return nil
        }
        let gone = sources.remove(at: at)
        lock.unlock()
        if soloed == id { soloed = nil }
        gone.retire()
        return gone
    }

    /// Remove a source from the running show AND from the board, which is what
    /// Remove in the source control window promises: "It stops going out and
    /// its settings are forgotten."
    ///
    /// **Until 3.8.4 it did only the first half of the first half.** It
    /// stopped the capture, took it off air and said "Removed", and the source
    /// stayed in the list and on the board, so it came straight back at the
    /// next start (in-app reports 36 and 37: FaceTime and TeamTalk that would
    /// not go away). The Sources window, Option Shift S, always worked,
    /// because it rewrites `board.sources` and rebuilds the group; this does
    /// the same two things for one source. Windows' `_remove` does exactly
    /// this pair too.
    @discardableResult
    func forget(id: String, on board: Board) -> Bool {
        let removed = remove(id: id) != nil
        let before = board.sources.count
        board.sources.removeAll { $0.id == id }
        return removed || board.sources.count != before
    }

    func stopAll() {
        lock.lock(); let list = sources; sources = []; lock.unlock()
        for source in list { source.retire() }
    }

    var all: [RunningSource] {
        lock.lock(); defer { lock.unlock() }
        return sources
    }

    func source(id: String) -> RunningSource? {
        all.first { $0.config.id == id }
    }

    private func audible(_ id: String) -> Bool {
        guard let soloed else { return true }
        return soloed == id
    }

    private func grow(_ frames: Int) {
        guard frames > capacity else { return }
        scratch.deallocate()
        capacity = frames * 2
        scratch = .allocate(capacity: capacity * 2)
    }

    /// The programme side: the microphone plus every source that is on air.
    func read(frames: Int, into out: UnsafeMutablePointer<Float>) {
        read(frames: frames, into: out, minus: nil, taken: nil)
    }

    /// The same single read, ALSO writing one named member's own block into
    /// `taken` so a caller can subtract it. This is mix minus.
    ///
    /// Feeding a program back its own audio is how a call gets an echo of
    /// itself, so a send that carries a captured program has to leave that
    /// program out, and **it has to do it off the one read everything else is
    /// already using**. Reading a source drains its ring: a second pass over
    /// the same sources would give each sum half a voice. That is not an
    /// optimisation to undo, it is the only way both sums can be right.
    ///
    /// `taken` is zeroed first and left at zero when the named member is not
    /// here, is silent, or is not named at all, so the caller's subtraction is
    /// a no-op and a mix minus that is not happening cannot look like one that
    /// is. `MainWindow.sendReport` is what says so out loud.
    ///
    /// The member is found by NAME rather than by index, because a source list
    /// gets reordered and an index would quietly start excluding somebody else.
    func read(frames: Int, into out: UnsafeMutablePointer<Float>,
              minus name: String?, taken: UnsafeMutablePointer<Float>?) {
        grow(frames)
        let count = frames * 2
        out.update(repeating: 0, count: count)
        taken?.update(repeating: 0, count: count)

        let members = all
        // Who is being left out is decided BEFORE any audio moves, so the
        // choice cannot change halfway down a block.
        //
        // **A real source is looked for first.** On Windows the microphone
        // label used to win, so somebody with a second microphone on a cable
        // named "My microphone" had the real microphone taken out of the send
        // and that source left in it, which is the exact echo this prevents.
        var minusSource: RunningSource?
        var minusMic = false
        let wanted = (name ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if !wanted.isEmpty {
            minusSource = members.first {
                $0.config.name.trimmingCharacters(in: .whitespaces).lowercased() == wanted
            }
            if minusSource == nil { minusMic = (wanted == SourceGroup.micLabel.lowercased()) }
        }

        if let mic, mic.isOpen, mic.onAir, audible(micDuckKey) {
            mic.readAir(frames: frames, into: scratch)
            for i in 0..<count { out[i] += scratch[i] }
            if minusMic, let taken { for i in 0..<count { taken[i] = scratch[i] } }
        }
        for source in members where audible(source.config.id) {
            source.readAir(frames: frames, into: scratch)
            for i in 0..<count { out[i] += scratch[i] }
            if source === minusSource, let taken {
                for i in 0..<count { taken[i] = scratch[i] }
            }
        }
    }

    /// What the microphone is called when a send is asked to leave it out. The
    /// panel offers this string and the board stores it, so it is one place.
    static let micLabel = "My microphone"

    /// What the presenter hears of all this, which never reaches the stream.
    func readMonitor(frames: Int, into out: UnsafeMutablePointer<Float>) {
        readMonitor(frames: frames, rate: 0, into: out)
    }

    /// What the presenter hears, at the rate of the card they hear it on.
    ///
    /// The microphone and the sources run at the main output's rate and the
    /// confidence feed at the send's, and a monitor card can be at another
    /// rate from both. Read as though they matched, a 48 kHz microphone on
    /// 44.1 kHz headphones came back 1.5 semitones flat and spliced 37 times a
    /// second. So any member at another rate is read at its OWN rate, for
    /// exactly this block's length of time, and converted (`RateAdapter`). A
    /// member at the card's rate, or any member when `rate` is 0, is read
    /// exactly as before. Windows' `SourceGroup.read_at`.
    ///
    /// An adapter is made the first time a member is heard at another rate,
    /// on this callback, which is one allocation per member per card change;
    /// after that nothing here allocates.
    func readMonitor(frames: Int, rate: Double, into out: UnsafeMutablePointer<Float>) {
        grow(frames)
        out.update(repeating: 0, count: frames * 2)
        monitorBlocks &+= 1
        var used = 0
        if let mic, mic.isOpen, mic.monitorWanted, audible(micDuckKey) {
            used += atRate(mic, own: mic.outputRate, frames: frames, rate: rate) {
                mic.readMonitor(frames: $0, into: $1)
            }
            for i in 0..<(frames * 2) { out[i] += scratch[i] }
        }
        for source in all where audible(source.config.id) {
            used += atRate(source, own: SourceGroup.ownRate(source), frames: frames,
                           rate: rate) { source.readMonitor(frames: $0, into: $1) }
            for i in 0..<(frames * 2) { out[i] += scratch[i] }
        }
        // The extras are never soloed away. A confidence feed is the presenter
        // checking what the other end is being handed, and taking it off
        // because they pressed Solo on something is the opposite of useful.
        for extra in extras {
            used += atRate(extra, own: SourceGroup.ownRate(extra), frames: frames,
                           rate: rate) { extra.readMonitor(frames: $0, into: $1) }
            for i in 0..<(frames * 2) { out[i] += scratch[i] }
        }
        // A member that has gone takes its adapter with it. Rare, so the
        // allocation here is not on the ordinary path.
        if adapters.count > used {
            let now = monitorBlocks
            adapters = adapters.filter { $0.value.lastUsed == now && $0.value.member != nil }
        }
    }

    /// One member into `scratch`, converted when its rate is not the card's.
    /// 1 when an adapter was used for it, 0 when it was read as it comes.
    private func atRate(_ member: AnyObject, own: Double, frames: Int, rate: Double,
                        read: (Int, UnsafeMutablePointer<Float>) -> Void) -> Int {
        guard own > 0, rate > 0, abs(own - rate) > 0.5 else {
            read(frames, scratch)
            return 0
        }
        let key = ObjectIdentifier(member)
        var adapter = adapters[key]
        if adapter == nil || adapter!.member !== member
            || adapter!.sourceRate != own || adapter!.rate != rate {
            let made = RateAdapter(sourceRate: own, rate: rate)
            made.member = member
            adapters[key] = made
            adapter = made
        }
        adapter!.lastUsed = monitorBlocks
        adapter!.read(frames: frames, into: scratch, fetch: read)
        return 1
    }

    /// The rate a member is read at, or 0 when it does not say.
    static func ownRate(_ member: RunningSource) -> Double {
        if let source = member as? BaseSource { return source.outputRate }
        if let confidence = member as? Confidence { return confidence.outputRate }
        return 0
    }
}

/// What is said when a captured program closes and comes back (W383-27), in
/// Windows' words (`ui._watch_program_sources`).
enum ProgramWords {

    /// Whether the source is simply named after its program, so a sentence
    /// need not say the same word twice.
    static func own(program: String, sourceName: String) -> Bool {
        sourceName.trimmingCharacters(in: .whitespaces).lowercased()
            == program.trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func closed(program: String, sourceName: String) -> String {
        own(program: program, sourceName: sourceName)
            ? "\(program) closed, so it is silent until it opens again"
            : "\(program) closed, so \(sourceName) is silent until it opens again"
    }

    static func back(program: String, sourceName: String) -> String {
        own(program: program, sourceName: sourceName)
            ? "\(program) is back"
            : "\(program) is back, so \(sourceName) is on again"
    }

    /// The retry's line. **"On the air" only for what is on the air** (N5):
    /// a source you only hear yourself is not on the air, and it used to be
    /// called so.
    static func cameOn(onAir: [String], monitored: [String]) -> [String] {
        var lines: [String] = []
        if !onAir.isEmpty {
            lines.append(onAir.count == 1 ? "\(onAir[0]) is on the air now"
                         : "\(onAir.joined(separator: ", ")) are on the air now")
        }
        if !monitored.isEmpty {
            lines.append(monitored.count == 1
                ? "\(monitored[0]) is running now, in your ears only"
                : "\(monitored.joined(separator: ", ")) are running now, in your ears only")
        }
        return lines
    }

    /// **Below macOS 26 a capture of a program that has quit is stopped**, so
    /// the retry can start a new one on the new process. It used to stay
    /// "running" on the dead process and was never retried, so the program
    /// went out as silence while passing every check. From macOS 26 the tap
    /// names the program by bundle id and restores itself, so it is left alone.
    static func stopWhenProgramQuits(macOS26: Bool) -> Bool { !macOS26 }
}

/// The monitor half, handed to the mixer separately so the two sums cannot be
/// confused with each other.
final class SourceMonitor: AudioSource {
    private let group: SourceGroup
    init(_ group: SourceGroup) { self.group = group }
    func read(frames: Int, into out: UnsafeMutablePointer<Float>) {
        group.readMonitor(frames: frames, into: out)
    }
    /// At the rate of the card reading it. See `SourceGroup.readMonitor(frames:rate:into:)`.
    func read(frames: Int, rate: Double, into out: UnsafeMutablePointer<Float>) {
        group.readMonitor(frames: frames, rate: rate, into: out)
    }
}
