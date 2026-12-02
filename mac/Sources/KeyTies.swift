// A stream key goes only to the server it was saved for, and what this
// computer keeps about itself that must never travel in a board file.
//
// Windows 4.0.0 (`secrets.key_for`, `preflight.video_address`,
// `preflight.video_key`, `board.tie_kept_keys`, `board.machine_state`). Mark,
// 24 November 2026: a board naming his station and its own server got the
// user's key sent to that server. A board file is plain JSON that people send
// each other, and on the Mac a key is found by its PLATFORM, so a board saying
// `video_server: "youtube"` with `video_host: "rtmp://anybody/x"` sent the
// user's YouTube key to anybody, over plain RTMP. Two rules close it:
//
//   * YouTube and Facebook always go to their own secure ingest, whatever the
//     file says (`videoAddress`, and `Board.pinnedVideoHost` on load);
//   * a kept key is handed only to the server it was kept for
//     (`Secrets.keyFor`), and a key kept before keys were tied goes only to a
//     platform's own secure ingest until the user types it again.
//
// The first start of this version ties the keys already kept, once, from the
// board that opens at startup (`MainWindow.trustOwnBoardOnce`), so a custom
// server that worked yesterday is not refused at the top of the first show.

import Foundation

// ------------------------------------------------------------ the address ---

extension Board {

    /// The board's `video_host` as it may stand: the platform's own ingest for
    /// YouTube and Facebook, whatever the file says, and otherwise as given.
    static func pinnedVideoHost(server: String, host: String) -> String {
        C.rtmpFixedAddress.contains(server) ? (C.rtmpIngest[server] ?? host) : host
    }

    /// Where the video side really goes. Windows' `preflight.video_address`.
    func videoAddress() -> String {
        Board.videoAddress(server: videoServer, host: videoHost)
    }

    static func videoAddress(server: String, host: String) -> String {
        C.rtmpFixedAddress.contains(server) ? (C.rtmpIngest[server] ?? "") : host
    }

    /// The video key Command+B would use, and why there is none when a key
    /// is kept but held back. Windows' `preflight.video_key`, plus whether the
    /// key is waiting for a person to confirm its server.
    struct VideoKeyState {
        /// The key to send, or "" when there is none or it is held back.
        var key = ""
        /// Why a kept key is not in `key`.
        var held: Secrets.KeyHeld?
        /// The server the kept key is tied to, "" when it is not.
        var tiedTo = ""
        /// A key kept before keys were tied, about to be used with a
        /// platform's own ingest, which going live ties there.
        var untied = false
        /// A key the first start tied to a custom server, which a person has
        /// to confirm once before it is sent.
        var unconfirmed = false
    }

    /// One answer for the streamer, the pre-flight and the key box in
    /// Preferences, so the box always shows the key in force (the 3.8.4
    /// lesson). The board's own `video_key`, the fallback for a keychain that
    /// refused the write, is used only when nothing is kept for the platform
    /// at all, and only for the platform it was saved for.
    func videoKeyState(server: String? = nil, host: String? = nil) -> VideoKeyState {
        let server = server ?? videoServer
        let address = Board.videoAddress(server: server, host: host ?? videoHost)
        let station = Secrets.videoStation(server: server, host: address)
        // Carries a key an older build filed under the radio station's name
        // across to the platform, tie and all, before it is asked about.
        _ = Secrets.fetchVideoKey(server: server, host: address, stationName: stream.name)
        let found = Secrets.keyFor(station: station, host: address,
                                   trusted: C.rtmpPlatformIngests)
        var state = VideoKeyState()
        state.held = found.held
        state.tiedTo = found.tied
        if !found.key.isEmpty {
            state.key = found.key
        } else if found.held == nil {
            state.key = Board.keyInForce(keychain: "", board: videoKey,
                                         boardFor: videoKeyOwner, station: station)
        }
        state.untied = !found.key.isEmpty && found.tied.isEmpty
        state.unconfirmed = !state.key.isEmpty && found.held == nil && !found.tied.isEmpty
            && Secrets.unconfirmed(station: station)
        return state
    }

    // ------------------------------------------------- the first start's tie ---

    /// One key to tie: where, and whether it is final.
    struct KeyTie: Equatable {
        let station: String
        let host: String
        let confirmed: Bool
    }

