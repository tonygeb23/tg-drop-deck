// Loudness as ITU-R BS.1770 measures it. A port of dropdeck/loudness.py, plus
// the loudness half of dropdeck/slot.py (the stamp, the checks a board file's
// numbers have to pass, and when a pad or a song is measured again).
//
// Two things use it. The on air sound's leveller (ProgramChain) asks how loud
// the last three seconds of the show were, and the background pass asks how
// loud a whole file is, once, so a song and a pad can be matched without
// anything being measured between a keypress and a sound.
//
// **The K weighting is applied in the frequency domain**, exactly as Windows
// does it: a weight on each bin of a block's spectrum, not the two IIR filters
// the standard describes. Windows measured the two within a few tenths of a LU
// on real tracks. Doing it the same way here is what lets the two copies be
// checked against each other number for number (mac/tools/cross_check.py,
// case `onair`), which the IIR filters would not allow.
//
// **Why Bluestein.** numpy's rfft takes any length: 4800 at 48 kHz for a
// 100 ms piece, 4410 at 44.1 kHz, 1152 for an MP3 frame, 12000 for a quarter
// second. vDSP's own DFT only takes lengths of the form f times a power of two
// with f one of 1, 3, 5 or 15, which 4410 and 4800 are not, and a direct DFT
// is n squared: 23 million multiplies for every 100 ms of a song. Bluestein
// (the chirp z transform) turns a DFT of ANY length into a convolution, done
// with power of two FFTs at least 2n-1 long, so it is exact to double
// precision rounding at every length and costs three FFTs. Only the magnitude
// of each bin is wanted, and the final chirp has magnitude one, so it is not
// even applied. Every buffer is allocated once at the largest size a meter
// will see, and changing the length recomputes the chirp into those buffers,
// so a meter on an audio thread never allocates.

import Foundation
import Accelerate
import AVFoundation

/// A pad or a playlist track, as far as loudness matching is concerned.
protocol LoudnessItem: AnyObject {
    /// The file it plays, or nil.
    var loudnessPath: String? { get }
    var trimDB: Double { get }
    /// The user set that trim, so it wins even at nought. See `Slot.trimSet`.
    var trimSet: Bool { get }
    /// BS.1770 integrated loudness, LUFS, and the loudest sample, dBFS.
    var loudness: Double? { get set }
    var peakDB: Double? { get set }
    /// Which file the numbers belong to. Never saved: a board carries the
    /// numbers and no path, and on load they belong to the file the item
    /// names. A pad given another sound no longer matches and is not used.
    var loudnessFor: String? { get set }
    /// (size, modification time in nanoseconds) of the file when measured.
    var loudnessStamp: [Int64]? { get set }
    /// Checked against the file on this run, which is what lets a matched
    /// trim bring a sound UP.
    var loudnessVerified: Bool { get set }
}

enum Loudness {

    /// The absolute gate, and how far under the first answer the relative
    /// one is.
    static let absoluteGate = -70.0
    static let relativeGate = 10.0
    /// The measurement piece, and how many make one 400 ms gating block.
    static let pieceSeconds = 0.1
    static let piecesPerBlock = 4

    /// Energy over a stretch of frames, as loudness. nil for silence.
    static func lufs(_ totalEnergy: Double, _ frames: Double) -> Double? {
        if frames <= 0 || totalEnergy <= 0 { return nil }
        return -0.691 + 10.0 * log10(totalEnergy / frames)
    }

    /// BS.1770 integrated loudness from 100 ms pieces, in LUFS, or nil.
    ///
    /// Four consecutive pieces are one gating block. nil when there is not one
    /// whole block, or nothing passes the gates.
    static func integrated(_ energies: [Double], _ counts: [Int]) -> Double? {
        let n = energies.count
        guard n >= piecesPerBlock, counts.count == n else { return nil }
        let blocks = n - piecesPerBlock + 1
        var z = [Double](repeating: 0, count: blocks)
        var loud = [Double](repeating: 0, count: blocks)
        for i in 0..<blocks {
            var e = 0.0, f = 0.0
            for j in 0..<piecesPerBlock { e += energies[i + j]; f += Double(counts[i + j]) }
            z[i] = e / max(f, 1.0)
            loud[i] = -0.691 + 10.0 * log10(max(z[i], 1e-30))
        }
        var keep = loud.map { $0 > absoluteGate }
        guard keep.contains(true) else { return nil }
        let relative = -0.691 + 10.0 * log10(mean(z, keep)) - relativeGate
        for i in 0..<blocks where loud[i] <= relative { keep[i] = false }
        guard keep.contains(true) else { return nil }
        return -0.691 + 10.0 * log10(mean(z, keep))
    }

