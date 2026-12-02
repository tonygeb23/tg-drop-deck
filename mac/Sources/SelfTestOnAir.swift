// Checks for the sound Windows 4.0.0 added: the on air sound, loudness
// matching, ducking further while talking, the side a voice is on and the
// board fields that carry them. Everything is proved with no sound card, and
// the numbers asserted are Windows' tests' numbers (tests/test_4_0_1.py and
// its neighbours) wherever there was one.

import Foundation
import AVFoundation
import AppKit

extension SelfTest {

    func runOnAirChecks() {
        testProgramChain()
        testLoudness()
        testTalkDuck()
        testVoiceSide()
        testSoundBoardFields()
    }

    /// Interleaved stereo, both channels the same.
    fileprivate func sine(_ frames: Int, rate: Double, hz: Double, amp: Double,
                          start: Int = 0) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let v = Float(amp * sin(2.0 * Double.pi * hz * Double(start + i) / rate))
            out[i * 2] = v; out[i * 2 + 1] = v
        }
        return out
    }

    // -------------------------------------------------------- the chain ---

    fileprivate func testProgramChain() {
        out.append("The on air sound: a leveller, then a true peak ceiling")
        let rate = 48000.0

        check("Firm starts at minus three, the others at minus two",
              C.defaultOnAirCeiling("firm") == -3 && C.defaultOnAirCeiling("gentle") == -2
              && C.defaultOnAirCeiling("off") == -2)
        check("a chain with no ceiling given takes its plan's",
              ProgramChain(samplerate: rate, control: nil, even: "firm").ceilingDB == -3
              && ProgramChain(samplerate: rate, control: nil, even: "gentle").ceilingDB == -2)

        // Off is the show untouched, as late as the processed one.
        do {
            let chain = ProgramChain(samplerate: rate, control: nil, on: false)
            var block = [Float](repeating: 0, count: 200 * 2)
            block[0] = 0.5; block[1] = 0.5
            block.withUnsafeMutableBufferPointer { chain.process($0.baseAddress!, frames: 200) }
            let first = (0..<200).first { block[$0 * 2] != 0 }
            check("off, an impulse comes out exactly 56 samples late",
                  first == 56 && block[56 * 2] == 0.5, "\(String(describing: first))")
        }

        // Turning it off is a crossfade of 50 ms, n / 2400 a block at 48 kHz.
        do {
            let chain = ProgramChain(samplerate: rate, control: nil, on: true)
            var block = sine(512, rate: rate, hz: 440, amp: 0.1)
            chain.configure(on: false)
            block.withUnsafeMutableBufferPointer { chain.process($0.baseAddress!, frames: 512) }
            check("turning it off moves a block's worth of the crossfade",
                  near(chain.wetMix, 1.0 - 512.0 / 2400.0, 1e-9), "\(chain.wetMix)")
        }

        // Nothing that is not a number gets in.
        do {
            let chain = ProgramChain(samplerate: rate, control: nil, on: true, even: "off")
            var broken = sine(1024, rate: rate, hz: 440, amp: 0.1)
            broken[10] = .nan; broken[11] = .infinity; broken[400] = -.infinity
            broken.withUnsafeMutableBufferPointer { chain.process($0.baseAddress!, frames: 1024) }
            check("NaN and infinity in, every sample out a number",
                  broken.allSatisfy { $0.isFinite })
            var after = sine(4800, rate: rate, hz: 440, amp: 0.1, start: 1024)
            after.withUnsafeMutableBufferPointer { chain.process($0.baseAddress!, frames: 4800) }
            let peak = after[2000...].map { abs($0) }.max() ?? 0
            check("and the next block of a tone is at its level", near(Double(peak), 0.1, 0.005),
                  "\(peak)")
        }

        // The leveller, its speed and its reach.
        func level(_ even: String, amp: Double, seconds: Double, held: Bool = false)
            -> (ProgramChain, [Double]) {
            final class Held: MusicDownSource { var musicDown = false }
            let flag = Held()
            flag.musicDown = held
            let chain = ProgramChain(samplerate: rate, control: nil, even: even)
            chain.heldSource = flag
            var gains: [Double] = []
            let n = 960
            var at = 0
            var block = [Float](repeating: 0, count: n * 2)
            while Double(at) < seconds * rate {
                for i in 0..<n {
                    let v = Float(amp * sin(2.0 * Double.pi * 1000 * Double(at + i) / rate))
                    block[i * 2] = v; block[i * 2 + 1] = v
                }
                block.withUnsafeMutableBufferPointer { chain.process($0.baseAddress!, frames: n) }
                gains.append(chain.gainDB)
                at += n
            }
            return (chain, gains)
        }
        func fastest(_ gains: [Double]) -> (up: Double, down: Double) {
            var up = 0.0, down = 0.0
            for i in 1..<gains.count {
                let d = (gains[i] - gains[i - 1]) / (960.0 / rate)
                up = max(up, d); down = max(down, -d)
            }
            return (up, down)
        }
        let (_, loudGentle) = level("gentle", amp: 0.9, seconds: 12)
        let (_, quietGentle) = level("gentle", amp: 0.01, seconds: 12)
        let gentleSpeed = (fastest(loudGentle).down, fastest(quietGentle).up)
        check("Gentle comes down no faster than 3 dB a second and up no faster than 1",
              gentleSpeed.0 <= 3.0001 && gentleSpeed.1 <= 1.0001
              && gentleSpeed.0 > 2.9 && gentleSpeed.1 > 0.9, "\(gentleSpeed)")
        check("Gentle cuts no more than 10 and boosts no more than 6",
              (loudGentle.min() ?? 0) >= -10.0001 && (quietGentle.max() ?? 0) <= 6.0001
              && near(loudGentle.last ?? 0, -10, 0.01) && near(quietGentle.last ?? 0, 6, 0.01),
              "\(loudGentle.last ?? 0) \(quietGentle.last ?? 0)")
        let (_, loudFirm) = level("firm", amp: 0.9, seconds: 12)
        let (_, quietFirm) = level("firm", amp: 0.01, seconds: 12)
        let firmSpeed = (fastest(loudFirm).down, fastest(quietFirm).up)
        check("Firm moves at 6 down and 2 up, as far as 12 and 9",
              firmSpeed.0 <= 6.0001 && firmSpeed.1 <= 2.0001
              && near(loudFirm.last ?? 0, -12, 0.01) && near(quietFirm.last ?? 0, 9, 0.01),
              "\(firmSpeed) \(loudFirm.last ?? 0) \(quietFirm.last ?? 0)")
        let (_, heldGains) = level("gentle", amp: 0.9, seconds: 10, held: true)
        check("held under a duck, the leveller does not move at all",
              heldGains.allSatisfy { $0 == 0 })
        let (silentChain, silentGains) = level("gentle", amp: 0.0005, seconds: 6)
        check("music under the floor is not wound up", silentGains.allSatisfy { $0 == 0 },
              "\(silentChain.loudness ?? 0)")

        // The ceiling, at four times the rate.
        do {
            let ceiling = TruePeakCeiling(samplerate: rate, ceilingDB: -2)
            let n = 48000
            // A full scale tone at 0.45 of the rate, whose peaks fall between
            // the samples.
            var tone = [Float](repeating: 0, count: n * 2)
            for i in 0..<n {
                let v = Float(sin(2.0 * Double.pi * 0.45 * Double(i) + 0.4))
                tone[i * 2] = v; tone[i * 2 + 1] = v
            }
            tone.withUnsafeMutableBufferPointer { ceiling.process($0.baseAddress!, frames: n) }
            // A long windowed sinc at four times the rate, as a reference.
            var truePeak = 0.0
            let half = 64
            for i in stride(from: 12000, to: n - half, by: 1) {
                for q in 1..<4 {
                    let t = Double(q) / 4.0
                    var s = 0.0
                    for k in (-half + 1)...half {
                        let u = t - Double(k)
                        let w = 0.5 + 0.5 * cos(Double.pi * u / Double(half))
                        s += Double(tone[(i + k) * 2]) * sin(Double.pi * u) / (Double.pi * u) * w
                    }
                    truePeak = max(truePeak, abs(s))
                }
                truePeak = max(truePeak, Double(abs(tone[i * 2])))
            }
            let db = 20 * log10(truePeak)
            check("a full scale tone between the samples comes out under minus 2 dBTP",
                  db <= -1.95, String(format: "%.3f dBTP", db))
        }

        // The settings travel without waiting.
        do {
            let control = OnAirControl()
            control.set(on: false, even: "firm", ceilingDB: -40)
            let s = control.peek()
            check("the control clamps the ceiling and keeps the plan",
                  s?.ceilingDB == C.minOnAirCeilingDB && s?.even == 2 && s?.on == false)
            let chain = ProgramChain(samplerate: rate, control: control)
            check("a chain made under a control starts where the control is",
                  chain.wetMix == 0 && chain.ceilingDB == C.minOnAirCeilingDB)
            control.set(on: true, even: "gentle", ceilingDB: -2)
            var block = sine(480, rate: rate, hz: 440, amp: 0.1)
            block.withUnsafeMutableBufferPointer { chain.process($0.baseAddress!, frames: 480) }
            check("and follows it from the next block", chain.wetMix > 0 && chain.ceilingDB == -2)
        }

        // The mixers stop bending the air only while the on air sound is on.
        do {
            final class Grab: ProgramTap {
                var peak: Float = 0
                func write(key: String, samples: UnsafePointer<Float>, frames: Int, rate: Double) {
                    for i in 0..<(frames * 2) { peak = max(peak, abs(samples[i])) }
                }
            }
            let mixer = Mixer(key: "air", deviceUID: nil, sampleRate: rate, duckBus: DuckBus(),
                              cache: DecodeCache(rate: rate))
            mixer.ducking = false
            mixer.sfxGain = 1.0
            let grab = Grab()
            mixer.tap = grab
            mixer.airSoftClip = false
            mixer.playSamples(slotIndex: 0, samples: [Float](repeating: 0.95, count: 9600),
                              bus: C.busSFX, name: "loud", gain: 1.0)
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
            defer { buf.deallocate() }
            mixer.render(frames: 512, into: buf)
            check("with the on air sound on, the air sum is left for the ceiling",
                  near(Double(grab.peak), 0.95, 0.0001), "\(grab.peak)")
            check("and the presenter's own output is still bent",
                  buf[0] < 0.95 && buf[0] > C.softClipFrom, "\(buf[0])")
            mixer.airSoftClip = true
            grab.peak = 0
            mixer.render(frames: 512, into: buf)
            check("with it off, the air sum is bent as it always was",
                  grab.peak < 0.95 && grab.peak > C.softClipFrom, "\(grab.peak)")
        }
        let group = MixerGroup(mainDeviceUID: nil, bankDevices: [:])
        group.airSoftClip = false
        group.rebuild(mainDeviceUID: nil, bankDevices: [:])
        check("a rebuilt set of outputs keeps the air unbent", group.primary.airSoftClip == false)
        if let (key, mods) = KeyMap.menuKey(.onAirCompare) {
            check("the quick compare is on Option Shift P", key == "p" && mods == [.option, .shift])
        } else {
            check("the quick compare is on Option Shift P", false)
        }
        out.append("")
    }

    // ----------------------------------------------------------- loudness ---

    fileprivate func testLoudness() {
        out.append("Loudness, as BS.1770 measures it, and matching")
        let rate = 48000.0

        // The frequency domain weighting, by Bluestein, against a plain DFT.
        func direct(_ x: [Float], _ n: Int) -> Double {
            let bins = n / 2 + 1
            var total = 0.0
            for ch in 0..<2 {
                for k in 0..<bins {
                    var re = 0.0, im = 0.0
                    for j in 0..<n {
                        let a = -2 * Double.pi * Double((j * k) % n) / Double(n)
                        re += Double(x[j * 2 + ch]) * cos(a)
                        im += Double(x[j * 2 + ch]) * sin(a)
                    }
                    let hz = min(Double(k) * rate / Double(n), 23999)
                    let th = -2 * Double.pi * hz / 48000
                    func stage(_ b: [Double], _ a: [Double]) -> Double {
                        let br = cos(th), bi = sin(th)
                        let b2r = br * br - bi * bi, b2i = 2 * br * bi
                        let nr = b[0] + b[1] * br + b[2] * b2r, ni = b[1] * bi + b[2] * b2i
                        let dr = a[0] + a[1] * br + a[2] * b2r, di = a[1] * bi + a[2] * b2i
                        return (nr * nr + ni * ni) / (dr * dr + di * di)
                    }
                    var w = stage(KMeter.shelf.0, KMeter.shelf.1)
                        * stage(KMeter.highpass.0, KMeter.highpass.1)
                    if k > 0 { w *= 2 }
                    if n % 2 == 0 && k == bins - 1 { w /= 2 }
                    total += (re * re + im * im) * w
                }
            }
            return total / Double(n)
        }
        let meter = KMeter(maxFrames: 500)
        var worst = 0.0
        for n in [2, 7, 64, 441, 500] {
            var x = [Float](repeating: 0, count: n * 2)
            var s: UInt32 = 77
            for i in 0..<(n * 2) {
                s = s &* 1664525 &+ 1013904223
                x[i] = Float(Double(s >> 8) / 16777216.0 - 0.5)
            }
            let got = x.withUnsafeBufferPointer { meter.energy($0.baseAddress!, frames: n, rate: rate) }
            let want = direct(x, n)
            worst = max(worst, abs(got - want) / want)
        }
        check("the weighted energy agrees with a plain DFT at any length", worst < 1e-9,
              "\(worst)")

        // A -20 dBFS 997 Hz tone in both channels is -20 LUFS.
        do {
            let piece = 4800
            let m = KMeter(maxFrames: piece)
            var energies: [Double] = [], counts: [Int] = []
            for p in 0..<50 {
                let block = sine(piece, rate: rate, hz: 997, amp: 0.1, start: p * piece)
                energies.append(block.withUnsafeBufferPointer {
                    m.energy($0.baseAddress!, frames: piece, rate: rate)
                })
                counts.append(piece)
            }
            let level = Loudness.integrated(energies, counts) ?? 0
            check("a -20 dBFS tone in both channels reads -20 LUFS", near(level, -20, 0.2),
                  "\(level)")
        }

        // Windows' table.
        let table: [(Double?, Double?, Double)] = [(-6, -0.1, -12), (-30, -10, 6),
                                                   (-24, -3, 1.5), (-40, nil, 0), (-2, -1, -15)]
        check("the matched trim, Windows' table",
              table.allSatisfy { near(Loudness.matchedTrim(level: $0.0, peakDB: $0.1), $0.2, 1e-9) })

        // Which trim is played.
        let slot = Slot(index: 0)
        slot.filepath = "/tmp/a.wav"
        slot.loudness = -6; slot.peakDB = -0.1
        slot.loudnessFor = "/tmp/a.wav"; slot.loudnessStamp = [1, 2]; slot.loudnessVerified = true
        check("matching brings a loud pad down", Loudness.trimFor(slot, matching: true) == -12)
        check("and nothing with matching off", Loudness.trimFor(slot, matching: false) == 0)
        slot.trimDB = 0
        check("a trim of nought the user set wins", slot.trimSet
              && Loudness.trimFor(slot, matching: true) == 0)
        slot.trimSet = false
        slot.loudness = -30; slot.peakDB = -10; slot.loudnessVerified = false
        check("numbers not yet checked may only cut", Loudness.trimFor(slot, matching: true) == 0)
        slot.loudnessVerified = true
        check("checked numbers may raise", Loudness.trimFor(slot, matching: true) == 6)
        slot.filepath = "/tmp/b.wav"
        check("numbers for another file are not used", Loudness.trimFor(slot, matching: true) == 0)
        check("and are not saved", slot.toDict()["loudness_checked"] == nil)
        slot.filepath = "/tmp/a.wav"
        let saved = slot.toDict()
        check("numbers for the file it holds are saved, with no path",
              saved["loudness_checked"] as? Bool == true && saved["loudness"] as? Double == -30
              && (saved["loudness_stamp"] as? [NSNumber])?.map(\.int64Value) == [1, 2])
        let back = Slot.fromDict(index: 0, data: saved)
        check("and come back unchecked, for the file it names",
              back.loudnessFor == "/tmp/a.wav" && !back.loudnessVerified
              && back.loudness == -30)
        slot.clear()
        check("clearing a pad forgets its numbers and its trim was never set",
              slot.loudnessFor == nil && slot.loudness == nil && !slot.trimSet)
        check("a board from before trim_set reads a trim as set",
              Slot.fromDict(index: 0, data: ["trim_db": -3.0]).trimSet
              && !Slot.fromDict(index: 0, data: ["trim_db": 0.0]).trimSet)

        // The board file is not trusted.
        let bad: [[String: Any]] = [
            ["loudness_checked": false, "loudness_stamp": [1, 2], "loudness": -14.0, "peak_db": -1.0],
            ["loudness_checked": true, "loudness_stamp": [1], "loudness": -14.0, "peak_db": -1.0],
            ["loudness_checked": true, "loudness_stamp": [1, true], "loudness": -14.0, "peak_db": -1.0],
            ["loudness_checked": true, "loudness_stamp": [1, 2], "loudness": -80.0, "peak_db": -1.0],
            ["loudness_checked": true, "loudness_stamp": [1, 2], "loudness": 5.0, "peak_db": -9.0],
        ]
        check("numbers that could not have been measured are refused",
              bad.allSatisfy { row in
                  let s = Slot(index: 0); s.filepath = "/tmp/a.wav"
                  Loudness.take(s, from: row)
                  return s.loudnessFor == nil
              })

        // The stamp and a real measurement, off a real file.
        let folder = NSTemporaryDirectory() + "dropdeck-selftest-loudness"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = (folder as NSString).appendingPathComponent("tone.wav")
        try? FileManager.default.removeItem(atPath: path)
        var wrote = false
        if let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
           let file = try? AVAudioFile(forWriting: URL(fileURLWithPath: path),
                                       settings: format.settings),
           let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96000) {
            buf.frameLength = 96000
            for i in 0..<96000 {
                buf.floatChannelData![0][i] = Float(0.1 * sin(2 * Double.pi * 997 * Double(i) / rate))
            }
            wrote = (try? file.write(from: buf)) != nil
        }
        check("a mono file is measured as it plays, in both ears", wrote && {
            let (level, peak) = Loudness.measure(path: path)
            return near(level ?? 0, -20, 0.2) && near(peak ?? 0, -20, 0.05)
        }())
        check("a stopped measurement gives no answer",
              Loudness.measure(path: path, stop: { true }) == (nil, nil))
        check("a file has a stamp and a folder has none",
              Loudness.fileStamp(path)?.count == 2 && Loudness.fileStamp(folder) == nil)
        let pad = Slot(index: 1)
        pad.filepath = path
        check("a pad is due the first time", Loudness.due(pad))
        // -20 LUFS is 2 under the target, and its peaks leave room for that.
        check("measured, it is checked and matched", Loudness.measureInto(pad)
              && pad.loudnessVerified && pad.loudnessFor == path
              && near(Loudness.trimFor(pad, matching: true), 2, 0.3))
        pad.loudnessVerified = false
        check("on the next pass the same file is only checked again",
              !Loudness.due(pad) && pad.loudnessVerified)
        pad.loudnessStamp = [0, 0]
        check("a file that changed is forgotten at once and measured again",
              Loudness.due(pad) && pad.loudnessFor == nil)
        try? FileManager.default.removeItem(atPath: path)
        out.append("")
    }

    // ------------------------------------------------- duck while talking ---

    fileprivate func testTalkDuck() {
        out.append("Ducking further while the presenter is talking")
        let rate = 48000.0
        let frames = 480                  // 10 ms
        let floorGain = Double(dbToGain(C.defaultDuckDB))
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { buf.deallocate() }

        func setUp(depth: Double, ducking: Bool = true) -> (Mixer, DuckBus) {
            let bus = DuckBus()
            let mixer = Mixer(key: "talk", deviceUID: nil, sampleRate: rate, duckBus: bus,
                              cache: DecodeCache(rate: rate))
            mixer.ducking = ducking
            bus.ducking = ducking
            mixer.talkDuck = true
            mixer.talkDuckDB = depth
            mixer.bedGain = 1
            mixer.playSamples(slotIndex: 40, samples: [Float](repeating: 0.5, count: Int(rate) * 8),
                              bus: C.busBed, name: "bed", gain: 1)
            bus.publish(micDuckKey, true)
            // The floor first, all the way down.
            for _ in 0..<40 { mixer.render(frames: frames, into: buf) }
            return (mixer, bus)
        }

        for depth in [6.0, 18.0] {
            let (mixer, bus) = setUp(depth: depth)
            let floor = 0.5 * floorGain
            check("the open microphone's floor is there first (\(Int(depth)) dB)",
                  near(Double(buf[0]), floor, 0.002), "\(buf[0])")
            bus.publishTalk(micDuckKey, true)
            mixer.render(frames: frames, into: buf)
            mixer.render(frames: frames, into: buf)
            let partway = Double(buf[(frames - 1) * 2])
            mixer.render(frames: frames, into: buf)
            let target = floor * Double(dbToGain(-depth))
            check("talking takes it \(Int(depth)) dB further in 30 ms",
                  partway > target + 0.0005 && near(Double(buf[(frames - 1) * 2]), target, 0.0005),
                  "\(partway) then \(buf[(frames - 1) * 2]) wanted \(target)")
            check("the music is down, so the on air leveller holds", bus.musicDown)
            bus.publishTalk(micDuckKey, false)
            for _ in 0..<70 { mixer.render(frames: frames, into: buf) }
            let at700 = Double(buf[(frames - 1) * 2])
            for _ in 0..<10 { mixer.render(frames: frames, into: buf) }
            check("and back to the floor over 800 ms",
                  at700 < floor - 0.0005 && near(Double(buf[(frames - 1) * 2]), floor, 0.0005),
                  "\(at700) then \(buf[(frames - 1) * 2])")
        }

        let (off, offBus) = setUp(depth: 12, ducking: false)
        offBus.publishTalk(micDuckKey, true)
        for _ in 0..<5 { off.render(frames: frames, into: buf) }
        check("with ducking off, talking does nothing", near(Double(buf[0]), 0.5, 0.0001)
              && !offBus.musicDown, "\(buf[0])")

        // The detector, with its hold.
        let bus = DuckBus()
        let ears = TalkDetector()
        let voice = sine(frames, rate: rate, hz: 300, amp: 0.3)
        let quiet = [Float](repeating: 0, count: frames * 2)
        voice.withUnsafeBufferPointer {
            ears.listen($0.baseAddress!, frames: frames, thresholdDB: C.talkThresholdDB,
                        rate: rate, bus: bus, key: micDuckKey)
        }
        check("a voice above the gate is talking", bus.talking && ears.talking)
        for _ in 0..<39 {
            quiet.withUnsafeBufferPointer {
                ears.listen($0.baseAddress!, frames: frames, thresholdDB: C.talkThresholdDB,
                            rate: rate, bus: bus, key: micDuckKey)
            }
        }
        let held = bus.talking
        quiet.withUnsafeBufferPointer {
            ears.listen($0.baseAddress!, frames: frames, thresholdDB: C.talkThresholdDB,
                        rate: rate, bus: bus, key: micDuckKey)
        }
        check("a breath between words holds for 400 ms, then lets go", held && !bus.talking)
        bus.publishTalk("x", true); bus.publishDown("x", true); bus.publish("x", true)
        bus.forget("x")
        check("forgetting a key forgets all three things it said",
              !bus.talking && !bus.musicDown && !bus.loud)
        out.append("")
    }

    // ------------------------------------------------ the side with a voice ---

    fileprivate func testVoiceSide() {
        out.append("Which side of a two channel input the voice is on")
        let rate = 48000.0
        let frames = 480
        let picker = SidePicker()
        picker.follow(device: "test")
        let outBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { outBuf.deallocate() }
        // -20 dBFS on the left, -80 on the right, as mean squares.
        func block(_ left: Double, _ right: Double, start: Int) -> [Float] {
            let a = (2 * pow(10, left / 10)).squareRoot(), b = (2 * pow(10, right / 10)).squareRoot()
            var x = [Float](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let t = 2 * Double.pi * 300 * Double(start + i) / rate
                x[i * 2] = Float(a * sin(t)); x[i * 2 + 1] = Float(b * sin(t * 1.3))
            }
            return x
        }
        var at = 0
        var tookAt: Double?
        while at < Int(rate * 2) {
            let x = block(-20, -80, start: at)
            _ = x.withUnsafeBufferPointer {
                picker.mixDown($0.baseAddress!, frames: frames, step: 2, rate: rate, gain: 1,
                               into: outBuf)
            }
            at += frames
            if tookAt == nil && picker.weight0 == 1 && picker.weight1 == 0 {
                tookAt = Double(at) / rate
            }
        }
        check("a voice on the left alone is taken alone, after about 1.3 seconds",
              picker.side == 0 && (tookAt ?? 9) > 1.0 && (tookAt ?? 9) < 1.6,
              "\(String(describing: tookAt))")
        let x = block(-20, -80, start: at)
        _ = x.withUnsafeBufferPointer {
            picker.mixDown($0.baseAddress!, frames: frames, step: 2, rate: rate, gain: 1, into: outBuf)
        }
        check("at its full level", near(Double(outBuf[100]), Double(x[100]), 1e-6))
        for k in 0..<2 {
            let both = block(-20, -20, start: at + k * frames)
            _ = both.withUnsafeBufferPointer {
                picker.mixDown($0.baseAddress!, frames: frames, step: 2, rate: rate, gain: 1,
                               into: outBuf)
            }
        }
        check("a second voice on the right brings both back within a block and 10 ms",
              picker.side == nil && picker.weight0 == 0.5 && picker.weight1 == 0.5,
              "\(picker.weight0) \(picker.weight1)")
        picker.follow(device: "test")
        check("Command M on the same device keeps what it learned", picker.weight0 == 0.5)
        let mix: [Float] = [1.0, -0.5]
        var folded: [Float] = [0, 0]
        _ = mix.withUnsafeBufferPointer { input in
            folded.withUnsafeMutableBufferPointer { output in
                foldToStereo(input.baseAddress!, frames: 1, channels: 2, channel: .mix, gain: 1,
                             into: output.baseAddress!)
            }
        }
        check("always mixed is the plain average", folded == [0.25, 0.25])
        check("a source never picks a side",
              DeviceSource(config: { var c = SourceConfig(); c.channel = .voice; return c }())
                .foldChannel == .mix)
        check("the labels are Windows' words",
              MicChannel.voice.label == "Both, the side with a voice on it"
              && MicChannel.mix.label == "Both, always mixed"
              && MicChannel.allCases.first == .voice && MicChannel.allCases.last == .stereo)
        out.append("")
    }

    // ----------------------------------------------------- the board file ---

    fileprivate func testSoundBoardFields() {
        out.append("The board fields for the on air sound and matching")
        let fresh = Board()
        check("a new board has the on air sound and matching on, and voice",
              fresh.onAirOn && fresh.matchLoudness && fresh.micChannel == .voice
              && !fresh.talkDuck && fresh.talkDuckDB == 6 && fresh.onAirEven == "gentle"
              && fresh.onAirCeilingDB == -2)
        let old = Board.from(dict: [:], relativeTo: nil)
        check("a board from before them keeps the sound it had",
              !old.onAirOn && !old.matchLoudness && old.micChannel == .mix && !old.talkDuck)
        let demo = Board.from(dict: [:], relativeTo: nil)
        demo.freshSound([:])
        check("the shipped demo is a new board to whoever opens it",
              demo.onAirOn && demo.matchLoudness && demo.micChannel == .voice)
        func loaded(_ d: [String: Any]) -> Board { Board.from(dict: d, relativeTo: nil) }
        check("average is mix, unknown is mix, stereo stays",
              loaded(["mic_channel": "average"]).micChannel == .mix
              && loaded(["mic_channel": "junk"]).micChannel == .mix
              && loaded(["mic_channel": "voice"]).micChannel == .voice
              && loaded(["mic_channel": "stereo"]).micChannel == .stereo)
        check("the talk depth is clamped, made positive, and defaulted",
              loaded(["talk_duck_db": -30.0]).talkDuckDB == 18
              && loaded(["talk_duck_db": 0.2]).talkDuckDB == 1
              && loaded(["talk_duck_db": "x"]).talkDuckDB == 6
              && loaded(["talk_duck": 1]).talkDuck == false
              && loaded(["talk_duck": true]).talkDuck == true)
        check("Firm without a ceiling starts at minus three; a ceiling is clamped",
              loaded(["onair_even": "firm"]).onAirCeilingDB == -3
              && loaded(["onair_ceiling_db": 5.0]).onAirCeilingDB == 0
              && loaded(["onair_even": "loud"]).onAirEven == "gentle"
              && loaded(["onair_on": "yes"]).onAirOn == false)
        fresh.onAirEven = "firm"; fresh.onAirCeilingDB = -4.5; fresh.talkDuck = true
        fresh.talkDuckDB = 9; fresh.matchLoudness = false
        let dict = fresh.toDict()
        check("all six are written, and the voice channel",
              dict["onair_on"] as? Bool == true && dict["onair_even"] as? String == "firm"
              && dict["onair_ceiling_db"] as? Double == -4.5 && dict["talk_duck"] as? Bool == true
              && dict["talk_duck_db"] as? Double == 9 && dict["match_loudness"] as? Bool == false
              && dict["mic_channel"] as? String == "voice")
        let copy = Board()
        copy.replaceContents(with: Board.from(dict: dict, relativeTo: nil))
        check("and a board opened over another carries them",
              copy.onAirEven == "firm" && copy.onAirCeilingDB == -4.5 && copy.talkDuck
              && copy.talkDuckDB == 9 && !copy.matchLoudness && copy.micChannel == .voice)
        out.append("")
    }
}
