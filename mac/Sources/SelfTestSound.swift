// Checks for the audio plumbing Windows fixed in 3.10.1, 4.0.0 and 4.0.1: the
// drift ring, the monitor card's rate converter, Stop everything's ramp, the
// bed that comes in already ducked, the programme bus that cuts once rather
// than crackling, the dead ring, the cards a board names that are not here or
// will not open, and the guard that stops the send hearing itself.
//
// Everything here runs with no sound card: cards and devices are handed in as
// tables. Run from `runSendChecks`.

import Foundation
import CoreAudio

extension SelfTest {

    func runSoundChecks() {
        testDriftRing()
        testRateAdapter()
        testStopAndDuck()
        testAirBusCut()
        testCardsNotHere()
        testLoopGuard()
        testFollowRate()
    }

    // ------------------------------------------------------------- helpers ---

    fileprivate func toneBlock(_ frames: Int, from start: Int, freq: Double, amp: Double,
                               rate: Double = 48000) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let v = Float(amp * sin(2 * Double.pi * freq * Double(start + i) / rate))
            out[i * 2] = v
            out[i * 2 + 1] = v
        }
        return out
    }

    fileprivate func leftOf(_ ring: AudioRing, _ frames: Int) -> [Float] {
        var buf = [Float](repeating: 0, count: frames * 2)
        buf.withUnsafeMutableBufferPointer { ring.pull($0.baseAddress!, count: frames) }
        return stride(from: 0, to: frames * 2, by: 2).map { buf[$0] }
    }

    fileprivate func crossings(_ x: [Float]) -> Int {
        var n = 0
        for i in 1..<x.count where (x[i - 1] < 0) != (x[i] < 0) { n += 1 }
        return n
    }

    // ------------------------------------------------------------ the ring ---

    fileprivate func testDriftRing() {
        out.append("The ring that keeps a fill between two clocks (Windows 4.0.1)")
        let rate = 48000.0

        // Nothing comes out until a read, a write and the margin are in hand.
        let fresh = AudioRing(frames: C.micRingFrames, rate: rate)
        let small = toneBlock(480, from: 0, freq: 440, amp: 0.5)
        small.withUnsafeBufferPointer { fresh.push($0.baseAddress!, count: 480) }
        let early = leftOf(fresh, 480)
        check("a ring that has not primed hands back silence, not half a block",
              early.allSatisfy { $0 == 0 } && !fresh.primed && fresh.available == 480)
        small.withUnsafeBufferPointer { fresh.push($0.baseAddress!, count: 480) }
        small.withUnsafeBufferPointer { fresh.push($0.baseAddress!, count: 480) }
        let first = leftOf(fresh, 480)
        check("primed, the first read fades in from nothing rather than starting with a step",
              fresh.primed && first[0] == 0 && first.map(abs).max()! > 0.4)
        fresh.forget()
        check("a tap nobody is taking is forgotten and primes afresh",
              fresh.available == 0 && !fresh.primed)

        // Windows' S10: a read a few ms short is a repeat, not a 21 ms hole.
        let ring = AudioRing(frames: C.micRingFrames, rate: rate)
        let w = 2 * Double.pi * 440.0 / rate
        var phase = 0
        func write() {
            let block = toneBlock(512, from: phase, freq: 440, amp: 0.5)
            block.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 512) }
            phase += 512
        }
        var heard: [Float] = []
        for i in 0..<400 {
            write()
            heard += leftOf(ring, 480)
            if i % 15 == 14 { heard += leftOf(ring, 480) }
        }
        let learnt = ring.learntFrames
        for _ in 0..<200 {
            if 480 + 100 <= ring.available && ring.available <= 480 + 400 { break }
            if ring.available > 480 + 400 { heard += leftOf(ring, 480) } else { write() }
        }
        heard += leftOf(ring, 480)
        let inHand = ring.available
        let before = (ring.holes, ring.learntFrames)
        let short = leftOf(ring, 480)
        heard += short
        let after = (ring.holes, ring.learntFrames)
        for _ in 0..<200 { write(); heard += leftOf(ring, 480) }
        let x = Array(heard[Int(rate / 2)...])
        var zeros = 0, longest = 0
        for v in x { zeros = v == 0 ? zeros + 1 : 0; longest = max(longest, zeros) }
        var residual: Float = 0
        let k = Float(2 * cos(w))
        for i in 2..<x.count { residual = max(residual, abs(x[i] - k * x[i - 1] + x[i - 2])) }
        check("the case is real: the read had less than it asked for",
              inHand >= 32 && inHand < 480, "\(inHand)")
        check("a read that comes up short is made whole: no hole, and no margin learnt",
              before == after && learnt == 0 && ring.rescues >= 1
              && short.map(abs).max()! > 0.4,
              "\(before) to \(after), learnt \(learnt), rescues \(ring.rescues)")
        check("and what it plays is the tone, spliced in phase: no zeros, no step",
              longest == 0 && residual < 0.05, "\(longest) zeros, residual \(residual)")
        let holes = ring.holes
        for _ in 0..<40 { _ = leftOf(ring, 480) }
        check("a writer that has really stopped is still a hole", ring.holes > holes)

        // Clocks 100 ppm apart: a correction, never a hole.
        func drift(_ ppm: Double) -> AudioRing {
            let r = AudioRing(frames: C.micRingFrames, rate: rate)
            let period = 0.010 * (1 - ppm * 1e-6)
            var tRead = 0.0
            var written = 0
            var buf = [Float](repeating: 0, count: 960)
            while tRead < 120 {
                while tRead + 0.010 <= Double(written) * period {
                    buf.withUnsafeMutableBufferPointer { r.pull($0.baseAddress!, count: 480) }
                    tRead += 0.010
                }
                let block = toneBlock(480, from: written * 480, freq: 440, amp: 0.5)
                block.withUnsafeBufferPointer { r.push($0.baseAddress!, count: 480) }
                written += 1
            }
            return r
        }
        let fast = drift(100)
        let slow = drift(-100)
        check("a writer clocked fast has the excess dropped, with no hole",
              fast.drops >= 1 && fast.holes == 0, "\(fast.drops) drops, \(fast.holes) holes")
        check("and one clocked slow never runs dry",
              slow.holes == 0, "\(slow.holes) holes")

        // Windows' jittery case: 10 ms packets, one in fifty 12 to 25 ms late.
        func jittery(_ margin: Double) -> AudioRing {
            let r = AudioRing(frames: C.micRingFrames, rate: rate, margin: margin)
            var state: UInt64 = 7
            func random() -> Double {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Double(state >> 11) / Double(UInt64(1) << 53)
            }
            var tRead = 0.0
            var written = 0
            var buf = [Float](repeating: 0, count: 960)
            while tRead < 120 {
                let late = random() < 0.02 ? 0.012 + random() * 0.013 : 0.0
                while tRead + 0.010 <= Double(written) * 0.010 + late {
                    buf.withUnsafeMutableBufferPointer { r.pull($0.baseAddress!, count: 480) }
                    tRead += 0.010
                }
                let block = toneBlock(480, from: written * 480, freq: 440, amp: 0.5)
                block.withUnsafeBufferPointer { r.push($0.baseAddress!, count: 480) }
                written += 1
            }
            return r
        }
        let narrow = jittery(C.ringMarginSeconds)
        let wide = jittery(C.programRingMarginSeconds)
        let narrowFixes = narrow.holes + narrow.rescues + narrow.inserts
        let wideFixes = wide.holes + wide.rescues + wide.inserts
        check("with a late writer now and again, the program margin splices far less",
              wideFixes < narrowFixes, "5 ms: \(narrowFixes), 30 ms: \(wideFixes)")
        check("and makes no holes at all", wide.holes == 0, "\(wide.holes)")

        // Which margin each kind keeps.
        var program = SourceConfig()
        program.kind = "process"
        let device = SourceConfig()
        check("a captured program's rings keep \(Int(C.programRingMarginSeconds * 1000)) ms",
              ProcessSource(config: program).airRing.marginSeconds == C.programRingMarginSeconds
              && ProcessSource(config: program).monitorRing.marginSeconds
                == C.programRingMarginSeconds)
        check("a sound card source's keep \(Int(C.ringMarginSeconds * 1000)) ms, like the microphone",
              DeviceSource(config: device).airRing.marginSeconds == C.ringMarginSeconds)
        out.append("")
    }

    // -------------------------------------------------- the monitor's rate ---

    fileprivate func testRateAdapter() {
        out.append("The card you listen on at another rate keeps the pitch (Windows 4.0.0)")

        // A 1000 Hz tone at 48000, heard on a card at 44100.
        let adapter = RateAdapter(sourceRate: 48000, rate: 44100)
        var at = 0
        var heard: [Float] = []
        var block = [Float](repeating: 0, count: 441 * 2)
        for _ in 0..<300 {
            block.withUnsafeMutableBufferPointer { b in
                adapter.read(frames: 441, into: b.baseAddress!) { count, into in
                    let t = toneBlock(count, from: at, freq: 1000, amp: 0.3)
                    at += count
                    for i in 0..<(count * 2) { into[i] = t[i] }
                }
            }
            heard += stride(from: 0, to: 882, by: 2).map { block[$0] }
        }
        let last = crossings(Array(heard[(heard.count - 44100)...]))
        check("a 1000 Hz voice is still 1000 Hz on a 44.1 kHz card (was 943 Hz)",
              abs(last - 2000) <= 4, "\(last) crossings a second, 2000 wanted")
        check("and no block comes up short", adapter.short == 0, "\(adapter.short)")

        // One NaN or infinity does not silence what comes after it.
        for bad in [Float.nan, Float.infinity] {
            let a = RateAdapter(sourceRate: 48000, rate: 44100)
            var pos = 0
            var got: [Float] = []
            for _ in 0..<200 {
                block.withUnsafeMutableBufferPointer { b in
                    a.read(frames: 441, into: b.baseAddress!) { count, into in
                        var t = toneBlock(count, from: pos, freq: 440, amp: 0.3)
                        if pos <= 4800 && 4800 < pos + count { t[(4800 - pos) * 2] = bad }
                        pos += count
                        for i in 0..<(count * 2) { into[i] = t[i] }
                    }
                }
                got += stride(from: 0, to: 882, by: 2).map { block[$0] }
            }
            let tail = Array(got[44100...])
            let rms = sqrt(tail.map { Double($0 * $0) }.reduce(0, +) / Double(tail.count))
            check("after one \(bad), the conversion is finite and still carries the tone",
                  tail.allSatisfy { $0.isFinite } && rms > 0.1, "rms \(rms)")
        }

        // Through the group: hearing the send, at the send's rate, on a card
        // at another rate. The confidence feed is the member Windows fixed.
        let group = SourceGroup()
        let confidence = Confidence(frames: 24000, rate: 48000)
        confidence.start()
        group.extras = [confidence]
        var written = 0
        var ears: [Float] = []
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: 441 * 2)
        defer { buf.deallocate() }
        for _ in 0..<300 {
            let t = toneBlock(480, from: written, freq: 1000, amp: 0.3)
            t.withUnsafeBufferPointer { confidence.offer($0.baseAddress!, frames: 480) }
            written += 480
            group.readMonitor(frames: 441, rate: 44100, into: buf)
            ears += stride(from: 0, to: 882, by: 2).map { buf[$0] }
        }
        let heardSend = crossings(Array(ears[(ears.count - 44100)...]))
        check("hearing the send on a 44.1 kHz card keeps its pitch",
              abs(heardSend - 2000) <= 4, "\(heardSend) crossings a second")
        var zeros = 0, longest = 0
        for v in ears[(ears.count - 44100)...] { zeros = v == 0 ? zeros + 1 : 0; longest = max(longest, zeros) }
        check("and without gaps", longest < 3, "\(longest) zeros in a row")
        out.append("")
    }

    // ------------------------------------------------- stop, and the duck ---

    fileprivate func testStopAndDuck() {
        out.append("Stop everything ramps, and a bed under an open microphone starts ducked")
        let rate = 48000.0
        let frames = 512
        let cache = DecodeCache(rate: rate)
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { buf.deallocate() }
        let steady = [Float](repeating: 0.5, count: Int(rate) * 2)

        let mixer = Mixer(key: "stop", deviceUID: nil, sampleRate: rate,
                          duckBus: DuckBus(), cache: cache)
        mixer.ducking = false
        mixer.sfxGain = 1.0
        mixer.playSamples(slotIndex: 0, samples: steady, bus: C.busSFX, name: "a", gain: 1.0)
        mixer.render(frames: frames, into: buf)
        let stopped = mixer.stopAll(fadeOut: 0.0)
        mixer.render(frames: frames, into: buf)
        var step: Float = 0
        for i in 1..<frames { step = max(step, abs(buf[i * 2] - buf[(i - 1) * 2])) }
        check("with the stop fade off, Stop everything still ramps: no step, no click",
              stopped == 1 && buf[0] > 0.4 && step < 0.01 && abs(buf[(frames - 1) * 2]) < 0.01,
              "first \(buf[0]), largest step \(step)")

        mixer.playSamples(slotIndex: 0, samples: steady, bus: C.busSFX, name: "b", gain: 1.0)
        mixer.render(frames: frames, into: buf)
        mixer.stopAll(fadeOut: 0.0, atOnce: true)
        check("taking a card down stops every voice at once", mixer.playingNames.isEmpty)

        // A bed started under an open microphone.
        let bus = DuckBus()
        let ducker = Mixer(key: "beds", deviceUID: nil, sampleRate: rate, duckBus: bus, cache: cache)
        ducker.ducking = true
        ducker.duckDB = C.defaultDuckDB
        ducker.bedGain = 1.0
        bus.publish(micDuckKey, true)
        ducker.render(frames: frames, into: buf)          // nothing playing yet
        ducker.playSamples(slotIndex: 40, samples: steady, bus: C.busBed, name: "bed", gain: 1.0)
        ducker.render(frames: frames, into: buf)
        let wanted = 0.5 * Double(dbToGain(C.defaultDuckDB))
        check("a bed started under an open microphone comes in already ducked",
              near(Double(buf[0]), wanted, 0.01), String(format: "%.3f wanted %.3f", buf[0], wanted))
        bus.publish(micDuckKey, false)
        out.append("")
    }

    // ------------------------------------------------- the programme bus ---

    fileprivate func testAirBusCut() {
        out.append("A full programme bus cuts once instead of crackling (Windows 4.0.1)")
        let rate = 48000.0
        let block = [Float](repeating: 0.5, count: 480 * 2)
        let readBuf = UnsafeMutablePointer<Float>.allocate(capacity: 480 * 2)
        defer { readBuf.deallocate() }

        let cutting = AirBus(sampleRate: rate, seconds: 1.0, cut: true)
        let plain = AirBus(sampleRate: rate, seconds: 1.0)
        for _ in 0..<150 {
            block.withUnsafeBufferPointer {
                cutting.write(key: "main", samples: $0.baseAddress!, frames: 480, rate: rate)
                plain.write(key: "main", samples: $0.baseAddress!, frames: 480, rate: rate)
            }
        }
        check("a reader a second and a half behind is one cut, not a splice a block",
              cutting.cuts == 1 && cutting.dropped == 1 && cutting.available() < 48000,
              "\(cutting.cuts) cuts, \(cutting.dropped) dropped, \(cutting.available()) in hand")
        cutting.read(frames: 480, into: readBuf)
        var risen = true
        for i in 240..<480 where readBuf[i * 2] <= 0.1 { risen = false }
        check("and the read after it comes up from silence over the splice",
              readBuf[0] == 0 && risen, "\(readBuf[0])")
        check("the send and the monitor keep the old way",
              plain.cuts == 0 && plain.dropped >= 50 && plain.available() == 48000,
              "\(plain.dropped) dropped")

        // A dead card's residue no longer pins the stream (Windows, 10 Sept).
        let patient = AirBus(sampleRate: rate, seconds: 0.05)
        block.withUnsafeBufferPointer {
            patient.write(key: "old mixer", samples: $0.baseAddress!, frames: 100, rate: rate)
            patient.write(key: "new mixer", samples: $0.baseAddress!, frames: 480, rate: rate)
        }
        Thread.sleep(forTimeInterval: 0.08)
        block.withUnsafeBufferPointer {
            patient.write(key: "new mixer", samples: $0.baseAddress!, frames: 480, rate: rate)
        }
        check("a ring nobody writes to is removed whatever is left in it",
              patient.available() == 960, "\(patient.available())")
        out.append("")
    }

    // --------------------------------------------------------- the cards ---

    fileprivate func testCardsNotHere() {
        out.append("Cards that are not here, or will not open (Windows 3.10.1)")

        // This pretend Mac has a main card, a desk and headphones. Its default
        // output is a card some boards name by its own UID.
        let table: [String: AudioDeviceID] = ["main-card": 1, "desk": 2, "headphones": 3,
                                              "built-in": 9]
        let cards = Cards(resolve: { uid in uid.map { table[$0] } ?? 9 },
                          name: { ["desk": "Desk", "headphones": "Headphones"][$0] })

        let gone = MixerGroup(mainDeviceUID: "main-card",
                              bankDevices: [C.bankBeds: "unplugged desk"],
                              monitorDeviceUID: "unplugged headphones", cards: cards)
        gone.settle()
        check("a bank card that is not here plays on the main output, not the system default",
              gone.bankMixer[C.bankBeds] === gone.primary && gone.mixers.count == 1
              && gone.plan.missingBanks[C.bankBeds] == "unplugged desk")
        check("a monitor card that is not here is no monitor card",
              gone.monitor == nil && gone.monitorMixer === gone.primary
              && gone.plan.missingMonitor == "unplugged headphones")
        let noMain = MixerGroup(mainDeviceUID: "not here", bankDevices: [:], cards: cards)
        noMain.settle()
        check("a main card that is not here is the system default, said by name",
              noMain.plan.main == nil && noMain.plan.missingMain == "not here")

        let sameCard = MixerGroup(mainDeviceUID: nil, bankDevices: [C.bankBeds: "built-in"],
                                  monitorDeviceUID: "built-in", cards: cards)
        sameCard.settle()
        check("the default card named by its own UID is the main mixer, not a second one",
              sameCard.mixers.count == 1 && sameCard.monitorMixer === sameCard.primary
              && sameCard.bankMixer[C.bankBeds] === sameCard.primary,
              "\(sameCard.mixers.count) mixers")

        // What opening a board compares, so it rebuilds only when it must.
        let wanted = MixerGroup.plan(main: "main-card", banks: [C.bankBeds: "unplugged desk"],
                                     monitor: "unplugged headphones", cards: cards)
        check("the same board again needs no rebuild", wanted.sameCards(as: gone.plan))
        let other = MixerGroup.plan(main: "main-card", banks: [C.bankBeds: "desk"],
                                    monitor: nil, cards: cards)
        check("a board with another card does", !other.sameCards(as: gone.plan))

        // Cards present that will not open, each said in Windows' words.
        let routed = MixerGroup(mainDeviceUID: nil, bankDevices: [C.bankBeds: "desk"],
                                monitorDeviceUID: "headphones", cards: cards)
        routed.settle()
        check("cards that are here are each a mixer of their own",
              routed.mixers.count == 3 && routed.monitor !== routed.primary)
        let desk = routed.bankMixer[C.bankBeds]!
        routed.fallBack(from: [desk], open: false)
        check("a bank card that would not open goes to the default, and says so",
              routed.problems == ["Desk could not be opened, so those sounds are going to "
                                  + "the default output instead"]
              && routed.bankMixer[C.bankBeds] === routed.primary
              && routed.plan.banks.isEmpty, routed.problems.joined(separator: " | "))
        let ears = routed.monitor!
        routed.fallBack(from: [ears], open: false)
        check("a monitor card that would not open says check where the default is",
              routed.problems.last == "Headphones could not be opened, so what you hear is "
                + "going to the default output instead. Check where that is before you say "
                + "anything you would not broadcast"
              && routed.monitorFellBack && routed.monitor === routed.primary)
        let both = MixerGroup(mainDeviceUID: nil, bankDevices: [C.bankBeds: "desk"],
                              monitorDeviceUID: "desk", cards: cards)
        both.settle()
        both.fallBack(from: [both.monitor!], open: false)
        check("one card that was both says both",
              both.problems == ["Desk could not be opened, so those sounds and what you "
                                + "hear are both going to the default output instead"],
              both.problems.joined(separator: " | "))

        // The sentences, at startup and on the Loaded line.
        let board = Board()
        board.deviceUID = "not here"
        board.deviceName = "Studio desk"
        board.bankDevices = [C.bankBeds: "unplugged desk"]
        board.micOutputUID = "unplugged headphones"
        let plan = MixerGroup.plan(main: board.deviceUID, banks: board.bankDevices,
                                   monitor: board.micOutputUID, cards: cards)
        let said = MainWindow.cardsNotHere(plan: plan, board: board,
                                           remembered: { $0 == "unplugged desk" ? "Focusrite" : nil })
        check("each missing card is said, in Windows' words with the Mac's",
              said == [
                "This board plays through Studio desk, which is not here, so it is playing "
                    + "through the system default",
                "\(board.bankName(C.bankBeds)) goes to Focusrite, which is not here, so it "
                    + "is on the main output",
                "What you hear was set to another sound card, which is not here, so it is "
                    + "the same as the soundboard",
              ], said.joined(separator: " | "))
        out.append("")
    }

    // ----------------------------------------------------- the loop guard ---

    fileprivate func testLoopGuard() {
        out.append("The send never hears itself (Windows 4.0.0, the Mac's way)")

        let table: [String: LoopGuard.Card] = [
            "cable": .init(uid: "cable", name: "Drop Deck Audio",
                           transport: kAudioDeviceTransportTypeVirtual, parts: []),
            "headset": .init(uid: "headset", name: "USB headset",
                             transport: kAudioDeviceTransportTypeUSB, parts: []),
            "aggregate": .init(uid: "aggregate", name: "Studio",
                               transport: kAudioDeviceTransportTypeAggregate,
                               parts: ["headset", "cable"]),
            "blackhole": .init(uid: "blackhole", name: "BlackHole 2ch",
                               transport: kAudioDeviceTransportTypeUnknown, parts: []),
            "interface": .init(uid: "interface", name: "Loopback Pro interface",
                               transport: kAudioDeviceTransportTypeUSB, parts: []),
            "speakers": .init(uid: "speakers", name: "MacBook Pro Speakers",
                              transport: kAudioDeviceTransportTypeBuiltIn, parts: []),
            "lid": .init(uid: "lid", name: "MacBook Pro Microphone",
                         transport: kAudioDeviceTransportTypeBuiltIn, parts: []),
        ]
        let lookup = LoopGuard.Lookup(card: { table[$0] }, defaultOutput: { "speakers" },
                                      defaultInput: { "lid" })
        func loops(_ send: String?, _ input: String?) -> Bool {
            LoopGuard.loopsBack(sendUID: send, inputUID: input, lookup: lookup)
        }
        check("a cable's own input, sent into that cable, is refused", loops("cable", "cable"))
        check("a USB headset's own microphone, sent into its speakers, never is",
              !loops("headset", "headset"))
        check("an aggregate holding the cable is opened up and refused",
              loops("aggregate", "cable") && !loops("aggregate", "headset"))
        check("a cable that does not call itself virtual is known by its name",
              loops("blackhole", "blackhole"))
        check("a physical card is never refused, whatever it is called",
              !loops("interface", "interface"))
        check("the defaults are looked up: speakers and the lid microphone are no loop",
              !loops(nil, nil) && !loops("cable", nil))
        let cableOut = LoopGuard.Lookup(card: { table[$0] }, defaultOutput: { "cable" },
                                        defaultInput: { "lid" })
        check("and the default output is a cable when it is one",
              LoopGuard.loopsBack(sendUID: nil, inputUID: "cable", lookup: cableOut))

        let said = LoopGuard.capturesItself(sendUID: "cable",
                                            captures: [(LoopGuard.yourMicrophone, "cable"),
                                                       ("Guest", "headset")],
                                            lookup: lookup)
        check("Windows' sentence, with the Mac's names, for each one only",
              said == ["Your microphone listens to Drop Deck Audio, which hears everything "
                       + "sent into Drop Deck Audio, where your show is being sent. That "
                       + "would send the show back into itself, round and round, so it is "
                       + "refused. Choose a different input for your microphone, or send "
                       + "the show somewhere else."], said.joined(separator: " | "))

        // A source opening while the send runs: refused, and said once.
        var heard: [String] = []
        var source = SourceConfig()
        source.name = "Desk return"
        source.deviceUID = "cable"
        check("with nothing being sent, a source is never refused",
              !LoopGuard.refuses(source, lookup: lookup))
        LoopGuard.setSending(.some("cable"), say: { heard.append($0) })
        let refused = LoopGuard.refuses(source, lookup: lookup)
        let again = LoopGuard.refuses(source, lookup: lookup)
        var program = source
        program.kind = "process"
        var listenOnly = source
        listenOnly.onAir = false
        let exempt = !LoopGuard.refuses(program, lookup: lookup)
            && !LoopGuard.refuses(listenOnly, lookup: lookup)
        LoopGuard.setSending(nil, say: nil)
        check("mid send, a source on the far end of the cable is refused, and said once",
              refused && again && heard.count == 1 && heard[0].hasPrefix("Desk return listens to"),
              heard.joined(separator: " | "))
        check("a program, and a source you only hear, are never refused", exempt)
        check("a refused source's own error is Windows'",
              LoopGuard.refusedError == "refused, it would send your show back into itself")
        out.append("")
    }

    // ------------------------------------------------- following the card ---

    fileprivate func testFollowRate() {
        out.append("The microphone and every source follow the card's rate (Windows 4.0.0)")
        let mic = MicInput(duckBus: DuckBus())
        check("a closed microphone takes a new rate for when it opens",
              mic.setOutputRate(44100) && mic.outputRate == 44100)
        check("and the same rate again changes nothing", !mic.setOutputRate(44100))

        var config = SourceConfig()
        config.name = "Follower"
        config.onAir = true
        let source = OpenStandIn(config: config)
        let feed = [Float](repeating: 0.25, count: 512 * 2)
        for _ in 0..<4 {
            feed.withUnsafeBufferPointer {
                source.deliver($0.baseAddress!, frames: 512, channels: 2,
                               captureRate: source.outputRate)
            }
        }
        let moved = source.setOutputRate(44100)
        check("a source re-rates and empties both rings on a change of card",
              moved && source.outputRate == 44100 && source.airRing.rate == 44100
              && source.airRing.available == 0 && source.monitorRing.rate == 44100)
        out.append("")
    }
}