    private static func mean(_ z: [Double], _ keep: [Bool]) -> Double {
        var total = 0.0, count = 0.0
        for i in z.indices where keep[i] { total += z[i]; count += 1 }
        return total / count
    }

    /// The trim that brings a file to `matchTargetLUFS`, in decibels.
    ///
    /// Down as far as `matchMostCutDB`. Up only as far as the file's own peaks
    /// allow under `matchPeakCeilingDB`, and never past `matchMostBoostDB`,
    /// because the presenter's output has no limiter. Nought when the file has
    /// not been, or could not be, measured.
    static func matchedTrim(level: Double?, peakDB: Double?) -> Double {
        guard let level else { return 0.0 }
        let trim = C.matchTargetLUFS - level
        if trim > 0 {
            let room = peakDB.map { C.matchPeakCeilingDB - $0 } ?? 0.0
            return max(0.0, min(trim, C.matchMostBoostDB, room))
        }
        return max(trim, C.matchMostCutDB)
    }

    /// The trim a pad or a song plays at. A trim the user set always wins.
    ///
    /// Arithmetic on numbers measured earlier, so it is safe on the way from a
    /// keypress to a sound. Numbers for a different file than the one there
    /// now are not used, and numbers read from a board and not yet checked
    /// against the file on this machine may cut a sound but never raise it.
    static func trimFor(_ item: LoudnessItem, matching: Bool) -> Double {
        let own = item.trimDB
        if own != 0 || !matching || item.trimSet { return own }
        guard let path = item.loudnessPath, item.loudnessFor == path else { return 0.0 }
        var trim = matchedTrim(level: item.loudness, peakDB: item.peakDB)
        if !item.loudnessVerified { trim = min(trim, 0.0) }
        return trim
    }

    // ------------------------------------------------------------ the stamp ---
    //
    // Loudness numbers belong to one version of one file: its path, its size
    // and its modification time. A jingle re-rendered louder under the same
    // name kept the +6 dB measured on the quiet one and played with its peaks
    // at +5.9 dBFS on Windows. Background pass only: a stat on a network share
    // that has gone away can hang for half a minute.

