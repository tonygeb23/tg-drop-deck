// Two things the microphone learned in Windows 4.0.0: which side of a two
// channel input the voice is on, and whether the presenter is talking right
// now. Ports of `MicInput._mix_down`, `_judge_sides` and `_listen_for_talk`
// in dropdeck/micinput.py, with Windows' numbers (ConstantsSound.swift).
//
// Both run in the capture callback, so neither allocates, locks or logs.

import Foundation

extension MicChannel {
    /// What a SOURCE can be set to. A source never picks a side (Windows'
    /// sources run with `pick_louder` off), so "voice" is not offered there;
    /// one read from a board is folded as "mix" and its word kept.
    static var sourceCases: [MicChannel] { allCases.filter { $0 != .voice } }
}

/// "Both, the side with a voice on it": the louder side alone when the other
/// is `micSideSplitDB` quieter, both again when they are within `micSideJoinDB`.
///
/// Levels are smoothed over `micSideSmoothSeconds`, and a change waits for
/// `micSideHoldSeconds` of sound pointing the same way, so a pause between
/// sentences never puts the hiss back. **Leaving a side out is slow and letting
/// it back in is not**: two people on inputs 1 and 2 take turns, and the
/// moment the side left out rises `micSideRiseDB` above its own noise floor,
/// and is no longer `micSideSplitDB` under the side kept, both come back within
/// a block. Judged on the raw first two channels, before the gain, at the
/// capture rate. The state belongs to a DEVICE and is reset only when another
/// one opens, never by Command+M.
final class SidePicker {

    /// 0, 1, or nil for both.
    private(set) var side: Int?
    private(set) var weight0 = 0.5
    private(set) var weight1 = 0.5
    private var env0 = 0.0, env1 = 0.0, haveEnv = false
    private var floor0 = 0.0, floor1 = 0.0, haveFloor = false
    private var held = 0.0
    private var quick = false
    private var forDevice: String?
    private var started = false

    /// A device opening. Another one than last time starts the judging again.
    func follow(device: String?) {
        if started && device == forDevice { return }
        started = true
        forDevice = device
        reset()
    }

    func reset() {
        side = nil
        haveEnv = false
        haveFloor = false
        held = 0
        quick = false
        weight0 = 0.5
        weight1 = 0.5
    }

    /// Which side carries the voice, from one block's mean squares.
    func judge(power0: Double, power1: Double, frames: Int, rate: Double) -> Int? {
        guard frames > 0 else { return side }
        // A broken sample decides nothing and is not remembered.
        guard power0.isFinite, power1.isFinite else { return side }
        let fast0 = 10.0 * log10(max(power0, 1e-12))
        let fast1 = 10.0 * log10(max(power1, 1e-12))
        let seconds = Double(frames) / rate
        if let kept = side, haveFloor {
            let otherFast = kept == 0 ? fast1 : fast0
            let keptFast = kept == 0 ? fast0 : fast1
            let otherFloor = kept == 0 ? floor1 : floor0
            if otherFast > otherFloor + C.micSideRiseDB
                && otherFast > keptFast - C.micSideSplitDB
                && otherFast > C.micSideFloorDB {
                side = nil
                held = 0
                quick = true
                env0 = power0; env1 = power1; haveEnv = true
                floor0 = min(floor0, fast0); floor1 = min(floor1, fast1)
                return nil
            }
        }
        // The noise floor: falls at once to anything quieter, creeps up.
        if haveFloor {
            floor0 = min(floor0 + C.micSideFloorRiseDB * seconds, fast0)
            floor1 = min(floor1 + C.micSideFloorRiseDB * seconds, fast1)
        } else {
            floor0 = fast0; floor1 = fast1; haveFloor = true
        }
        if haveEnv && !(env0.isFinite && env1.isFinite) { haveEnv = false }
        if !haveEnv {
            env0 = power0; env1 = power1; haveEnv = true
        } else {
            let keep = exp(-Double(frames) / (C.micSideSmoothSeconds * rate))
            env0 = env0 * keep + power0 * (1.0 - keep)
            env1 = env1 * keep + power1 * (1.0 - keep)
        }
        let level0 = 10.0 * log10(max(env0, 1e-12))
        let level1 = 10.0 * log10(max(env1, 1e-12))
        if max(level0, level1) < C.micSideFloorDB { return side }
        let louder = level0 >= level1 ? 0 : 1
        let apart = abs(level0 - level1)
        let moving: Bool
        let towards: Int?
        if side == nil {
            moving = apart >= C.micSideSplitDB; towards = louder
        } else if louder != side && apart >= C.micSideSplitDB {
            moving = true; towards = louder
        } else {
            moving = apart < C.micSideJoinDB; towards = nil
        }
        if !moving {
            held = 0
            return side
        }
        held += Double(frames) / rate
        if held >= C.micSideHoldSeconds {
            side = towards
            held = 0
        }
        return side
    }

