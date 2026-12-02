// The on air sound: a slow leveller, then a true peak ceiling, on what the
// listener gets and nothing else. A port of the "On air sound" half of
// dropdeck/dsp.py (EVEN_OUT, TruePeakCeiling, _Delay and ProgramChain).
//
// One chain each in the radio stream, the video stream, the sound recorder,
// the picture recorder and the send, so none shares a gain or a window with
// another and the send's mix minus is processed on its own. It never touches
// the presenter's own output, so nothing between a keypress and a sound has
// changed.
//
// Every number is Windows', and so is the order every sum is taken in where it
// mattered for the cross check (mac/tools/cross_check.py, case `onair`).
//
// Real time rules: nothing here allocates, locks or logs once a chain is
// built. A chain is fed by one thread; its settings arrive from the main
// thread through `OnAirControl`, which the chain only ever TRIES to lock.

import Foundation

/// "Even out the music". A slow leveller in front of the ceiling; `off` is
/// the ceiling alone. Aims the last `window` seconds at `target` LUFS, moving
/// no faster than `up` and `down` decibels a second and never further than
/// `boost` up or `cut` down.
struct EvenPlan {
    let target: Double
    let window: Double
    let up: Double
    let down: Double
    let boost: Double
    let cut: Double

    static let gentle = EvenPlan(target: -18, window: 3, up: 1, down: 3, boost: 6, cut: 10)
    static let firm = EvenPlan(target: -18, window: 3, up: 2, down: 6, boost: 9, cut: 12)

    /// The plan for a key, nil for "off" and for anything unknown.
    static func plan(_ key: String) -> EvenPlan? {
        switch key {
        case "gentle": return .gentle
        case "firm": return .firm
        default: return nil
        }
    }
    /// The same by index into `C.onAirEvenKeys`, for the real time side,
    /// which carries no strings.
    static func plan(index: Int) -> EvenPlan? {
        switch index {
        case 1: return .gentle
        case 2: return .firm
        default: return nil
        }
    }
    static func index(_ key: String) -> Int? { C.onAirEvenKeys.firstIndex(of: key) }
}

// ----------------------------------------------------------------------------
// The true peak ceiling
// ----------------------------------------------------------------------------

/// `Ceiling`, aimed at the true peak, so "never louder than" means dBTP.
///
/// The peak is looked for at four times the rate, the way BS.1770 measures
/// it, with a 24 tap interpolator for each point between two samples. The
/// gain is HELD flat over everything that interpolator leans on, `onAirTPHalf`
/// samples either side of a peak plus `onAirTPSmooth`, then averaged over
/// `onAirTPSmooth`, so the attack is a short ramp and still at or under what
/// every peak needs. That needs lookahead: 56 samples, 1.2 ms at 48 kHz.
///
/// Its output is exactly the same whatever size the blocks are, so a block
/// larger than it was built for is simply done in pieces.
final class TruePeakCeiling {

    let samplerate: Double
    var ceilingDB: Double
    let releaseMS: Double
    /// How late its output is, in samples.
    let delay: Int
    private(set) var gainDB = 0.0

    private let half = C.onAirTPHalf
    private let smooth = C.onAirTPSmooth
    private let hold: Int
    private let xkeep: Int
    private let gkeep: Int
    private let padGain: Double
    let maxFrames: Int
    /// The three interpolators, 24 taps each, flattened.
    private let kernels: [Double]

    /// The kept input followed by the block, interleaved stereo, in Double.
    private let z: UnsafeMutablePointer<Double>
    /// The kept gains followed by the block's, in dB.
    private let g: UnsafeMutablePointer<Double>
    private let wanted: UnsafeMutablePointer<Double>
    private let held: UnsafeMutablePointer<Double>
    private let sums: UnsafeMutablePointer<Double>