    /// Which kept keys the first start ties, and to what. Pure, so it can be
    /// checked without touching anybody's keychain.
    ///
    /// `untied` is every station a key is kept under with nothing written
    /// down about its server. On the Mac a video key is filed by platform, so
    /// most names are "youtube", "facebook", "restream" or "rtmp"; a name
    /// that is not a platform is a radio station's, filed by an older build,
    /// and is found by name the way Windows finds every key.
    ///
    /// YouTube and Facebook are pinned to their own secure ingest, and that is
    /// final. Anything else is only as trustworthy as this board, which may
    /// be one somebody sent, so it waits for a person to confirm it at the
    /// first go live. A key with nowhere to go is left untied.
    func keyTies(untied: [String]) -> [KeyTie] {
        var out: [KeyTie] = []
        var seen = Set<String>()
        for name in untied where !seen.contains(name) {
            seen.insert(name)
            var server = ""
            var host = ""
            if C.videoServerOrder.contains(name) {
                server = name
                if videoServer == name {
                    host = videoHost
                } else if let saved = streamStations.first(where: {
                    ($0["video_server"] as? String) == name
                        && !Board.rtmpAddress($0["video_host"] as? String ?? "").isEmpty
                }) {
                    host = saved["video_host"] as? String ?? ""
                }
            } else if name == stream.name {
                server = videoServer
                host = videoHost
            } else if let saved = streamStations.first(where: {
                ($0["stream_name"] as? String) == name }) {
                server = (saved["video_server"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? videoServer
                host = (saved["video_host"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? videoHost
            } else {
                continue
            }
            let pinned = C.rtmpFixedAddress.contains(server)
            let address = pinned ? (C.rtmpIngest[server] ?? "") : Board.rtmpAddress(host)
            if address.isEmpty { continue }
            out.append(KeyTie(station: name, host: address, confirmed: pinned))
        }
        return out
    }

    /// Tie each key kept before keys were tied to the server this board names
    /// for it. Returns how many were tied. For the first start of this
    /// version only, on the board that opens at startup, never the demo.
    @discardableResult
    func tieKeptKeys() -> Int {
        let untied = Secrets.stations().filter {
            !Secrets.fetch(station: $0).isEmpty && Secrets.tiedTo(station: $0).isEmpty
        }
        var tied = 0
        for tie in keyTies(untied: untied) {
            let key = Secrets.fetch(station: tie.station)
            if !key.isEmpty, Secrets.store(station: tie.station, key: key,
                                           host: tie.host, confirmed: tie.confirmed) {
                tied += 1
            }
        }
        return tied
    }
}

// ------------------------------------------------------ this computer's own ---

/// What THIS computer keeps about itself, beside the board in the settings
/// folder and never in a board file: whether the first start of this version
/// has tied the stream keys, the network folders recordings were sent to from
/// Preferences here, and which board folders it has already said it will not
/// record to. A board is sent to people; this file is not, which is the whole
/// of why these are not board fields. Windows' `this computer.json`, with the
/// same keys.
///
/// **Written key by key.** Other parts of the app keep their own keys in the
/// same file (the board folder, for one), so `save` reads the file again and
/// writes back only the keys THIS value changed, over whatever is there now.
/// Nothing else in it is ever dropped or put back to an older value.
struct MachineState {
    static let fileName = "this computer.json"

    var data: [String: Any] = [:]
    /// The keys set on this value since it was loaded.
    private(set) var changed = Set<String>()

    /// The one place the file's path is worked out.
    static func path(configDir: String = Board.configDir()) -> String {
        (configDir as NSString).appendingPathComponent(fileName)
    }

    /// Set one key, to be written by `save`.
    mutating func set(_ key: String, _ value: Any) {
        data[key] = value
        changed.insert(key)
    }

    /// What the file holds, or nothing. Never throws.
    static func load(configDir: String = Board.configDir()) -> MachineState {
        guard let bytes = FileManager.default.contents(atPath: path(configDir: configDir)),
              let parsed = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        else { return MachineState() }
        return MachineState(data: parsed)
    }

    /// Write the keys changed here into the file as it is now. True when it
    /// landed. Never throws.
    @discardableResult
    func save(configDir: String = Board.configDir()) -> Bool {
        var merged = MachineState.load(configDir: configDir).data
        for key in changed { merged[key] = data[key] }
        guard JSONSerialization.isValidJSONObject(merged),
              let bytes = try? JSONSerialization.data(
                withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
        else { return false }
        try? FileManager.default.createDirectory(atPath: configDir,
                                                 withIntermediateDirectories: true)
        do {
            try bytes.write(to: URL(fileURLWithPath: MachineState.path(configDir: configDir)),
                            options: .atomic)
            return true
        } catch {
            return false
        }
    }

    var upgradeTrusted: Bool {
        get { data["upgrade_trusted"] as? Bool ?? false }
        set { set("upgrade_trusted", newValue) }
    }

    var recordFolders: [String] {
        get { (data["record_folders"] as? [Any] ?? []).compactMap { $0 as? String } }
        set { set("record_folders", newValue) }
    }

    var recordFoldersSaid: [String] {
        get { (data["record_folders_said"] as? [Any] ?? []).compactMap { $0 as? String } }
        set { set("record_folders_said", newValue) }
    }
}

// Where listeners are counted, kept with the board model so a board can
// load without the window (and the cross check can compile it).
extension Board {
    /// Where listeners are counted, out of a board file: http or https only,
    /// with a host, or "". Windows' `web_address`, with Python's `urlsplit`
    /// deciding what the scheme and the host are.
    static func webAddress(_ value: String) -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = pythonScheme(text)
        guard scheme == "http" || scheme == "https" else { return "" }
        let rest = text.dropFirst(scheme.count + 1)
        guard rest.hasPrefix("//") else { return "" }
        let after = rest.dropFirst(2)
        let end = after.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? after.endIndex
        return after[after.startIndex..<end].isEmpty ? "" : text
    }
}
