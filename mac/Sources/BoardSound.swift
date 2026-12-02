// The board's half of the sound Windows 4.0.0 added: the on air sound,
// loudness matching, ducking further while talking and which channel the
// voice is on. Loaded, saved and copied here so Board.swift only needs a line
// at each place.
//
// The load rules are Windows' board.py exactly, because both copies read and
// write one board.json:
//
//   - A board WITHOUT `onair_on` or `match_loudness` is from before they
//     existed and keeps the sound it had: OFF. A new board, the shipped demo
//     and a first start have them ON.
//   - A board without `mic_channel` keeps "mix", what it always sent; "average"
//     was the same thing. A new board, the demo and a first start get "voice".
//   - `talk_duck` is off unless the file says exactly true, and its depth is
//     the absolute value clamped to 1 to 18.

import Foundation

extension Board {

    /// The JSON keys this file owns.
    static let soundKeys: Set<String> = ["talk_duck", "talk_duck_db", "onair_on",
                                         "onair_even", "onair_ceiling_db",
                                         "match_loudness"]

    /// Python's `float()` of a board value: a number, a boolean or a string
    /// that reads as one, infinities and NaN included. nil for anything else.
    private static func pythonFloat(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String {
            return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    /// `_talk_db`: positive decibels down, clamped, the default for junk.
    static func cleanTalkDuckDB(_ value: Any?) -> Double {
        guard let raw = pythonFloat(value) else { return C.defaultTalkDuckDB }
        let db = abs(raw)
        if db.isNaN { return C.defaultTalkDuckDB }
        return max(C.minTalkDuckDB, min(C.maxTalkDuckDB, db))
    }

    /// `_onair_ceiling`: clamped, never rejected.
    static func cleanOnAirCeiling(_ value: Any?) -> Double {
        guard let db = pythonFloat(value) else { return C.defaultOnAirCeilingDB }
        if db.isNaN { return C.defaultOnAirCeilingDB }
        return max(C.minOnAirCeilingDB, min(C.maxOnAirCeilingDB, db))
    }

    /// `_onair_even`: one of the three, or the default.
    static func cleanOnAirEven(_ value: Any?) -> String {
        if let s = value as? String, C.onAirEvenKeys.contains(s) { return s }
        return C.defaultOnAirEven
    }

    private static func isTrue(_ value: Any?) -> Bool {
        guard let n = value as? NSNumber, Loudness.isBool(n) else { return false }
        return n.boolValue
    }

    /// Read off disk, for a board that has a file. Missing means a board from
    /// before these existed; see the top of this file.
    func loadSound(_ dict: [String: Any]) {
        talkDuck = Board.isTrue(dict["talk_duck"])
        talkDuckDB = Board.cleanTalkDuckDB(dict["talk_duck_db"] ?? C.defaultTalkDuckDB)
        onAirOn = Board.isTrue(dict["onair_on"])
        matchLoudness = Board.isTrue(dict["match_loudness"])
        onAirEven = Board.cleanOnAirEven(dict["onair_even"])
        onAirCeilingDB = Board.cleanOnAirCeiling(
            dict["onair_ceiling_db"] ?? C.defaultOnAirCeiling(onAirEven))
        // "mix" for a missing key, "average", or anything unknown. The Mac's
        // own "stereo" is known here and kept.
        if let raw = dict["mic_channel"] as? String, raw != "average",
           let parsed = MicChannel(rawValue: raw) {
            micChannel = parsed
        } else {
            micChannel = .mix
        }
    }

    /// The shipped demo is a new board to whoever opens it, so it gets a new
    /// board's sound for whatever its file does not say.
    func freshSound(_ dict: [String: Any]) {
        if dict["onair_on"] == nil { onAirOn = true }
        if dict["match_loudness"] == nil { matchLoudness = true }
        if dict["mic_channel"] == nil { micChannel = .voice }
    }

    func saveSound(into d: inout [String: Any]) {
        d["talk_duck"] = talkDuck
        d["talk_duck_db"] = Board.cleanTalkDuckDB(talkDuckDB)
        d["onair_on"] = onAirOn
        d["onair_even"] = Board.cleanOnAirEven(onAirEven)
        d["onair_ceiling_db"] = Board.cleanOnAirCeiling(onAirCeilingDB)
        d["match_loudness"] = matchLoudness
    }

    /// For `replaceContents`. `micChannel` is copied there already.
    func copySound(from other: Board) {
        talkDuck = other.talkDuck
        talkDuckDB = other.talkDuckDB
        onAirOn = other.onAirOn
        onAirEven = other.onAirEven
        onAirCeilingDB = other.onAirCeilingDB
        matchLoudness = other.matchLoudness
    }

    /// Is this the demo board that ships inside the app. Windows'
    /// `same_path(path, demo_board_path())`, looked for in the places
    /// `AppDelegateDemo.locate` looks, without needing the window code.
    static func isShippedDemo(_ path: String) -> Bool {
        let candidates = [
            Bundle.main.resourcePath.map { ($0 as NSString).appendingPathComponent("demo") },
            ((Bundle.main.bundlePath as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent("demo"),
            (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent("demo"),
        ].compactMap { $0 }
        for folder in candidates {
            let file = (folder as NSString).appendingPathComponent("demo-board.json")
            if FileManager.default.fileExists(atPath: file) {
                return Board.samePath(path, file)
            }
        }
        return false
    }
}

extension Slot: LoudnessItem {
    var loudnessPath: String? { filepath }
}

extension Track: LoudnessItem {
    var loudnessPath: String? { filepath }
}