    init(samplerate: Double, ceilingDB: Double = C.defaultOnAirCeilingDB,
         releaseMS: Double = C.onAirCeilingReleaseMS, maxFrames: Int = 4096) {
        self.samplerate = samplerate
        self.ceilingDB = ceilingDB
        self.releaseMS = max(1.0, releaseMS)
        hold = half + smooth
        delay = half + hold
        xkeep = 2 * half - 1 + hold
        gkeep = smooth - 1 + 2 * hold
        padGain = pow(10.0, C.onAirTPPadDB / 20.0)
        self.maxFrames = max(1, maxFrames)
        kernels = TruePeakCeiling.makeKernels(half: C.onAirTPHalf)
        z = .allocate(capacity: (xkeep + self.maxFrames) * 2)
        g = .allocate(capacity: gkeep + self.maxFrames)
        wanted = .allocate(capacity: self.maxFrames)
        held = .allocate(capacity: gkeep + self.maxFrames)
        sums = .allocate(capacity: self.maxFrames + smooth + 1)
        reset()
    }

    deinit {
        z.deallocate(); g.deallocate(); wanted.deallocate()
        held.deallocate(); sums.deallocate()
    }

    func reset() {
        z.update(repeating: 0, count: xkeep * 2)
        g.update(repeating: 0, count: gkeep)
        gainDB = 0
    }

    /// Whether every gain it holds is a number. See ProgramChain.process.
    var isFinite: Bool {
        if !gainDB.isFinite { return false }
        for i in 0..<gkeep where !g[i].isFinite { return false }
        return true
    }

    /// numpy's `np.kaiser(2 * half + 1, beta)`, with I0 as its power series,
    /// which converges to double precision long before beta 7 needs it.
    static func kaiser(_ count: Int, beta: Double) -> [Double] {
        func i0(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0
            let q = x * x / 4.0
            for k in 1..<200 {
                term *= q / Double(k * k)
                sum += term
                if term < sum * 1e-17 { break }
            }
            return sum
        }
        let alpha = Double(count - 1) / 2.0
        return (0..<count).map { n in
            let r = (Double(n) - alpha) / alpha
            return i0(beta * (1.0 - r * r).squareRoot()) / i0(beta)
        }
    }

    /// Windowed sinc interpolators for the three points between two samples
    /// at four times the rate: 2 * half taps each, unity at DC. `_tp_kernels`.
    static func makeKernels(half: Int, beta: Double = 7.0) -> [Double] {
        let window = kaiser(2 * half + 1, beta: beta)
        var out: [Double] = []
        for t in [0.25, 0.5, 0.75] {
            var c: [Double] = []
            for j in 0..<(2 * half) {
                let u = t - Double(j - half + 1)
                // np.sinc
                let y = Double.pi * (u == 0 ? 1e-20 : u)
                let sinc = sin(y) / y
                // np.interp over the integers -half...half
                let at = u + Double(half)
                let i = min(max(0, Int(at.rounded(.down))), 2 * half - 1)
                let slope = (window[i + 1] - window[i]) / 1.0
                let w = slope * (u - Double(i - half)) + window[i]
                c.append(sinc * w)
            }
            let total = c.reduce(0, +)
            out.append(contentsOf: c.map { $0 / total })
        }
        return out
    }

    /// One block of interleaved stereo in, the same length out, in place, 56
    /// samples late.
    func process(_ block: UnsafeMutablePointer<Float>, frames: Int) {
        var done = 0
        while done < frames {
            let n = min(maxFrames, frames - done)
            run(block + done * 2, frames: n)
            done += n
        }
    }

