// The ring between a capture and whoever reads it, with a fill it keeps.
//
// A literal port of dropdeck/micinput.py `_Ring`, from the major release after
// Windows 3.10.1 and 4.0.1. It is used by the microphone (both of its taps),
// by every source (both of its taps) and by the send's confidence feed.
//
// The numbers live at the bottom of this file, beside the ring they belong to,
// with Windows' names.

import Foundation
import os

/// A block of audio written by one callback and drained by another.
///
/// **It keeps a target fill, because the two callbacks run on two sound
/// cards' clocks and no two clocks agree.** Until Windows 4.0.0 it had none:
/// a read took whatever was there and padded the rest with zeros, and a write
/// past the end threw the oldest away. Simulated over an hour with the clocks
/// 100 ppm apart, a microphone clocked fast arrived 230 ms late by the end and
/// then ticked as the ring overflowed, and one clocked slow ticked with a run of
/// zeros roughly every twenty seconds.
///
/// So, the way the send does it: nothing is read until the ring holds a read,
/// a write and a margin (`primed`). Over each window the lowest margin left
/// after a read is noted; more than C.ringSlackHighSeconds over the margin and
/// the excess is DROPPED, too little and a few milliseconds are played twice.
/// Either is one C.ringSpliceSeconds crossfade at the point that best matches
/// (`best`), so a steady tone comes through a correction without a step or a
/// dip. A writer that really stops is a hole, and what is left fades to
/// silence rather than stopping dead, and fades back in once the ring has
/// primed again.
///
/// This is drop and repeat, not resampling. At 100 ppm it is one splice every
/// forty to seventy seconds and the delay stays between 2 and 22 ms.
///
/// **The lock is the ring's own.** On Windows the microphone owns one lock for
/// both of its rings; here each ring locks itself, which is the same promise
/// for a reader that only ever reads one of them. An unfair lock rather than
/// NSLock, because both sides are audio callbacks.
///
/// Nothing in `push` or `pull` allocates: every scratch buffer is made here.
final class AudioRing {

    /// Frames the ring can hold. `MIC_RING_FRAMES` for the microphone and the
    /// sources, half a second at the send's rate for the confidence feed.
    let room: Int
    private let buf: UnsafeMutablePointer<Float>
    private var writeAt = 0
    private var have = 0

    /// The rate the ring is READ at, which is what turns the seconds into
    /// frames. Kept in step by whoever owns the ring: see `clear(rate:)`.
    private var readRate: Double
    /// The fill kept after the leanest read, in seconds. A microphone's and a
    /// sound card source's is C.ringMarginSeconds; a captured program's is
    /// wider, C.programRingMarginSeconds.
    private var margin: Double

    /// Corrections made, for a report and for the self test.
    private(set) var drops = 0
    private(set) var inserts = 0
    private(set) var holes = 0
    /// Reads that came up a few milliseconds short and were made whole with a
    /// repeat instead of a hole. See `rescued`.
    private(set) var rescues = 0
    private var lastRescue: Int?
    private var reads = 0

    private var isPrimed = false
    private var fresh = false
    private var largestWrite = 0
    /// Added to the margin by every hole, a write at a time, up to two. A read
    /// that is an exact multiple of the write locks the two in step, and then
    /// jitter now and again swaps which comes first: a whole write's worth of
    /// shortfall the window never saw coming. Forgotten when the ring is.
    private var extra = 0
    private var windowLeft = 0
    private var windowLow: Int?
    private var fix = 0
    private var low = 0

    // Scratch, made once. `room` frames each is the only bound that holds at
    // every rate the ring can be re-rated to.
    private let head: UnsafeMutablePointer<Float>
    private let span: UnsafeMutablePointer<Float>
    private let monoHead: UnsafeMutablePointer<Double>
    private let monoSpan: UnsafeMutablePointer<Double>
    private let energy: UnsafeMutablePointer<Double>