    /// (size, modification time in ns), what Python's `os.stat` gives on a
    /// Mac, or nil for a file that is not there or is a folder.
    static func fileStamp(_ path: String) -> [Int64]? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        if (info.st_mode & S_IFMT) == S_IFDIR { return nil }
        let ns = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000
            + Int64(info.st_mtimespec.tv_nsec)
        return [Int64(info.st_size), ns]
    }

    /// Drop an item's loudness, so it plays as it is.
    static func forget(_ item: LoudnessItem) {
        item.loudnessFor = nil
        item.loudness = nil
        item.peakDB = nil
        item.loudnessStamp = nil
        item.loudnessVerified = false
    }

    /// On the background pass: does `item` need measuring. Windows'
    /// `slot.loudness_due`, side effects and all: numbers still matching the
    /// file are marked checked, numbers that no longer do are dropped at once.
    static func due(_ item: LoudnessItem) -> Bool {
        guard let path = item.loudnessPath, !path.isEmpty,
              let stamp = fileStamp(path) else { return false }
        return due(item, path: path, stamp: stamp)
    }

    /// The same, with the stamp already taken (on the background thread).
    static func due(_ item: LoudnessItem, path: String, stamp: [Int64]) -> Bool {
        if item.loudnessFor == path && item.loudnessStamp == stamp {
            item.loudnessVerified = true
            return false
        }
        if item.loudnessFor != nil { forget(item) }
        return true
    }

    /// Measure `item`'s file, now, on this thread. True if it changed. A
    /// measurement that was stopped is not kept.
    @discardableResult
    static func measureInto(_ item: LoudnessItem, stop: (() -> Bool)? = nil) -> Bool {
        guard let path = item.loudnessPath, !path.isEmpty else { return false }
        if item.loudnessFor == path && item.loudnessVerified { return false }
        guard let stamp = fileStamp(path) else { return false }
        let (level, peak) = measure(path: path, stop: stop)
        if stop?() == true { return false }
        take(item, path: path, level: level, peak: peak, stamp: stamp)
        return true
    }

    /// Put a measurement on an item. `loudnessFor` LAST, so a press on
    /// another thread never pairs this path with the last file's numbers.
    static func take(_ item: LoudnessItem, path: String, level: Double?, peak: Double?,
                     stamp: [Int64]) {
        item.loudness = level
        item.peakDB = peak
        item.loudnessStamp = stamp
        item.loudnessVerified = true
        item.loudnessFor = path
    }

    // ------------------------------------------------------- the board file ---

    /// The keys a pad and a track save their loudness under.
    static let savedKeys = ["loudness", "peak_db", "loudness_checked", "loudness_stamp"]

    /// What an item saves: its numbers and the stamp of the file they were
    /// measured on, only if they are for the file it holds now, and never a
    /// path.
    static func fields(_ item: LoudnessItem) -> [String: Any] {
        guard let held = item.loudnessFor, held == item.loudnessPath,
              let stamp = item.loudnessStamp, stamp.count == 2 else { return [:] }
        return ["loudness": item.loudness as Any? ?? NSNull(),
                "peak_db": item.peakDB as Any? ?? NSNull(),
                "loudness_checked": true,
                "loudness_stamp": stamp.map { NSNumber(value: $0) }]
    }

    /// Whether a saved pad's or song's trim was set by the user. A board from
    /// before `trim_set` existed reads any trim but nought as set.
    static func trimWasSet(_ data: [String: Any]) -> Bool {
        if let n = data["trim_set"] as? NSNumber, isBool(n) { return n.boolValue }
        guard let trim = number(data["trim_db"]) else { return false }
        return trim != 0
    }

    /// Put saved loudness back on an item, for the file it names now.
    ///
    /// A board file is not trusted. Numbers that could not have been measured
    /// count as not measured; numbers without a proper stamp are measured
    /// again; numbers that are taken stay unchecked until the background pass
    /// has compared the stamp with the file on this machine.
    static func take(_ item: LoudnessItem, from data: [String: Any]) {
        guard let checked = data["loudness_checked"] as? NSNumber, isBool(checked),
              checked.boolValue else { return }
        guard let raw = data["loudness_stamp"] as? [Any], raw.count == 2 else { return }
        var stamp: [Int64] = []
        for v in raw {
            guard let n = v as? NSNumber, isInteger(n), n.int64Value >= 0 else { return }
            stamp.append(n.int64Value)
        }
        let rawLevel = data["loudness"], rawPeak = data["peak_db"]
        let level = number(rawLevel), peak = number(rawPeak)
        if (level == nil) != isNone(rawLevel) || (peak == nil) != isNone(rawPeak) { return }
        guard plausible(level: level, peak: peak) else { return }
        item.loudness = level
        item.peakDB = peak
        item.loudnessStamp = stamp
        item.loudnessVerified = false
        item.loudnessFor = item.loudnessPath
    }

    /// Could these two numbers have come out of `measure`.
    static func plausible(level: Double?, peak: Double?) -> Bool {
        if let peak, !(-100.0...12.0).contains(peak) { return false }
        guard let level else { return true }
        guard (-70.0...10.0).contains(level), let peak else { return false }
        return level - peak <= 8.0
    }

    /// A finite number off disk, or nil. Python's `float()`: a number, a
    /// boolean, or a string that reads as one.
    static func number(_ value: Any?) -> Double? {
        var v: Double?
        if let n = value as? NSNumber { v = n.doubleValue }
        else if let s = value as? String {
            v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let v, v.isFinite else { return nil }
        return v
    }

    private static func isNone(_ value: Any?) -> Bool {
        value == nil || value is NSNull
    }

    static func isBool(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    private static func isInteger(_ n: NSNumber) -> Bool {
        if isBool(n) { return false }
        let t = String(cString: n.objCType)
        return ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(t)
    }

    // ----------------------------------------------------------- measuring ---

    /// How loud a whole file is, and its loudest sample: (LUFS, dBFS).
    ///
    /// Stereo as it is played, mono counted in both channels and anything
    /// wider taken by its first two, at the file's own rate. `stop` is asked
    /// before every 100 ms piece; once it says yes this returns (nil, nil) at
    /// once and the caller must not take that for an answer. Background only:
    /// it decodes the whole file.
    static func measure(path: String, stop: (() -> Bool)? = nil) -> (Double?, Double?) {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else {
            return (nil, nil)
        }
        let format = file.processingFormat
        let rate = format.sampleRate > 0 ? format.sampleRate : 48000
        let piece = max(1, Int((rate * pieceSeconds).rounded(.toNearestOrEven)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(piece)) else {
            return (nil, nil)
        }
        let meter = KMeter(maxFrames: piece)
        let stereo = UnsafeMutablePointer<Float>.allocate(capacity: piece * 2)
        defer { stereo.deallocate() }
        var energies: [Double] = []
        var counts: [Int] = []
        var peak: Float = 0
        let channels = Int(format.channelCount)
        while true {
            if stop?() == true { return (nil, nil) }
            // Filled to a whole piece, so a reader that hands back less than
            // it was asked for mid file still gives Windows' pieces.
            var have = 0
            while have < piece {
                buffer.frameLength = 0
                do { try file.read(into: buffer, frameCount: AVAudioFrameCount(piece - have)) }
                catch { break }
                let n = Int(buffer.frameLength)
                if n == 0 { break }
                guard let data = buffer.floatChannelData, channels > 0 else { return (nil, nil) }
                let left = data[0], right = channels > 1 ? data[1] : data[0]
                for i in 0..<n {
                    stereo[(have + i) * 2] = left[i]
                    stereo[(have + i) * 2 + 1] = right[i]
                }
                have += n
            }
            if have == 0 { break }
            for i in 0..<(have * 2) { peak = max(peak, abs(stereo[i])) }
            energies.append(meter.energy(stereo, frames: have, rate: rate))
            counts.append(have)
            if have < piece { break }
        }
        let level = integrated(energies, counts)
        let peakDB: Double? = peak > 0 ? 20.0 * log10(Double(peak)) : nil
        return (level, peakDB)
    }
}

/// The K weighted energy of a block of interleaved stereo, by Bluestein.
///
/// One per user, because it keeps its working buffers: the leveller in each
/// on air chain has its own, and the background pass makes one per file.
/// Not thread safe, and never needs to be.
final class KMeter {

    /// The two K weighting stages as BS.1770 publishes them, for 48 kHz: the
    /// high shelf that models the head, then the high pass (RLB).
    static let shelf: ([Double], [Double]) = (
        [1.53512485958697, -2.69169618940638, 1.19839281085285],
        [1.0, -1.69065929318241, 0.73248077421585])
    static let highpass: ([Double], [Double]) = (
        [1.0, -2.0, 1.0], [1.0, -1.99004745483398, 0.99007225036621])

    let maxFrames: Int
    private let log2Size: vDSP_Length
    private let size: Int
    private let setup: FFTSetupD
    private var aRe, aIm, bRe, bIm: UnsafeMutablePointer<Double>
    private var chirpRe, chirpIm: UnsafeMutablePointer<Double>
    private var weights: UnsafeMutablePointer<Double>
    private var power: UnsafeMutablePointer<Double>
    private var forFrames = -1
    private var fftSize = 0
    private var fftLog2: vDSP_Length = 0
    private var forRate = -1.0

    init(maxFrames: Int) {
        self.maxFrames = max(2, maxFrames)
        var m = 1
        var l: vDSP_Length = 0
        while m < 2 * self.maxFrames - 1 { m *= 2; l += 1 }
        size = m
        log2Size = l
        setup = vDSP_create_fftsetupD(max(l, 1), FFTRadix(kFFTRadix2))!
        aRe = .allocate(capacity: m); aIm = .allocate(capacity: m)
        bRe = .allocate(capacity: m); bIm = .allocate(capacity: m)
        chirpRe = .allocate(capacity: self.maxFrames)
        chirpIm = .allocate(capacity: self.maxFrames)
        weights = .allocate(capacity: self.maxFrames / 2 + 1)
        power = .allocate(capacity: self.maxFrames / 2 + 1)
    }

    deinit {
        vDSP_destroy_fftsetupD(setup)
        aRe.deallocate(); aIm.deallocate(); bRe.deallocate(); bIm.deallocate()
        chirpRe.deallocate(); chirpIm.deallocate(); weights.deallocate(); power.deallocate()
    }

    /// Recompute what depends on the length: the chirp and its transform.
    private func prepare(frames n: Int) {
        guard n != forFrames else { return }
        forFrames = n
        var m = 1
        var l: vDSP_Length = 0
        while m < 2 * n - 1 { m *= 2; l += 1 }
        fftSize = m
        fftLog2 = l
        // The angle from j squared modulo 2n, in integers, so a long block
        // does not lose the chirp's phase to rounding.
        let twoN = 2 * n
        for j in 0..<n {
            let k = (j * j) % twoN
            let angle = Double.pi * Double(k) / Double(n)
            chirpRe[j] = cos(angle)
            chirpIm[j] = -sin(angle)
        }
        // b[m] = conj(chirp[m]) for m in 0..<n, mirrored to the top, zero between.
        bRe.update(repeating: 0, count: m)
        bIm.update(repeating: 0, count: m)
        for j in 0..<n {
            bRe[j] = chirpRe[j]; bIm[j] = -chirpIm[j]
            if j > 0 { bRe[m - j] = chirpRe[j]; bIm[m - j] = -chirpIm[j] }
        }
        var b = DSPDoubleSplitComplex(realp: bRe, imagp: bIm)
        vDSP_fft_zipD(setup, &b, 1, l, FFTDirection(kFFTDirection_Forward))
        forRate = -1
    }

    /// |H(f)|^2 of the K weighting at each rfft bin, one sided. The published
    /// coefficients are for 48 kHz; at another rate the same curve is read at
    /// the same frequency in hertz, held at its top above 24 kHz.
    private func prepareWeights(frames n: Int, rate: Double) {
        guard rate != forRate else { return }
        forRate = rate
        let bins = n / 2 + 1
        // numpy's rfftfreq, written the way it computes it.
        let step = 1.0 / (Double(n) * (1.0 / rate))
        for k in 0..<bins {
            let hz = min(Double(k) * step, 23999.0)
            let theta = (-2.0 * Double.pi * hz) / 48000.0
            let backRe = cos(theta), backIm = sin(theta)
            let back2Re = backRe * backRe - backIm * backIm
            let back2Im = 2 * backRe * backIm
            // Each stage's |b(z)/a(z)|^2, written out rather than looped over
            // an array of coefficients, which would allocate on the way.
            func stage(_ b: [Double], _ a: [Double]) -> Double {
                let numRe = b[0] + b[1] * backRe + b[2] * back2Re
                let numIm = b[1] * backIm + b[2] * back2Im
                let denRe = a[0] + a[1] * backRe + a[2] * back2Re
                let denIm = a[1] * backIm + a[2] * back2Im
                let den = denRe * denRe + denIm * denIm
                let qRe = (numRe * denRe + numIm * denIm) / den
                let qIm = (numIm * denRe - numRe * denIm) / den
                let mag = (qRe * qRe + qIm * qIm).squareRoot()
                return mag * mag
            }
            let weight = stage(KMeter.shelf.0, KMeter.shelf.1)
                * stage(KMeter.highpass.0, KMeter.highpass.1)
            weights[k] = weight
        }
        // Every bin but DC and Nyquist stands for two in a one sided spectrum.
        for k in 1..<max(1, bins) { weights[k] *= 2.0 }
        if n % 2 == 0 && bins > 1 { weights[bins - 1] /= 2.0 }
    }

    /// The K weighted sum of squares of `frames` of interleaved stereo, both
    /// channels added: divided by `frames`, BS.1770's sum of mean squares.
    /// Never allocates. Frames over `maxFrames` read as nothing at all.
    func energy(_ block: UnsafePointer<Float>, frames n: Int, rate: Double) -> Double {
        if n < 2 || n > maxFrames { return 0.0 }
        prepare(frames: n)
        prepareWeights(frames: n, rate: rate)
        let m = fftSize
        let bins = n / 2 + 1
        let scale = 1.0 / Double(m)
        for k in 0..<bins { power[k] = 0 }
        for channel in 0..<2 {
            for j in 0..<n {
                let x = Double(block[j * 2 + channel])
                aRe[j] = x * chirpRe[j]
                aIm[j] = x * chirpIm[j]
            }
            for j in n..<m { aRe[j] = 0; aIm[j] = 0 }
            var a = DSPDoubleSplitComplex(realp: aRe, imagp: aIm)
            var b = DSPDoubleSplitComplex(realp: bRe, imagp: bIm)
            vDSP_fft_zipD(setup, &a, 1, fftLog2, FFTDirection(kFFTDirection_Forward))
            vDSP_zvmulD(&a, 1, &b, 1, &a, 1, vDSP_Length(m), 1)
            vDSP_fft_zipD(setup, &a, 1, fftLog2, FFTDirection(kFFTDirection_Inverse))
            for k in 0..<bins {
                let re = aRe[k] * scale, im = aIm[k] * scale
                power[k] += (re * re + im * im) * weights[k]
            }
        }
        var total = 0.0
        for k in 0..<bins { total += power[k] }
        return total / Double(n)
    }
}