    private func run(_ block: UnsafeMutablePointer<Float>, frames n: Int) {
        guard n > 0 else { return }
        let taps = 2 * half
        for i in 0..<(n * 2) { z[xkeep * 2 + i] = Double(block[i]) }

        // The intervals whose interpolation has just become possible.
        let first = xkeep - half
        let ceiling = pow(10.0, ceilingDB / 20.0)
        for i in 0..<n {
            let m = first + i
            var env = 0.0
            for ch in 0..<2 {
                env = max(env, max(abs(z[m * 2 + ch]), abs(z[(m + 1) * 2 + ch])))
            }
            for t in 0..<3 {
                let k = t * taps
                for ch in 0..<2 {
                    var s = 0.0
                    let base = m - half + 1
                    for j in 0..<taps { s += z[(base + j) * 2 + ch] * kernels[k + j] }
                    env = max(env, abs(s))
                }
            }
            env *= padGain
            wanted[i] = min(0.0, -20.0 * log10(max(env, 1e-12) / ceiling))
        }

        // Instant attack and the release, exactly as Ceiling does it, in
        // Windows' closed form: ramp plus the running minimum of what is
        // wanted less the ramp, seeded with the last gain plus one step.
        let rise = 20.0 / (releaseMS * 0.001 * samplerate)
        var least = g[gkeep - 1] + rise
        for i in 0..<n {
            let ramp = rise * Double(i)
            least = min(least, wanted[i] - ramp)
            g[gkeep + i] = min(ramp + least, 0.0)
        }
        let total = gkeep + n
        gainDB = g[total - 1]

        // Held at its lowest over 2 * hold + 1, then averaged over smooth.
        let width = 2 * hold + 1
        held.update(from: g, count: total)
        var length = total
        var span = 1
        while span * 2 <= width {
            for i in 0..<(length - span) { held[i] = min(held[i], held[i + span]) }
            length -= span
            span *= 2
        }
        let rest = width - span
        if rest > 0 {
            for i in 0..<(length - rest) { held[i] = min(held[i], held[i + rest]) }
            length -= rest
        }
        sums[0] = 0
        for i in 0..<length { sums[i + 1] = sums[i] + held[i] }
        let end = xkeep + n - delay
        let start = end - n
        for i in 0..<n {
            let smoothed = (sums[smooth + i] - sums[i]) / Double(smooth)
            let gain = pow(10.0, smoothed / 20.0)
            block[i * 2] = Float(z[(start + i) * 2] * gain)
            block[i * 2 + 1] = Float(z[(start + i) * 2 + 1] * gain)
        }

        // Keep the last xkeep frames and the last gkeep gains.
        let zTotal = xkeep + n
        for i in 0..<(xkeep * 2) { z[i] = z[(zTotal - xkeep) * 2 + i] }
        for i in 0..<gkeep { g[i] = g[total - gkeep + i] }
    }
}

// ----------------------------------------------------------------------------
// The settings, from the main thread to the real time side
// ----------------------------------------------------------------------------

/// Anything that can say whether the music is really ducked right now. The
/// mixers' `DuckBus`, in the app.
protocol MusicDownSource: AnyObject {
    var musicDown: Bool { get }
}

/// What every on air chain should be doing. Set from the main thread; read by
/// each chain at the top of every block with a `try` that never waits, so a
/// send callback cannot be held up by somebody pressing OK in Preferences. A
/// chain that misses the lock keeps last block's settings and gets these on
/// the next one.
final class OnAirControl {

    /// The one the app's consumers follow. A chain made in a test has its own.
    static let shared = OnAirControl()

    struct Settings: Equatable {
        var on = true
        /// An index into `C.onAirEvenKeys`: no strings on the audio thread.
        var even = 1
        var ceilingDB = C.defaultOnAirCeilingDB
    }

    private let lock = NSLock()
    private var settings = Settings()
    /// Who to ask whether the music is ducked. Weak, and a weak load is safe
    /// from any thread.
    weak var source: MusicDownSource?

    /// What the chains are following, for the main thread and for tests.
    var current: Settings {
        lock.lock(); defer { lock.unlock() }
        return settings
    }

    func set(on: Bool, even: String, ceilingDB: Double) {
        let index = EvenPlan.index(even) ?? EvenPlan.index(C.defaultOnAirEven) ?? 1
        let clamped = ceilingDB.isFinite
            ? min(C.maxOnAirCeilingDB, max(C.minOnAirCeilingDB, ceilingDB))
            : C.defaultOnAirCeilingDB
        lock.lock()
        settings = Settings(on: on, even: index, ceilingDB: clamped)
        lock.unlock()
    }

    /// The settings without waiting, or nil when the main thread holds them.
    func peek() -> Settings? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return settings
    }
}

// ----------------------------------------------------------------------------
// The chain
// ----------------------------------------------------------------------------

/// The on air sound: a slow leveller, then the true peak ceiling.
///
/// **The leveller holds while the music really is ducked**: under the voice or
/// a drop the music is meant to be quiet, and a leveller that noticed would
/// wind it back up underneath them. It also holds below `onAirFloorLUFS`, so a
/// pause is not treated as very quiet music. It measures what arrives, before
/// its own gain.
///
/// **Off is a crossfade, and the work goes on.** Off hands back the show
/// untouched after `onAirFadeSeconds`, 56 samples late like the processed one
/// so the two line up. The leveller and the ceiling keep running while it is
/// off, so coming back lands where they would have been.
///
/// **Nothing that is not a number gets in.** One inf in a glitched file used
/// to reach the ceiling on Windows, take its gain to minus infinity and
/// silence everything that goes out for the rest of the session. Every block
/// is made finite and bounded on the way in, and any state that is not finite
/// is started again.
final class ProgramChain {