    private let lock: os_unfair_lock_t

    init(frames: Int, rate: Double = C.defaultSampleRate,
         margin: Double = C.ringMarginSeconds) {
        room = max(1, frames)
        readRate = rate > 0 ? rate : C.defaultSampleRate
        self.margin = margin
        buf = .allocate(capacity: room * 2)
        buf.initialize(repeating: 0, count: room * 2)
        head = .allocate(capacity: room * 2)
        head.initialize(repeating: 0, count: room * 2)
        span = .allocate(capacity: room * 2)
        span.initialize(repeating: 0, count: room * 2)
        monoHead = .allocate(capacity: room)
        monoHead.initialize(repeating: 0, count: room)
        monoSpan = .allocate(capacity: room)
        monoSpan.initialize(repeating: 0, count: room)
        energy = .allocate(capacity: room + 1)
        energy.initialize(repeating: 0, count: room + 1)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        buf.deallocate(); head.deallocate(); span.deallocate()
        monoHead.deallocate(); monoSpan.deallocate(); energy.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // ------------------------------------------------------------- outside ---

    var available: Int {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return have
    }

    var primed: Bool {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return isPrimed
    }

    var rate: Double {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return readRate
    }

    /// The margin holes have taught it, in frames. For the self test.
    var learntFrames: Int {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return extra
    }

    var marginSeconds: Double {
        get {
            os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
            return margin
        }
        set {
            os_unfair_lock_lock(lock); margin = newValue; os_unfair_lock_unlock(lock)
        }
    }

    /// Empty it, and prime afresh. With a rate, the ring is read at that rate
    /// from now on, which is what its fill target is measured in.
    func clear(rate: Double? = nil) {
        os_unfair_lock_lock(lock)
        if let rate, rate > 0 { readRate = rate }
        clearLocked()
        os_unfair_lock_unlock(lock)
    }

    /// A tap nobody is taking starts again from empty, so turning it back on
    /// primes afresh rather than playing what was left in it. Windows'
    /// `MicInput._forget`.
    func forget() {
        os_unfair_lock_lock(lock)
        if have > 0 || isPrimed { clearLocked() }
        os_unfair_lock_unlock(lock)
    }

    /// Called from the capture callback. Never blocks for long.
    func push(_ source: UnsafePointer<Float>, count n: Int) {
        guard n > 0 else { return }
        os_unfair_lock_lock(lock)
        // Windows takes the FIRST `room` frames of a block bigger than the
        // ring, and so does this.
        let count = min(n, room)
        if count > largestWrite { largestWrite = count }
        let end = writeAt + count
        if end <= room {
            (buf + writeAt * 2).update(from: source, count: count * 2)
        } else {
            let first = room - writeAt
            (buf + writeAt * 2).update(from: source, count: first * 2)
            buf.update(from: source + first * 2, count: (count - first) * 2)
        }
        writeAt = end % room
        have = min(room, have + count)
        os_unfair_lock_unlock(lock)
    }

    /// Exactly `count` frames into `out`, which is overwritten: what the ring
    /// has, corrected, or silence while it primes. Never blocks for long.
    func pull(_ out: UnsafeMutablePointer<Float>, count frames: Int) {
        out.update(repeating: 0, count: max(0, frames) * 2)
        guard frames > 0 else { return }
        os_unfair_lock_lock(lock)
        read(frames, into: out)
        os_unfair_lock_unlock(lock)
    }

    // -------------------------------------------------------------- inside ---
    // Everything below runs with the lock held.

    private func restart() {
        isPrimed = false
        fresh = false
        largestWrite = 0
        extra = 0
        windowLeft = 0
        windowLow = nil
        fix = 0
        low = 0
        lastRescue = nil
    }

    private func clearLocked() {
        buf.update(repeating: 0, count: room * 2)
        writeAt = 0
        have = 0
        restart()
    }

    /// Seconds to frames at the read rate, at least one. Python's `round` is
    /// to the nearest even, and so is this.
    private func f(_ seconds: Double) -> Int {
        max(1, Int((seconds * readRate).rounded(.toNearestOrEven)))
    }

    /// `count` frames from `offset` past the read point, into `dst`. A
    /// negative offset is audio already read, which stays in the buffer until
    /// a write comes round to it. That is what a repeat is made of.
    private func peek(_ offset: Int, _ count: Int, into dst: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        var at = ((writeAt - have + offset) % room + room) % room
        var done = 0
        while done < count {
            let run = min(count - done, room - at)
            (dst + done * 2).update(from: buf + at * 2, count: run * 2)
            done += run
            at = 0
        }
    }

    private func take(_ count: Int, into dst: UnsafeMutablePointer<Float>) {
        peek(0, count, into: dst)
        have -= count
    }

    /// `np.linspace(a, b, n)` for the i-th of n, as float32.
    @inline(__always)
    private func line(_ a: Double, _ b: Double, _ i: Int, _ n: Int) -> Float {
        if n <= 1 { return Float(a) }
        if i == n - 1 { return Float(b) }
        return Float(Double(i) * ((b - a) / Double(n - 1)) + a)
    }

    private func read(_ frames: Int, into out: UnsafeMutablePointer<Float>) {
        let marginFrames = f(margin) + extra
        let splice = min(f(C.ringSpliceSeconds), frames / 2)
        if !isPrimed {
            // One read, one write and the margin. Less, and the first window
            // runs dry before the floor has been measured.
            var need = frames + largestWrite + marginFrames
            if need > room {
                // Bigger than the ring can ever hold, so it could never prime
                // and would be silence for ever. It is handed whatever there
                // is, as the ring always did.
                need = 1
            }
            if have < need { return }
            isPrimed = true
            fresh = true
            windowLeft = f(C.ringWindowSeconds)
            windowLow = nil
            fix = 0
        }
        reads += frames
        if have < frames {
            if rescued(frames, splice, marginFrames, into: out) { return }
            // The writer stopped. What is here fades out so the gap is a
            // silence and not a click, and the ring primes again.
            let got = have
            if got > 0 {
                take(got, into: out)
                let fade = max(1, min(fresh ? got / 2 : got, splice))
                for i in 0..<fade {
                    let g = line(1.0, 0.0, i, fade)
                    let at = (got - fade + i) * 2
                    out[at] *= g
                    out[at + 1] *= g
                }
                if fresh {
                    for i in 0..<fade {
                        let g = line(0.0, 1.0, i, fade)
                        out[i * 2] *= g
                        out[i * 2 + 1] *= g
                    }
                }
            }
            fresh = false
            holes += 1
            isPrimed = false
            extra = min(extra + largestWrite, 2 * largestWrite)
            return
        }
        let slack = have - frames
        if windowLow == nil || slack < windowLow! { windowLow = slack }
        windowLeft -= frames
        if windowLeft <= 0 { decide(marginFrames) }
        if fix != 0 && splice >= 16 {
            spliced(frames, splice, into: out)
        } else {
            take(frames, into: out)
        }
        if fresh {
            let fade = max(1, splice)
            for i in 0..<fade {
                let g = line(0.0, 1.0, i, fade)
                out[i * 2] *= g
                out[i * 2 + 1] *= g
            }
            fresh = false
        }
    }

    /// A read a little short, made whole by playing a few ms twice.
    ///
    /// Mark, 24 November 2026: with one callback in a hundred 4 ms late, a
    /// microphone clocked 30 to 100 ppm slow still met one read an hour that
    /// found the ring a few milliseconds short, and that was a 21 ms hole.
    /// Every hole also taught the ring a whole write more margin. So a read
    /// that is short while the ring is running, with at least a crossfade's
    /// worth to hand, is filled from audio already played, at the point that
    /// best matches, crossfaded in exactly as an insert is: the shortfall plus
    /// the whole margin, so the next read is not short too. No margin is learnt
    /// from one. A second within a minute is no longer a hiccup, so that one
    /// teaches the ring a write more margin, as a hole does. A short read
    /// within a window of a rescue is a writer that has really stopped, and is
    /// a hole, as it always was. False when it cannot be done.
    private func rescued(_ frames: Int, _ spliceWanted: Int, _ marginFrames: Int,
                         into out: UnsafeMutablePointer<Float>) -> Bool {
        let got = have
        let short = frames - got
        let splice = min(spliceWanted, got)
        if !isPrimed || fresh || splice < 32 { return false }
        let since: Int? = lastRescue.map { reads - $0 }
        if let since, since < f(C.ringWindowSeconds) { return false }
        let search = f(C.ringSearchSeconds)
        let history = room - got - splice
        let least = short + marginFrames
        let most = min(least + search, history)
        if most < least { return false }
        peek(0, splice, into: head)
        let spanLength = most - least + splice
        peek(-most, spanLength, into: span)
        let back = most - best(spanLength, splice)
        peek(-back, frames, into: out)
        have -= frames - back
        crossfade(out, splice)
        if let since, Double(since) < 60 * readRate {
            extra = min(extra + largestWrite, 2 * largestWrite)
        }
        rescues += 1
        lastRescue = reads
        fix = 0
        return true
    }

    /// At the end of a window: is the ring holding too much, or too little.
    private func decide(_ marginFrames: Int) {
        let lowest = windowLow
        windowLeft = f(C.ringWindowSeconds)
        windowLow = nil
        guard let lowest else { return }
        // The lowest the window went is what a drop is measured against: the
        // fill at the moment of the drop may be a whole write above it.
        low = lowest
        if lowest > marginFrames + f(C.ringSlackHighSeconds) {
            fix = lowest - marginFrames
        } else if lowest < f(C.ringSlackLowSeconds) + extra {
            fix = -(marginFrames - lowest)
        }
    }

    /// One read with a correction in it: a drop, or a repeat.
    ///
    /// The length is the asked for one give or take C.ringSearchSeconds,
    /// which is half the period of a 100 Hz voice either way, so there is
    /// nearly a whole period to land on. Never under half what was asked, or a
    /// slow tone's near perfect match one sample along wins every time and
    /// nothing is corrected. And always landing INSIDE the band: a drop leaves
    /// at least half the margin under the window's leanest read, and a repeat
    /// stops short of the level that would set off a drop.
    private func spliced(_ frames: Int, _ splice: Int, into out: UnsafeMutablePointer<Float>) {
        let wanted = fix
        fix = 0
        let search = f(C.ringSearchSeconds)
        let marginFrames = f(margin) + extra
        peek(0, splice, into: head)
        let want = abs(wanted)
        var least = max(1, want / 2, want - search)
        var most: Int
        if wanted > 0 {
            most = min(want + search, have - frames, low - marginFrames / 2)
        } else {
            most = min(want + search, room - have - splice,
                       marginFrames + f(C.ringSlackHighSeconds) - low)
        }
        if most < least {
            least = min(want, most)
            most = least
        }
        if most < 1 {
            take(frames, into: out)
            return
        }
        let spanLength = most - least + splice
        if wanted > 0 {
            peek(least, spanLength, into: span)
            let skip = least + best(spanLength, splice)
            peek(skip, frames, into: out)
            have -= skip + frames
            drops += 1
        } else {
            peek(-most, spanLength, into: span)
            let back = most - best(spanLength, splice)
            peek(-back, frames, into: out)
            have -= frames - back
            inserts += 1
        }
        crossfade(out, splice)
    }

    /// The first `splice` frames of `out` faded in over the read point's own
    /// audio, which is in `head`.
    private func crossfade(_ out: UnsafeMutablePointer<Float>, _ splice: Int) {
        for i in 0..<splice {
            let up = line(0.0, 1.0, i, splice)
            let down = 1.0 - up
            out[i * 2] = head[i * 2] * down + out[i * 2] * up
            out[i * 2 + 1] = head[i * 2 + 1] * down + out[i * 2 + 1] * up
        }
    }

    /// Where in `span` the audio most resembles `head`. An index.
    ///
    /// Normalised cross correlation over the splice length, so a crossfade
    /// between two segments of a steady tone lands in phase rather than half
    /// cancelling. Silence matches anywhere, and gets the first.
    private func best(_ spanLength: Int, _ splice: Int) -> Int {
        if spanLength <= splice { return 0 }
        var any = false
        for i in 0..<splice {
            let a = Double(head[i * 2] + head[i * 2 + 1])
            monoHead[i] = a
            if a != 0 { any = true }
        }
        if !any { return 0 }
        energy[0] = 0
        for i in 0..<spanLength {
            let s = Double(span[i * 2] + span[i * 2 + 1])
            monoSpan[i] = s
            energy[i + 1] = energy[i] + s * s
        }
        var bestAt = 0
        var bestScore = -Double.infinity
        for k in 0...(spanLength - splice) {
            var dot = 0.0
            for j in 0..<splice { dot += monoSpan[k + j] * monoHead[j] }
            let norm = max(energy[k + splice] - energy[k], 0.0).squareRoot()
            let score = dot / (norm + 1e-9)
            if score > bestScore { bestScore = score; bestAt = k }
        }
        return bestAt
    }
}

// ------------------------------------------------ a source follows the card ---

extension BaseSource {

