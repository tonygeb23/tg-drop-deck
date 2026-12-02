// The microphone: capture, gain, processing, monitoring and ducking.
//
// Two rules from the Windows copy, and neither is negotiable:
//
//   THE MICROPHONE DUCKS BY BEING OPEN, not by level and not through a gate.
//   Opening it puts a flag on the shared DuckBus and closing it takes the flag
//   off, which is why it ducks a bed playing out of a different sound card. A
//   gate that opens on your voice clips the first syllable of every sentence;
//   one that hangs open ducks the bed when you cough.
//
//   NOTHING OPENS A MICROPHONE EXCEPT A KEYPRESS. Not startup, not loading a
//   board. The device, the gain and whether monitoring is wanted are saved;
//   whether it was ON is deliberately not, and there is a test that says so.

import Foundation

// The ring both taps use is `AudioRing`, in AudioRing.swift: a port of
// Windows' `micinput._Ring`, with the fill target that keeps two clocks apart.

/// What is taken off an input with more than one channel.
///
/// The first four fold to mono and put the same signal in both ears, which is
/// what a microphone wants: a mono voice panned anywhere but the middle is a
/// voice half the audience hears quietly. `stereo` is the one that does not,
/// and it exists because a microphone input is not always a microphone. A
/// loopback device carrying a whole programme, a desk feed or a mixer's main
/// out is stereo, and folding it was throwing the image away: "if I use a
/// loopback device as my microphone input and have it set to capture both
/// channels the audio comes out in mono".
///
/// `voice` is Windows 4.0.0's "the side with a voice on it" (`SidePicker`), the
/// default for a new board; `mix` is the plain average, always.
enum MicChannel: String, CaseIterable {
    case voice, mix, left, right, stereo
    var label: String {
        switch self {
        case .voice: return "Both, the side with a voice on it"
        case .mix: return "Both, always mixed"
        case .left: return "Left only"
        case .right: return "Right only"
        case .stereo: return "Keep it in stereo (a loopback, desk or mixer feed)"
        }
    }
    /// Said out loud when it changes, where the full label is too long.
    var spoken: String {
        switch self {
        case .voice: return "the side with a voice on it"
        case .mix: return "both channels mixed to mono"
        case .left: return "the left channel only"
        case .right: return "the right channel only"
        case .stereo: return "left and right kept apart, in stereo"
        }
    }
}

/// The key the microphone publishes its duck under.
let micDuckKey = "microphone"

final class MicInput {

    var isOpen: Bool { input.isOpen }
    private(set) var lastError: String?
    var deviceUID: String? { input.deviceUID }
    var deviceName: String? { input.deviceName }
    /// What the opening really got back, for the sentence and for feedback.
    var lastStatus: OSStatus? { input.lastStatus }
    /// Which opening this is, and what has arrived since it (W383-10).
    var openings: Int { input.openings }
    var blocksSeen: Int { input.blocksSeen }
    var signalSeen: Bool { input.signalSeen }
    var failedReads: Int { input.failedReads }
    var lastReadStatus: OSStatus { input.lastReadStatus }

    var gainDB: Float = C.defaultMicGainDB
    var channel: MicChannel = .mix
    /// A tap switched off is forgotten, so switching it back on primes afresh
    /// rather than playing what was left in it. Windows' `_forget`.
    var monitorWanted = false { didSet { if !monitorWanted { monitorRing.forget() } } }
    var onAir = true { didSet { if !onAir { airRing.forget() } } }
    /// Listen for the voice, for "Duck further while I am talking". Set from
    /// the board's `talkDuck`. See `TalkDetector`.
    var talkDetect = false
    /// "Both, the side with a voice on it". See `SidePicker`.
    let sidePicker = SidePicker()
    let talkDetector = TalkDetector()

    /// Measured before processing, because that is what a gain control needs
    /// to be set against.
    private(set) var peak: Float = 0
    private(set) var processedPeak: Float = 0

    let chain = MicChain()
    private let duckBus: DuckBus
    private let input = InputUnit()

    private let monitorRing: AudioRing
    private let airRing: AudioRing

    /// The rate both rings are read at, which is the main output's. Read by
    /// the monitor's rate converter: see `SourceGroup.readMonitor(frames:rate:into:)`.
    private(set) var outputRate: Double = C.defaultSampleRate
    /// What `open` was asked for, so following a new output rate reopens the
    /// same thing. nil is the system default input.
    private var requestedUID: String?
    private var resampler: RTResampler?
    private var stereo: UnsafeMutablePointer<Float>
    private var resampled: UnsafeMutablePointer<Float>
    private var capacity = 8192

    init(duckBus: DuckBus) {
        self.duckBus = duckBus
        monitorRing = AudioRing(frames: C.micRingFrames)
        airRing = AudioRing(frames: C.micRingFrames)
        stereo = .allocate(capacity: capacity * 2)
        resampled = .allocate(capacity: capacity * 4)
        input.onCapture = { [weak self] raw, frames, channels in
            self?.handle(raw, frames, channels)
        }
    }