    let samplerate: Double
    let maxFrames: Int
    /// The settings this chain follows, or nil for its own (`configure`).
    let control: OnAirControl?
    /// For a chain with no control: who says the music is ducked.
    weak var heldSource: MusicDownSource?

    private(set) var on: Bool
    /// An index into `C.onAirEvenKeys`.
    private(set) var even: Int
    var ceilingDB: Double { ceiling.ceilingDB }

    /// Where the leveller has the music, in decibels, and how loud the last
    /// window measured. Both this chain's own.
    private(set) var gainDB = 0.0
    private(set) var loudness: Double?
    /// How much of what goes out is the processed sound, 0 to 1.
    private(set) var wetMix: Double

    private let ceiling: TruePeakCeiling
    private let meter: KMeter
    private let fadeFrames: Int
    private let floorLUFS = C.onAirFloorLUFS
    private let sane = C.onAirSaneLevel

    // The window, as a ring of (energy, frames).
    private let windowCapacity = 8192
    private let windowEnergy: UnsafeMutablePointer<Double>
    private let windowFrames: UnsafeMutablePointer<Int>
    private var windowStart = 0
    private var windowCount = 0

    // Scratch.
    private let dry: UnsafeMutablePointer<Float>
    private let wet: UnsafeMutablePointer<Float>
    private let dryDelay: Int

    init(samplerate: Double, maxFrames: Int = 4096, control: OnAirControl? = .shared,
         on: Bool = true, even: String = C.defaultOnAirEven, ceilingDB: Double? = nil) {
        self.samplerate = samplerate
        self.maxFrames = max(1, maxFrames)
        self.control = control
        var settings = OnAirControl.Settings(
            on: on, even: EvenPlan.index(even) ?? 1,
            ceilingDB: ceilingDB ?? C.defaultOnAirCeiling(
                EvenPlan.index(even) != nil ? even : C.defaultOnAirEven))
        if let control { settings = control.current }
        self.on = settings.on
        self.even = settings.even
        ceiling = TruePeakCeiling(samplerate: samplerate, ceilingDB: settings.ceilingDB,
                                  releaseMS: C.onAirCeilingReleaseMS,
                                  maxFrames: self.maxFrames)
        meter = KMeter(maxFrames: self.maxFrames)
        fadeFrames = max(1, Int(C.onAirFadeSeconds * samplerate))
        wetMix = settings.on ? 1.0 : 0.0
        dryDelay = ceiling.delay
        windowEnergy = .allocate(capacity: windowCapacity)
        windowFrames = .allocate(capacity: windowCapacity)
        dry = .allocate(capacity: (dryDelay + self.maxFrames) * 2)
        dry.update(repeating: 0, count: dryDelay * 2)
        wet = .allocate(capacity: self.maxFrames * 2)
    }

    deinit {
        windowEnergy.deallocate(); windowFrames.deallocate()
        dry.deallocate(); wet.deallocate()
    }

    /// Change a setting on a chain with no control. Takes at the next block;
    /// the gain it has reached is kept, so nothing jumps.
    func configure(on: Bool? = nil, even: String? = nil, ceilingDB: Double? = nil) {
        if let on { self.on = on }
        if let even, let index = EvenPlan.index(even) { self.even = index }
        if let ceilingDB { ceiling.ceilingDB = ceilingDB }
    }

    func reset() {
        gainDB = 0
        loudness = nil
        windowStart = 0
        windowCount = 0
        ceiling.reset()
        dry.update(repeating: 0, count: dryDelay * 2)
    }

    private func isHeld() -> Bool {
        if let control { return control.source?.musicDown ?? false }
        return heldSource?.musicDown ?? false
    }

    /// One block of the show, interleaved stereo, processed in place. A block
    /// larger than the chain was built for is done in pieces.
    func process(_ block: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        if let control, let s = control.peek() {
            on = s.on
            even = s.even
            ceiling.ceilingDB = s.ceilingDB
        }
        var done = 0
        while done < frames {
            let n = min(maxFrames, frames - done)
            run(block + done * 2, frames: n)
            done += n
        }
    }

