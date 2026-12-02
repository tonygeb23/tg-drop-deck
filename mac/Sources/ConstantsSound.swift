// The numbers for the sound Windows 4.0.0 added: the on air sound, loudness
// matching, ducking further while talking and the microphone side picker.
//
// A file of their own rather than more lines in Constants.swift, so the work
// that brought them across stays in one place. Every value is Windows'
// constants.py, same name in camel case, and the reason for each one is
// written there beside it; the short version is here.

import Foundation

extension C {

    // ------------------------------------------------- duck while talking ---
    //
    // A second dip under the open microphone's duck, only while the processed
    // voice is above the gate threshold. Off unless a board turns it on.
    static let defaultTalkDuckDB: Double = 6.0
    static let minTalkDuckDB: Double = 1.0
    static let maxTalkDuckDB: Double = 18.0
    /// The whole move, whatever the depth: 30 ms down, 800 ms back.
    static let talkDuckAttack: Double = 0.03
    static let talkDuckRelease: Double = 0.80
    /// A breath between two words does not bring the music up.
    static let talkHoldSeconds: Double = 0.40
    /// The gate threshold when the voice chain has none to give.
    static let talkThresholdDB: Double = -45.0

    // ------------------------------------------------------- on air sound ---
    //
    // What the listener gets: the whole show, after the cards are summed,
    // through a slow leveller and a true peak ceiling. One chain each in the
    // stream, the video stream, both recorders and the send; never the
    // presenter's own output.

    /// "Never louder than", in dBFS. Two below full scale because MP3, AAC
    /// and Opus decode a little above what went in.
    static let defaultOnAirCeilingDB: Double = -2.0
    static let minOnAirCeilingDB: Double = -12.0
    static let maxOnAirCeilingDB: Double = 0.0
    static let onAirCeilingReleaseMS: Double = 100.0
    /// The true peak interpolator: HALF taps either side, the gain held that
    /// far and SMOOTH more, the estimate taken PAD hot.
    static let onAirTPHalf = 12
    static let onAirTPSmooth = 32
    static let onAirTPPadDB: Double = 0.2
    /// Firm limits harder, so it starts a decibel lower. A ceiling the user
    /// chose is theirs.
    static let defaultOnAirFirmCeilingDB: Double = -3.0
    /// Off and on is a crossfade this long, never a jump in one sample.
    static let onAirFadeSeconds: Double = 0.05
    /// Past this, or not a number at all, is not audio.
    static let onAirSaneLevel: Float = 6.0
    /// Nothing quieter than this is levelled: a gap, a fade, room tone.
    static let onAirFloorLUFS: Double = -45.0
    /// "Even out the music", in the order Preferences offers them.
    static let onAirEvenChoices: [(key: String, label: String)] = [
        ("off", "Off, the ceiling only"),
        ("gentle", "Gentle"),
        ("firm", "Firm"),
    ]
    static let onAirEvenKeys = ["off", "gentle", "firm"]
    static let defaultOnAirEven = "gentle"

    /// "Never louder than" for a board that has not chosen one.
    static func defaultOnAirCeiling(_ even: String) -> Double {
        even == "firm" ? defaultOnAirFirmCeilingDB : defaultOnAirCeilingDB
    }

    // -------------------------------------------------- loudness matching ---
    //
    // Songs and pads brought to one loudness by a default trim, measured once
    // on the background pass. A trim the user set wins.
    static let matchTargetLUFS: Double = -18.0
    static let matchMostCutDB: Double = -15.0
    static let matchMostBoostDB: Double = 6.0
    /// A boosted peak stays under this: the presenter's output has no limiter.
    static let matchPeakCeilingDB: Double = -1.5

    // ------------------------------------------- the side a voice is on ---
    //
    // "Both, the side with a voice on it" on a two channel input takes the
    // louder side alone when the other is SPLIT quieter, and goes back to both
    // when they are within JOIN again. Raw input, before the gain.
    static let micSideSplitDB: Double = 15.0
    static let micSideJoinDB: Double = 9.0
    static let micSideSmoothSeconds: Double = 0.3
    static let micSideHoldSeconds: Double = 1.0
    static let micSideFloorDB: Double = -65.0
    static let micSideGlideSeconds: Double = 0.05
    /// Back to both AT ONCE when the side left out rises this far above its
    /// own noise floor, which creeps up FLOOR_RISE a second.
    static let micSideRiseDB: Double = 10.0
    static let micSideFloorRiseDB: Double = 3.0
    static let micSideJoinGlideSeconds: Double = 0.01
}