    /// The first two of `step` interleaved channels, judged and mixed to one,
    /// times `gain`, into both halves of `out`. Returns the peak after gain.
    func mixDown(_ raw: UnsafePointer<Float>, frames: Int, step: Int, rate: Double,
                 gain: Float, into out: UnsafeMutablePointer<Float>) -> Float {
        guard frames > 0, step >= 2 else { return 0 }
        var sum0 = 0.0, sum1 = 0.0
        for i in 0..<frames {
            let l = Double(raw[i * step]), r = Double(raw[i * step + 1])
            sum0 += l * l; sum1 += r * r
        }
        let chosen = judge(power0: sum0 / Double(frames), power1: sum1 / Double(frames),
                           frames: frames, rate: rate)
        let want0: Double = chosen == nil ? 0.5 : (chosen == 0 ? 1.0 : 0.0)
        let want1: Double = chosen == nil ? 0.5 : (chosen == 0 ? 0.0 : 1.0)
        var loudest: Float = 0
        if weight0 == want0 && weight1 == want1 {
            quick = false
            let w0 = Float(want0), w1 = Float(want1)
            for i in 0..<frames {
                let v = (raw[i * step] * w0 + raw[i * step + 1] * w1) * gain
                loudest = max(loudest, abs(v))
                out[i * 2] = v; out[i * 2 + 1] = v
            }
            return loudest
        }
        // A second voice coming in is let in at once; see `judge`.
        let glide = quick ? C.micSideJoinGlideSeconds : C.micSideGlideSeconds
        let stepSize = Double(frames) / Double(max(1, Int(glide * rate)))
        let moved0 = weight0 + max(-stepSize, min(stepSize, want0 - weight0))
        let moved1 = weight1 + max(-stepSize, min(stepSize, want1 - weight1))
        for i in 0..<frames {
            let t = frames > 1 ? Double(i) / Double(frames - 1) : 0
            let w0 = Float(i == frames - 1 && frames > 1 ? moved0 : weight0 + (moved0 - weight0) * t)
            let w1 = Float(i == frames - 1 && frames > 1 ? moved1 : weight1 + (moved1 - weight1) * t)
            let v = (raw[i * step] * w0 + raw[i * step + 1] * w1) * gain
            loudest = max(loudest, abs(v))
            out[i * 2] = v; out[i * 2 + 1] = v
        }
        let close = abs(moved0 - want0) < 1e-6 && abs(moved1 - want1) < 1e-6
        weight0 = close ? want0 : moved0
        weight1 = close ? want1 : moved1
        return loudest
    }
}

/// Is the processed voice above the gate threshold, with a hold of
/// `talkHoldSeconds`, published on the duck bus only when it changes.
///
/// Only ever takes the music FURTHER down than the open microphone already has
/// it, so a word that starts before this notices is never clipped: the floor
/// was down before it was spoken.
final class TalkDetector {

    private(set) var talking = false
    private var left = 0

    /// One processed block, interleaved stereo, at the output rate.
    func listen(_ block: UnsafePointer<Float>, frames: Int, thresholdDB: Double,
                rate: Double, bus: DuckBus, key: String) {
        guard frames > 0 else { return }
        var sum = 0.0
        for i in 0..<frames { let v = Double(block[i * 2]); sum += v * v }
        let power = sum / Double(frames)
        // A broken block says nothing about a voice.
        guard power.isFinite else { return }
        if 10.0 * log10(max(power, 1e-12)) > thresholdDB {
            left = Int(C.talkHoldSeconds * rate)
        } else {
            left = max(0, left - frames)
        }
        say(left > 0, bus: bus, key: key)
    }

    /// The microphone closing, or the board turning it off.
    func stop(bus: DuckBus, key: String) { say(false, bus: bus, key: key) }

    private func say(_ now: Bool, bus: DuckBus, key: String) {
        if !now { left = 0 }
        guard now != talking else { return }
        talking = now
        bus.publishTalk(key, now)
    }
}