    /// The main output moved to a card with another rate. Follow it. True if
    /// the rate changed.
    ///
    /// Setting `outputRate` empties and re-rates both rings, the capture
    /// callback's converter follows the new rate on its next block, and the
    /// hold back is lined up again in frames of the new rate. Windows reopens
    /// the capture to the same end; a Mac capture is opened at the card's own
    /// rate whatever the output is, so there is nothing to reopen.
    @discardableResult
    func setOutputRate(_ rate: Double) -> Bool {
        guard rate > 0, abs(rate - outputRate) > 0.5 else { return false }
        outputRate = rate
        syncDelay()
        return true
    }
}

// ------------------------------------------------------------- the numbers ---

extension C {
    /// Stop everything with the stop fade off is still this long, rather than
    /// the next sample being zero whatever the last one was: measured on
    /// Windows, a tone at -3 dBFS stepped to nothing in one sample, a click on
    /// every Stop everything. Windows' ABRUPT_STOP_SECONDS.
    static let abruptStopSeconds: Double = 0.005

    /// The fill a microphone's or a sound card source's ring keeps after its
    /// leanest read. It is delay in the presenter's own ears, so it is short.
    static let ringMarginSeconds: Double = 0.005
    /// More than this above the margin, and the excess is dropped.
    static let ringSlackHighSeconds: Double = 0.005
    /// Less than this, and a little is played twice.
    static let ringSlackLowSeconds: Double = 0.0015
    /// The crossfade at every correction.
    static let ringSpliceSeconds: Double = 0.005
    /// How far either way a correction looks for a matching point.
    static let ringSearchSeconds: Double = 0.005
    /// How long the ring watches its fill before deciding.
    static let ringWindowSeconds: Double = 1.0

    /// The margin a PROGRAM's ring keeps, which is wider than a microphone's.
    /// A program's goes on air and is heard by nobody live, and a game keeps
    /// its capture thread waiting for longer than 5 ms. Simulated with one
    /// wake in a hundred 10 to 20 ms late: 36 splices and half a hole a minute
    /// at 5 ms, none at 30.
    static let programRingMarginSeconds: Double = 0.03

    /// The silence a monitor card's rate converter starts with: the most it
    /// ever holds back, so it never runs short after that. See RateAdapter.
    static let monitorResamplePadSeconds: Double = 0.011
}