    private func run(_ data: UnsafeMutablePointer<Float>, frames n: Int) {
        let count = n * 2
        // Finite and bounded on the way in.
        for i in 0..<count {
            let v = data[i]
            if v.isNaN { data[i] = 0 }
            else if v > sane { data[i] = sane }
            else if v < -sane { data[i] = -sane }
        }
        if !(gainDB.isFinite && ceiling.isFinite) { reset() }

        // What goes out untouched, as late as the processed sound.
        for i in 0..<count { dry[dryDelay * 2 + i] = data[i] }
        wet.update(from: data, count: count)
        if let plan = EvenPlan.plan(index: even) { level(wet, frames: n, plan: plan) }
        ceiling.process(wet, frames: n)

        let aim = on ? 1.0 : 0.0
        let start = wetMix
        if start == aim {
            if aim == 1 { data.update(from: wet, count: count) }
            else { data.update(from: dry, count: count) }
        } else {
            let step = Double(n) / Double(fadeFrames)
            let end = start + max(-step, min(step, aim - start))
            wetMix = end
            for i in 0..<n {
                let mix = Float(linspace(start, end, n, i))
                data[i * 2] = wet[i * 2] * mix + dry[i * 2] * (1 - mix)
                data[i * 2 + 1] = wet[i * 2 + 1] * mix + dry[i * 2 + 1] * (1 - mix)
            }
        }
        // Keep the last dryDelay frames of what came in.
        for i in 0..<(dryDelay * 2) { dry[i] = dry[count + i] }
    }

    /// numpy's linspace, element i of n, last one exactly `end`.
    @inline(__always)
    private func linspace(_ start: Double, _ end: Double, _ n: Int, _ i: Int) -> Double {
        if n <= 1 { return start }
        if i == n - 1 { return end }
        return Double(i) * ((end - start) / Double(n - 1)) + start
    }

    private func level(_ block: UnsafeMutablePointer<Float>, frames n: Int, plan: EvenPlan) {
        let rate = samplerate
        let start = gainDB
        var aim = start
        if !isHeld() {
            // Measured only while not held, so the window is the MUSIC's level
            // and not the voice over it or the duck under it.
            let energy = meter.energy(block, frames: n, rate: rate)
            if energy.isFinite {
                if windowCount == windowCapacity {
                    windowStart = (windowStart + 1) % windowCapacity
                    windowCount -= 1
                }
                let at = (windowStart + windowCount) % windowCapacity
                windowEnergy[at] = energy
                windowFrames[at] = n
                windowCount += 1
            }
            let longest = plan.window * rate
            var frames = 0
            for k in 0..<windowCount { frames += windowFrames[(windowStart + k) % windowCapacity] }
            // The oldest goes while what comes after it is a whole window.
            while windowCount > 1 && Double(frames - windowFrames[windowStart]) >= longest {
                frames -= windowFrames[windowStart]
                windowStart = (windowStart + 1) % windowCapacity
                windowCount -= 1
            }
            // The energy summed afresh every block, so rounding cannot walk it
            // anywhere.
            var total = 0.0
            for k in 0..<windowCount { total += windowEnergy[(windowStart + k) % windowCapacity] }
            let level = Loudness.lufs(total, Double(frames))
            loudness = level
            if let level, level >= floorLUFS, Double(frames) >= 0.4 * rate {
                aim = max(-plan.cut, min(plan.boost, plan.target - level))
            }
        }
        let seconds = Double(n) / rate
        let step = (aim > start ? plan.up : plan.down) * seconds
        let end = start + max(-step, min(step, aim - start))
        gainDB = end
        if start == end {
            if start == 0 { return }
            let gain = Float(pow(10.0, start / 20.0))
            for i in 0..<(n * 2) { block[i] *= gain }
            return
        }
        for i in 0..<n {
            let gain = pow(10.0, linspace(start, end, n, i) / 20.0)
            block[i * 2] = Float(Double(block[i * 2]) * gain)
            block[i * 2 + 1] = Float(Double(block[i * 2 + 1]) * gain)
        }
    }
}