    deinit {
        close()
        stereo.deallocate(); resampled.deallocate()
    }

    /// Open the microphone. Called only from a keypress.
    @discardableResult
    func open(deviceUID: String?, outputRate: Double) -> Bool {
        guard !isOpen else { return true }
        self.outputRate = outputRate
        sidePicker.follow(device: deviceUID)
        requestedUID = deviceUID
        guard input.open(deviceUID: deviceUID) else {
            lastError = input.lastError
            return false
        }
        lastError = nil
        chain.prepare(rate: outputRate)
        resampler = abs(input.captureRate - outputRate) > 0.5
            ? RTResampler(from: input.captureRate, to: outputRate) : nil
        // Both are read at the output's rate, which is what their fill
        // targets are measured in.
        monitorRing.clear(rate: outputRate)
        airRing.clear(rate: outputRate)
        // Ducking is by being OPEN. This is the whole mechanism.
        duckBus.publish(micDuckKey, true)
        return true
    }

    func close() {
        input.close()
        peak = 0
        processedPeak = 0
        duckBus.publish(micDuckKey, false)
        talkDetector.stop(bus: duckBus, key: micDuckKey)
        monitorRing.clear()
        airRing.clear()
    }

    private func handle(_ raw: UnsafePointer<Float>, _ frames: Int, _ channels: UInt32) {
        if frames > capacity { grow(frames) }
        if channel == .voice && channels >= 2 {
            peak = sidePicker.mixDown(raw, frames: frames, step: Int(channels),
                                      rate: input.captureRate, gain: dbToGain(gainDB),
                                      into: stereo)
        } else {
            peak = foldToStereo(raw, frames: frames, channels: channels,
                                channel: channel, gain: dbToGain(gainDB), into: stereo)
        }

        // Nothing else is worth doing if nobody is listening.
        guard monitorWanted || onAir || talkDetect else { return }

        var out = stereo
        var count = frames
        if let resampler {
            let produced = resampler.convert(stereo, frames: frames,
                                             into: resampled, capacity: capacity * 2)
            guard produced > 0 else { return }
            out = resampled
            count = produced
        }

        chain.process(out, frames: count)

        var after: Float = 0
        for i in 0..<(count * 2) { after = max(after, abs(out[i])) }
        processedPeak = after
        if talkDetect {
            talkDetector.listen(out, frames: count, thresholdDB: chain.value("gate_threshold"),
                                rate: outputRate, bus: duckBus, key: micDuckKey)
        }

        // Two separate rings, because each reader takes what it reads away.
        if monitorWanted { monitorRing.push(out, count: count) }
        if onAir { airRing.push(out, count: count) }
    }

    private func grow(_ frames: Int) {
        stereo.deallocate(); resampled.deallocate()
        capacity = frames * 2
        stereo = .allocate(capacity: capacity * 2)
        resampled = .allocate(capacity: capacity * 4)
    }

    /// What the presenter hears. Added after the duck, so the voice does not
    /// duck itself.
    func readMonitor(frames: Int, into out: UnsafeMutablePointer<Float>) {
        guard isOpen, monitorWanted else {
            monitorRing.forget()
            out.update(repeating: 0, count: frames * 2)
            return
        }
        monitorRing.pull(out, count: frames)
    }

    /// What the listener hears.
    func readAir(frames: Int, into out: UnsafeMutablePointer<Float>) {
        guard isOpen, onAir else {
            airRing.forget()
            out.update(repeating: 0, count: frames * 2)
            return
        }
        airRing.pull(out, count: frames)
    }
}

extension MicInput {

    /// The output moved to a card with another rate. Follow it. True if the
    /// rate changed.
    ///
    /// A microphone left at the old rate would be heard and sent sharp or flat
    /// by however far the two differ. **The voice chain follows too**, because
    /// it runs on the audio AFTER it has been converted to this rate: left at
    /// the rate it was built at, on a 96 kHz card every filter sat an octave
    /// up, the 80 Hz high pass cut at 160 and the voice went thin. Windows'
    /// `set_output_rate`.
    ///
    /// An open microphone is closed and opened again on the same input, as
    /// Windows reopens it, because the resampler and the chain are used by the
    /// capture callback and must not be changed under it. A closed one only
    /// has its rings re-rated. If it will not open again, `isOpen` says so and
    /// `lastError` says why.
    @discardableResult
    func setOutputRate(_ rate: Double) -> Bool {
        guard rate > 0, abs(rate - outputRate) > 0.5 else { return false }
        guard isOpen else {
            outputRate = rate
            monitorRing.clear(rate: rate)
            airRing.clear(rate: rate)
            return true
        }
        let uid = requestedUID
        close()
        open(deviceUID: uid, outputRate: rate)
        return true
    }
}
