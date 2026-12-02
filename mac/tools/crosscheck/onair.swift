// The Mac half of the `onair` case: OnAirSound.swift and Loudness.swift over
// the same input, in the same blocks, as onair.py. See that file.
import Foundation

var out: [String] = []

func f6(_ v: Double?) -> String {
    guard let v else { return "None" }
    return String(format: "%.6f", v)
}
func py(_ b: Bool) -> String { b ? "True" : "False" }

final class LCG {
    var s: UInt32
    init(_ seed: UInt32) { s = seed }
    func next() -> Double {
        s = s &* 1664525 &+ 1013904223
        return Double(s >> 8) / 16777216.0 * 2.0 - 1.0
    }
}

/// onair.py's `show`, interleaved.
func show(_ seconds: Double, _ rate: Double, seed: UInt32 = 7) -> [Float] {
    let noise = LCG(seed)
    let frames = Int(seconds * rate)
    var data = [Float](repeating: 0, count: frames * 2)
    for i in 0..<frames {
        let amp: Double
        if Double(i) < 4 * rate { amp = 0.05 }
        else if Double(i) < 8 * rate { amp = 0.9 }
        else if Double(i) < 10 * rate { amp = 0.25 }
        else { amp = 0.6 }
        for c in 0..<2 {
            let nz = noise.next()
            let v = amp * (0.6 * sin(2.0 * Double.pi * 220.0 * Double(i) / rate + Double(c) * 0.3)
                           + 0.4 * nz)
            data[i * 2 + c] = Float(v)
        }
    }
    for (at, c, v) in [(100000, 0, Float.nan), (100001, 1, Float.infinity),
                       (200000, 0, -Float.infinity), (250000, 0, 3.0), (250000, 1, -3.0)]
        where at < frames {
        data[at * 2 + c] = v
    }
    return data
}

/// numpy's nan_to_num with nan 0, +inf 1 and -inf -1.
func cleaned(_ x: [Float]) -> [Float] {
    x.map { $0.isNaN ? 0 : ($0 == .infinity ? 1 : ($0 == -.infinity ? -1 : $0)) }
}

// ------------------------------------------------------------ the kernels --
let kernels = TruePeakCeiling.makeKernels(half: C.onAirTPHalf)
for t in 0..<3 {
    for j in [0, 5, 11, 12, 18, 23] {
        out.append("kernel|\(t)|\(j)|" + String(format: "%.12f", kernels[t * 24 + j]))
    }
}

// ------------------------------------------------------------- the energy --
let energyNoise = LCG(3)
let meter = KMeter(maxFrames: 4801)
for rate in [44100, 48000, 96000] {
    for n in [2, 3, 7, 441, 1152, 4410, 4800, 4801] {
        var block = [Float](repeating: 0, count: n * 2)
        for i in 0..<(n * 2) { block[i] = Float(0.5 * energyNoise.next()) }
        let e = block.withUnsafeBufferPointer {
            meter.energy($0.baseAddress!, frames: n, rate: Double(rate))
        }
        out.append("energy|\(rate)|\(n)|" + String(format: "%.10g", e))
    }
}

// ------------------------------------------------- integrated, two signals --
for (name, rate, seconds) in [("sine", 48000, 5), ("show", 44100, 12)] {
    let r = Double(rate)
    var data: [Float]
    if name == "sine" {
        let frames = rate * seconds
        data = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let v = Float(0.1 * sin(2.0 * Double.pi * 997.0 * Double(i) / r))
            data[i * 2] = v; data[i * 2 + 1] = v
        }
    } else {
        data = cleaned(show(Double(seconds), r))
    }
    let piece = max(1, Int((r * Loudness.pieceSeconds).rounded(.toNearestOrEven)))
    let m = KMeter(maxFrames: piece)
    var energies: [Double] = [], counts: [Int] = []
    let frames = data.count / 2
    var at = 0
    while at < frames {
        let n = min(piece, frames - at)
        energies.append(data.withUnsafeBufferPointer {
            m.energy($0.baseAddress! + at * 2, frames: n, rate: r)
        })
        counts.append(n)
        at += n
    }
    out.append("integrated|\(name)|" + f6(Loudness.integrated(energies, counts)))
}
out.append("integrated|short|" + f6(Loudness.integrated([1, 1, 1], [10, 10, 10])))
out.append("integrated|silent|" + f6(Loudness.integrated([Double](repeating: 0, count: 8),
                                                        [Int](repeating: 4800, count: 8))))
out.append("lufs|\(f6(Loudness.lufs(0, 10)))|\(f6(Loudness.lufs(1, 0)))|"
           + f6(Loudness.lufs(3.5, 4800)))

// ------------------------------------------------------- the matched trim --
let pairs: [(Double?, Double?)] = [(-6, -0.1), (-30, -10), (-24, -3), (-40, nil), (-2, -1),
                                   (nil, nil), (-18, -5), (-20, 0.5), (-19, -9)]
for (level, peak) in pairs {
    out.append("matched|\(f6(level))|\(f6(peak))|"
               + f6(Loudness.matchedTrim(level: level, peakDB: peak)))
}

// ---------------------------------------------------------- the trim used --
final class Item: LoudnessItem {
    var loudnessPath: String?
    var trimDB: Double = 0
    var trimSet = false
    var loudness: Double?
    var peakDB: Double?
    var loudnessFor: String?
    var loudnessStamp: [Int64]?
    var loudnessVerified = false
}
let items: [(Double, Bool, String, String?, Double?, Double?, Bool)] = [
    (0, false, "/a.wav", "/a.wav", -30, -10, true),
    (0, false, "/a.wav", "/a.wav", -30, -10, false),
    (0, false, "/a.wav", "/a.wav", -6, -0.1, false),
    (0, true, "/a.wav", "/a.wav", -6, -0.1, true),
    (-3, false, "/a.wav", "/a.wav", -6, -0.1, true),
    (0, false, "/b.wav", "/a.wav", -6, -0.1, true),
    (0, false, "/a.wav", nil, nil, nil, false),
]
for (k, row) in items.enumerated() {
    let item = Item()
    item.trimDB = row.0; item.trimSet = row.1; item.loudnessPath = row.2
    item.loudnessFor = row.3; item.loudness = row.4; item.peakDB = row.5
    item.loudnessVerified = row.6
    for matching in [true, false] {
        out.append("trimfor|\(k)|\(py(matching))|"
                   + f6(Loudness.trimFor(item, matching: matching)))
    }
}

// ----------------------------------------------- what a board file carries --
let boards: [[String: Any]] = [
    ["loudness_checked": true, "loudness_stamp": [10, 20], "loudness": -14.0, "peak_db": -1.0],
    ["loudness_checked": true, "loudness_stamp": [10, 20], "loudness": NSNull(), "peak_db": -40.0],
    ["loudness_checked": false, "loudness_stamp": [10, 20], "loudness": -14.0, "peak_db": -1.0],
    ["loudness_checked": true, "loudness_stamp": [10, true], "loudness": -14.0, "peak_db": -1.0],
    ["loudness_checked": true, "loudness_stamp": [10, 2.5], "loudness": -14.0, "peak_db": -1.0],
    ["loudness_checked": true, "loudness_stamp": [10, -1], "loudness": -14.0, "peak_db": -1.0],
    ["loudness_checked": true, "loudness_stamp": [10, 20], "loudness": -80.0, "peak_db": -1.0],
    ["loudness_checked": true, "loudness_stamp": [10, 20], "loudness": 2.0, "peak_db": -9.0],
    ["loudness_checked": true, "loudness_stamp": [10, 20], "loudness": -14.0],
    ["loudness_checked": true, "loudness_stamp": [10, 20], "loudness": "x", "peak_db": -1.0],
]
for (k, data) in boards.enumerated() {
    // Through JSON, so the numbers are the kind a board file really gives.
    let raw = try! JSONSerialization.data(withJSONObject: data)
    let parsed = try! JSONSerialization.jsonObject(with: raw) as! [String: Any]
    let item = Item()
    item.loudnessPath = "/c.wav"
    Loudness.take(item, from: parsed)
    let stamp = item.loudnessStamp.map { "[" + $0.map { String($0) }.joined(separator: ", ") + "]" }
        ?? "None"
    out.append("take|\(k)|\(item.loudnessFor ?? "None")|\(f6(item.loudness))|"
               + "\(f6(item.peakDB))|\(stamp)|\(py(item.loudnessVerified))")
}
let trimBoards: [[String: Any]] = [["trim_set": true, "trim_db": 0.0],
                                   ["trim_set": false, "trim_db": -4.0],
                                   ["trim_db": -4.0], ["trim_db": 0.0], [:],
                                   ["trim_set": 1, "trim_db": 0.0]]
for (k, data) in trimBoards.enumerated() {
    let raw = try! JSONSerialization.data(withJSONObject: data)
    let parsed = try! JSONSerialization.jsonObject(with: raw) as! [String: Any]
    out.append("trimset|\(k)|\(py(Loudness.trimWasSet(parsed)))")
}

// ---------------------------------------------------------- the ceiling --
let rate = 48000.0
var loud = cleaned(show(6, rate, seed: 11)).map { min(6, max(-6, $0 * 2)) }
let ceiling = TruePeakCeiling(samplerate: rate, ceilingDB: -1.0,
                              releaseMS: C.onAirCeilingReleaseMS, maxFrames: 4096)
let sizes = [300, 1024, 77, 4096, 1, 513]
do {
    let frames = loud.count / 2
    var at = 0, k = 0
    while at < frames {
        let n = min(sizes[k % sizes.count], frames - at)
        loud.withUnsafeMutableBufferPointer { ceiling.process($0.baseAddress! + at * 2, frames: n) }
        out.append("ceilgain|\(k)|\(f6(ceiling.gainDB))")
        at += n
        k += 1
    }
    for i in stride(from: 0, to: frames, by: 101) {
        out.append("ceil|\(i)|\(f6(Double(loud[i * 2])))|\(f6(Double(loud[i * 2 + 1])))")
    }
}

// ------------------------------------------------------------ the chains --
final class Held: MusicDownSource { var musicDown = false }
let source = show(12, rate, seed: 5)
for (name, even, ceilingDB) in [("A", "gentle", nil), ("B", "firm", nil), ("C", "off", -6.0)]
    as [(String, String, Double?)] {
    let held = Held()
    let chain = ProgramChain(samplerate: rate, maxFrames: 4096, control: nil, on: true,
                             even: even, ceilingDB: ceilingDB)
    chain.heldSource = held
    out.append("chain|\(name)|ceiling|\(f6(chain.ceilingDB))")
    var data = source
    let frames = data.count / 2
    let block = 1024
    var k = 0
    for at in stride(from: 0, to: frames, by: block) {
        held.musicDown = k >= 200 && k < 260
        if k == 300 { chain.configure(on: false) }
        if k == 330 { chain.configure(on: true) }
        let n = min(block, frames - at)
        data.withUnsafeMutableBufferPointer { chain.process($0.baseAddress! + at * 2, frames: n) }
        out.append("chain|\(name)|\(k)|\(f6(chain.gainDB))|"
                   + (chain.loudness.map { String(format: "%.4f", $0) } ?? "None")
                   + "|\(f6(chain.wetMix))")
        k += 1
    }
    out.append("chain|\(name)|finite|\(py(data.allSatisfy { $0.isFinite }))")
    for i in stride(from: 0, to: frames, by: 211) {
        out.append("chains|\(name)|\(i)|\(f6(Double(data[i * 2])))|\(f6(Double(data[i * 2 + 1])))")
    }
}

print(out.joined(separator: "\n"))
