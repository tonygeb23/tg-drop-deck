// The checks for the board file and changing boards, level with Windows
// 4.0.1: the third title format and the album, never_named and Command S on
// a board nobody named, where Save board as starts, a failed autosave said
// once, a relative picture, a Windows voice plugin and a Windows source kept
// through a Mac save, a source with no input chosen opening nothing, what an
// export leaves out, the studio carried to a new board, mute and solo kept by
// name, and the words a change of board says.
//
// Called from `runBoardFileChecks`, so the config folder is already pointed at
// scratch and nothing here can reach the real board.

import Foundation

extension SelfTest {

    func runBoardFourChecks(_ scratch: String, config: String) {
        let root = (scratch as NSString).appendingPathComponent("four")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        testTitleFormatAlbum()
        testNeverNamed(root, config: config)
        testSaveWords(root, config: config)
        testSaveFailureOnce(root, config: config)
        testRelativePicture()
        testVoiceAndSourcesKept()
        testNoInputChosen()
        testExportLeavesOut(root)
        testCarryStudio()
        testMuteSoloByName()
        testBoardChangeWords()
        testStationSnapshot()
    }

    // ------------------------------------------------------------ helpers ---

    private func put4(_ path: String, _ text: String) {
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func json4(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // ------------------------------------------------------------ titles ---

    private func testTitleFormatAlbum() {
        out.append("")
        out.append("Artist - Title - Album, and the album kept in the file (Windows 4.0.1)")
        check("the three formats in Windows' order",
              TitleFormat.all == ["title_by_artist", "artist_title", "artist_title_album"])
        check("with Windows' examples, word for word",
              TitleFormat.labels["title_by_artist"] == "Title by Artist, as in Dancing Queen by Abba"
                && TitleFormat.labels["artist_title"] == "Artist - Title, as in Abba - Dancing Queen"
                && TitleFormat.labels["artist_title_album"]
                    == "Artist - Title - Album, as in Abba - Dancing Queen - Arrival")
        check("artist_title_album is kept, anything else is Title by Artist",
              TitleFormat.clean("artist_title_album") == "artist_title_album"
                && TitleFormat.clean("album_first") == "title_by_artist")
        let queen = Track(filepath: "/nowhere/queen.mp3")
        queen.title = "Dancing Queen"; queen.artist = "Abba"; queen.album = "Arrival"
        check("all three parts, joined with a plain hyphen",
              queen.named(TitleFormat.artistTitleAlbum) == "Abba - Dancing Queen - Arrival",
              queen.named(TitleFormat.artistTitleAlbum))
        check("the two older formats are unchanged",
              queen.named(TitleFormat.artistTitle) == "Abba - Dancing Queen"
                && queen.named(TitleFormat.titleByArtist) == "Dancing Queen by Abba")
        let noArtist = Track(filepath: "/nowhere/x.mp3")
        noArtist.title = "Just a Title"; noArtist.album = "Some Album"
        check("a part the file does not say is left out with its hyphen",
              noArtist.named(TitleFormat.artistTitleAlbum) == "Just a Title - Some Album",
              noArtist.named(TitleFormat.artistTitleAlbum))
        let noAlbum = Track(filepath: "/nowhere/y.mp3")
        noAlbum.title = "Song"; noAlbum.artist = "Band"; noAlbum.album = ""
        check("no album is Artist - Title", noAlbum.named(TitleFormat.artistTitleAlbum) == "Band - Song")
        let bare = Track(filepath: "/nowhere/station ident.wav")
        bare.album = "Imaging"
        check("no title is the file name, album or not",
              bare.named(TitleFormat.artistTitleAlbum) == "station ident")
        let typed = Track.fromDict(["filepath": "/nowhere/z.mp3", "title": "T", "artist": "A",
                                    "name": "Typed name"])
        check("a name typed on Windows is all of it, in every format",
              typed?.named(TitleFormat.artistTitleAlbum) == "Typed name"
                && typed?.named(TitleFormat.titleByArtist) == "Typed name")

        let back = Track.fromDict(queen.toDict())
        check("the album survives a save and a load", back?.album == "Arrival")
        check("no album yet is written as null",
              Track(filepath: "/n/a.wav").toDict()["album"] is NSNull)
        check("an album that is not text means read the tags again",
              Track.fromDict(["filepath": "/n/b.wav", "album": 7])?.album == nil
                && Track.fromDict(["filepath": "/n/b.wav"])?.album == nil)
        check("and album is not left behind as a key this build does not know",
              Track.fromDict(["filepath": "/n/c.wav", "album": "X"])?.unknown["album"] == nil)

        let board = Board()
        board.titleFormat = TitleFormat.artistTitleAlbum
        check("the board writes and reads artist_title_album",
              Board.from(dict: board.toDict(), relativeTo: nil).titleFormat == "artist_title_album")
    }

    // -------------------------------------------------------- never named ---

    private func testNeverNamed(_ root: String, config: String) {
        out.append("")
        out.append("A board nobody has named asks for a name (Windows 4.0.1, never_named)")
        let outside = (root as NSString).appendingPathComponent("Somewhere/Show.json")
        put4(outside, "{\"app\": \"TG Drop Deck\", \"never_named\": true}")
        check("never_named true outside the settings folder reads false",
              Board.load(outside)?.neverNamed == false)
        let inside = (config as NSString).appendingPathComponent("New board 9.json")
        put4(inside, "{\"app\": \"TG Drop Deck\", \"never_named\": true}")
        check("and true inside it", Board.load(inside)?.neverNamed == true)
        put4(inside, "{\"app\": \"TG Drop Deck\", \"never_named\": 1}")
        check("only a real JSON true counts", Board.load(inside)?.neverNamed == false)
        check("never_named is written as a key the Mac knows",
              Board().toDict()["never_named"] as? Bool == false)
        check("and not kept twice through unknown",
              Board.from(dict: ["never_named": true], relativeTo: nil).toDict()["never_named"]
                as? Bool == false)

        // A new board, written, named with Save board as.
        let board = Board()
        board.slots[0].filepath = "/Music/a.wav"
        let keeper = BoardKeeper(board: board, configDir: config)
        let home = keeper.giveNewHome("Never named check")
        check("a new home is never named", board.neverNamed)
        check("and a board that takes another's place carries the flag",
              { let other = Board(); other.replaceContents(with: board); return other.neverNamed }())
        board.dirty = true
        check("the autosave writes never_named true into it",
              keeper.autosave() == .saved(home) && json4(home)?["never_named"] as? Bool == true)

        // A restart: the session's memory is gone, the file is not.
        guard let again = Board.load(home) else {
            check("the new board reads back", false)
            return
        }
        let later = BoardKeeper(board: again, configDir: config)
        check("after a restart the board still knows it was never named", again.neverNamed)
        check("and the file is still recognised as its leftover home",
              later.freshHome == nil && Board.samePath(later.leftoverHome(), home))
        let named = (root as NSString).appendingPathComponent("Named/Ryder.json")
        try? FileManager.default.createDirectory(
            atPath: (named as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        check("Save board as writes never_named false",
              later.saveAs(named) == .saved(named) && json4(named)?["never_named"] as? Bool == false
                && !again.neverNamed)
        check("and the New board twin goes, even after a restart",
              !FileManager.default.fileExists(atPath: home))

        // A Save As that fails puts the flag back.
        let blocker = (root as NSString).appendingPathComponent("a file")
        put4(blocker, "x")
        let stuck = Board()
        let stuckKeeper = BoardKeeper(board: stuck, configDir: config)
        stuckKeeper.giveNewHome("Stuck")
        let outcome = stuckKeeper.saveAs((blocker as NSString).appendingPathComponent("x.json"))
        if case .failed = outcome {
            check("a Save As that fails leaves the board never named", stuck.neverNamed)
        } else {
            check("a Save As that fails leaves the board never named", false, "\(outcome)")
        }

        // A board in the settings folder that was named is not a leftover.
        let plain = Board()
        let plainKeeper = BoardKeeper(board: plain, configDir: config)
        let mine = (config as NSString).appendingPathComponent("Mine.json")
        _ = plainKeeper.save(to: mine)
        check("a named board in the settings folder is never taken for a leftover",
              plainKeeper.leftoverHome() == nil)
        try? FileManager.default.removeItem(atPath: mine)
        try? FileManager.default.removeItem(atPath: inside)

        let first = (root as NSString).appendingPathComponent("first run")
        try? FileManager.default.createDirectory(atPath: first, withIntermediateDirectories: true)
        let start = BoardFiles.loadStartup(configDir: first, demoPath: nil)
        check("the board a first run opens has never been named either",
              start.board.neverNamed)
    }

    // ------------------------------------------------------------- words ---

    private func testSaveWords(_ root: String, config: String) {
        out.append("")
        out.append("What saving says, and where Save board as starts (Windows 4.0.1)")
        check("Command S says the board's name, no .json",
              BoardKeeper.sentence(.saved("/x/Show night.json"), quiet: false) == "Saved Show night")
        check("Save board as names the board and its folder",
              "Saved as \(BoardFiles.boardWords("/a/Shows/Friday.json")), in "
                + BoardFiles.folderWords("/a/Shows/Friday.json") == "Saved as Friday, in Shows")
        let machine = (root as NSString).appendingPathComponent("machine")
        try? FileManager.default.createDirectory(atPath: machine, withIntermediateDirectories: true)
        let inSettings = (machine as NSString).appendingPathComponent("New board.json")
        check("the settings folder is never remembered for Save board as",
              !BoardFiles.rememberBoardFolder(inSettings, configDir: machine)
                && BoardFiles.rememberedBoardFolder(configDir: machine) == nil)
        let shows = (root as NSString).appendingPathComponent("Shows")
        try? FileManager.default.createDirectory(atPath: shows, withIntermediateDirectories: true)
        let saved = (shows as NSString).appendingPathComponent("Friday.json")
        check("a folder of the user's is",
              BoardFiles.rememberBoardFolder(saved, configDir: machine)
                && Board.samePath(BoardFiles.rememberedBoardFolder(configDir: machine), shows))
        check("in this computer.json, beside whatever else is there", {
            var state = BoardFiles.readThisComputer(configDir: machine)
            state["upgrade_trusted"] = true
            BoardFiles.writeThisComputer(state, configDir: machine)
            BoardFiles.rememberBoardFolder((root as NSString).appendingPathComponent("x/y.json"),
                                           configDir: machine)
            return BoardFiles.readThisComputer(configDir: machine)["upgrade_trusted"] as? Bool == true
        }())
        BoardFiles.rememberBoardFolder(saved, configDir: machine)
        check("Save board as starts there while it answers",
              Board.samePath(BoardFiles.saveAsFolder(configDir: machine), shows))
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask).first?.path ?? ""
        check("and in Documents when it does not",
              BoardFiles.saveAsFolder(configDir: machine, reach: { _ in nil }) == documents)
        let keeper = BoardKeeper(board: Board(), configDir: machine)
        _ = keeper.save(to: (shows as NSString).appendingPathComponent("Other.json"))
        check("every save remembers its folder",
              Board.samePath(BoardFiles.rememberedBoardFolder(configDir: machine), shows))
        check("the default name in Save board as is Windows'",
              BoardExport.defaultName((config as NSString).appendingPathComponent("New board.json"))
                == "New board" && BoardExport.defaultName("/x/board.json") == "Drop Deck board")
    }

    private func testSaveFailureOnce(_ root: String, config: String) {
        out.append("")
        out.append("A board that cannot be saved mid show is said once (Windows 4.0.1)")
        let path = (root as NSString).appendingPathComponent("Locked show.json")
        let board = Board()
        board.slots[0].filepath = "/Music/a.wav"
        let keeper = BoardKeeper(board: board, configDir: config)
        _ = keeper.save(to: path)
        let files = FileManager.default
        try? files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
        defer { try? files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        board.dirty = true
        let failed = keeper.autosave()
        if case .failed? = failed {} else {
            check("a read only board does not save", false, "\(String(describing: failed))")
            return
        }
        let line = keeper.failureLine()
        check("the autosave's failure is said, with the reason and never the path",
              line == "Locked show could not be saved: the file is marked read only. Your changes "
                    + "are still here, and Command S tries again", line ?? "nil")
        _ = keeper.autosave()
        check("and only once", keeper.failureLine() == nil)
        try? files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        board.dirty = true
        check("until a save works again",
              keeper.autosave() == .saved(path) && !keeper.failureSaid)
        check("a refusal from macOS has its own words",
              BoardKeeper.reason(CocoaError(.fileWriteNoPermission))
                == "macOS would not let Drop Deck write to it"
                && BoardKeeper.reason(CocoaError(.fileWriteOutOfSpace))
                    == "the file could not be written")
    }

    // ----------------------------------------------------------- the file ---

    private func testRelativePicture() {
        out.append("")
        out.append("A picture beside an exported board is found (Windows' beside)")
        let b = Board.from(dict: [
            "picture_file": "Sounds/card.png",
            "stream_stations": [["stream_name": "A", "picture_file": "Sounds\\a.png"],
                                ["stream_name": "B", "picture_file": "/Pictures/b.png"]],
        ], relativeTo: "/Volumes/Stick/Show")
        check("the board's picture is resolved against the board's folder",
              b.pictureFile == "/Volumes/Stick/Show/Sounds/card.png", b.pictureFile)
        check("and each station's, either slash",
              b.streamStations.first?["picture_file"] as? String
                == "/Volumes/Stick/Show/Sounds/a.png")
        check("an absolute picture is left as it is",
              b.streamStations.last?["picture_file"] as? String == "/Pictures/b.png")
        check("no picture stays no picture",
              Board.from(dict: [:], relativeTo: "/x").pictureFile == "")
        check("a record folder written as \"\" is none",
              Board.from(dict: ["record_folder": ""], relativeTo: nil).recordFolder == nil
                && Board.from(dict: ["record_folder": "/Rec"], relativeTo: nil).recordFolder == "/Rec")
    }

    private func testVoiceAndSourcesKept() {
        out.append("")
        out.append("A Windows voice plugin and a Windows source survive a Mac save")
        let voice: [String: Any] = [
            "plugin": "C:\\Program Files\\Common Files\\VST3\\Voice.vst3",
            "plugin_values": ["Drive": 0.4],
            "made_up_parameter": 3.0,
        ]
        var dict: [String: Any] = ["voice_settings": voice]
        if let name = MicChain.defaults.keys.sorted().first { dict["voice_settings"] = voice.merging(
            [name: 1.25]) { a, _ in a } }
        let b = Board.from(dict: dict, relativeTo: nil)
        let written = b.toDict()["voice_settings"] as? [String: Any] ?? [:]
        check("the plugin is written back as it came",
              written["plugin"] as? String == voice["plugin"] as? String)
        check("and its values", (written["plugin_values"] as? [String: Any])?["Drive"] as? Double == 0.4)
        check("and a parameter this build does not know",
              written["made_up_parameter"] as? Double == 3.0)
        if let name = MicChain.defaults.keys.sorted().first {
            check("while the chain's own value is still read", b.voiceSettings[name] == 1.25,
                  "\(String(describing: b.voiceSettings[name]))")
        }
        let copy = Board()
        copy.replaceContents(with: b)
        check("a board opened over another carries the plugin too",
              (copy.toDict()["voice_settings"] as? [String: Any])?["plugin"] as? String
                == voice["plugin"] as? String)

        let windows: [String: Any] = [
            "id": "w1", "name": "Skype", "kind": "program", "program": "Skype.exe",
            "device_name": "", "device_hostapi": "Windows WASAPI", "on_air": true,
        ]
        let config = SourceConfig.fromDict(windows)
        let back = config?.toDict() ?? [:]
        check("a Windows source keeps its kind exactly", back["kind"] as? String == "program")
        check("and its program and card keys",
              back["program"] as? String == "Skype.exe"
                && back["device_hostapi"] as? String == "Windows WASAPI")
        let board = Board.from(dict: ["sources": [windows]], relativeTo: nil)
        let rows = board.toDict()["sources"] as? [[String: Any]]
        check("through a whole board", rows?.first?["program"] as? String == "Skype.exe")
    }

    private func testNoInputChosen() {
        out.append("")
        out.append("A source with no input chosen opens nothing (Windows 4.0.1)")
        var none = SourceConfig()
        none.name = "Guest"
        none.kind = "device"
        none.deviceUID = nil
        let unchosen = DeviceSource(config: none)
        check("a sound card source with no card chosen does not start",
              !unchosen.start(outputRate: C.defaultSampleRate)
                && unchosen.lastError == SourceGroup.noInputChosen && !unchosen.isRunning)
        var program = SourceConfig()
        program.name = "Skype"
        program.kind = "program"
        program.deviceUID = nil
        let windows = DeviceSource(config: program)
        check("nor does a Windows program source",
              !windows.start(outputRate: C.defaultSampleRate)
                && windows.lastError == SourceGroup.noInputChosen)
        let group = SourceGroup()
        group.replace(with: [none, program], outputRate: C.defaultSampleRate)
        check("the group names them as unchosen", group.unchosen == ["Guest", "Skype"],
              "\(group.unchosen)")
        group.stopAll()
        check("in Windows' sentence, one",
              MainWindow.unchosenSentence(["Guest"])
                == "Guest has no input chosen, so it is off. Option Shift S chooses one")
        check("and several",
              MainWindow.unchosenSentence(["Guest", "Skype"])
                == "Guest, Skype have no input chosen, so they are off. Option Shift S chooses one")
        check("and nothing when there are none", MainWindow.unchosenSentence([]) == nil)
    }

    // ------------------------------------------------------------ export ---

    private func testExportLeavesOut(_ root: String) {
        out.append("")
        out.append("An export leaves out passwords, keys and your own folders (Windows 4.0.0)")
        let board = Board()
        board.stream.password = "hackme"
        board.videoKey = "live-key"
        board.videoKeyFor = "youtube"
        board.recordFolder = "/Users/tony/Recordings"
        board.lastSoundDir = "/Users/tony/Music"
        board.lastPlaylistDir = "/Users/tony/Shows"
        board.neverNamed = true
        board.textPlaces[C.placeTop] = ["kind": C.textNone, "words": "", "file": "/Users/tony/now.txt"]
        board.streamStations = [["stream_name": "Radio", "stream_password": "secret",
                                 "video_key": "k2",
                                 "text_places": ["top": ["kind": "none", "words": "", "file": "/f"]]]]
        let data = BoardExport.forExport(Board.from(dict: board.toDict(), relativeTo: nil).toDict()
            .merging(["voice_settings": ["plugin": "C:\\Users\\tony\\VST\\Voice.vst3"]]) { _, b in b })
        check("the Icecast password and the stream key are left out",
              data["stream_password"] as? String == "" && data["video_key"] as? String == ""
                && data["mac_video_key_server"] as? String == "")
        check("so are the recording folder and the last folders",
              data["record_folder"] as? String == "" && data["last_sound_dir"] as? String == ""
                && data["last_playlist_dir"] as? String == "")
        check("and a file the words on the picture are read from",
              ((data["text_places"] as? [String: Any])?[C.placeTop] as? [String: Any])?["file"]
                as? String == "")
        let station = (data["stream_stations"] as? [[String: Any]])?.first ?? [:]
        check("every saved station is cleaned the same way",
              station["stream_password"] as? String == "" && station["video_key"] as? String == ""
                && ((station["text_places"] as? [String: Any])?["top"] as? [String: Any])?["file"]
                    as? String == "")
        check("an export has a name", data["never_named"] as? Bool == false)
        check("a voice plugin goes by its file name alone",
              (data["voice_settings"] as? [String: Any])?["plugin"] as? String == "Voice.vst3")

        // The picture travels beside the sounds.
        let source = (root as NSString).appendingPathComponent("export source")
        let sound = (source as NSString).appendingPathComponent("intro.wav")
        let picture = (source as NSString).appendingPathComponent("card.png")
        put4(sound, "sound")
        put4(picture, "picture")
        let show = Board()
        show.slots[0].filepath = sound
        show.pictureFile = picture
        show.streamStations = [["stream_name": "Gone", "picture_file": "/Nowhere/gone.png"],
                               ["stream_name": "Same", "picture_file": picture]]
        let target = BoardExport.target(in: root, name: "Picture show")
        do {
            let result = try BoardExport.export(data: BoardExport.forExport(show.toDict()),
                                                paths: BoardExport.soundPaths(show),
                                                to: target, name: "Picture show")
            check("the picture is not counted as a sound", result.copied == 1 && result.missing.isEmpty,
                  "\(result.copied), \(result.missing)")
            let raw = json4(result.board) ?? [:]
            check("it is copied beside the sounds and named relative to the board",
                  raw["picture_file"] as? String == "Sounds/card.png"
                    && FileManager.default.fileExists(atPath:
                        (target as NSString).appendingPathComponent("Sounds/card.png")),
                  "\(String(describing: raw["picture_file"]))")
            let stations = raw["stream_stations"] as? [[String: Any]] ?? []
            check("a station's missing picture is left out rather than carried",
                  stations.first?["picture_file"] as? String == "")
            check("and a station sharing the board's picture shares its copy",
                  stations.last?["picture_file"] as? String == "Sounds/card.png")
            check("the exported board finds its picture wherever it is opened",
                  Board.load(result.board)?.pictureFile
                    == ((target as NSString).appendingPathComponent("Sounds/card.png") as NSString)
                        .standardizingPath)
        } catch {
            check("the export with a picture runs", false, "\(error)")
        }
    }

    // ------------------------------------------------------------ studio ---

    private func testCarryStudio() {
        out.append("")
        out.append("File, New, the demo and an import keep the studio (Windows' _carry_studio)")
        let before = Board.from(dict: ["device_hostapi": "Windows WASAPI",
                                       "mic_output_name": "Headphones"], relativeTo: nil)
        before.deviceUID = "main-card"; before.deviceName = "Desk"
        before.bankDevices = [2: "bank-card"]
        before.micDeviceUID = "mic-card"; before.micDeviceName = "Microphone"
        before.micGainDB = 6; before.micMonitor = true; before.micOutputUID = "phones"
        before.sendOn = true; before.sendDeviceUID = "cable"; before.sendDeviceName = "Drop Deck Audio"
        before.sendGainDB = -3; before.sendMinus = "TeamTalk"; before.sendMonitor = true
        var source = SourceConfig(); source.name = "TeamTalk"; source.deviceUID = "tt"
        before.sources = [source]
        before.stream.sendMic = false
        let fresh = Board.from(dict: ["send_device_hostapi": "stale"], relativeTo: nil)
        fresh.carryStudio(from: before)
        check("the sound cards stay",
              fresh.deviceUID == "main-card" && fresh.deviceName == "Desk"
                && fresh.bankDevices == [2: "bank-card"])
        check("the microphone stays",
              fresh.micDeviceUID == "mic-card" && fresh.micDeviceName == "Microphone"
                && fresh.micGainDB == 6 && fresh.micMonitor && fresh.micOutputUID == "phones"
                && fresh.micChannel == before.micChannel)
        check("the send stays, so Command N never drops a call",
              fresh.sendOn && fresh.sendDeviceUID == "cable" && fresh.sendGainDB == -3
                && fresh.sendMinus == "TeamTalk" && fresh.sendMonitor)
        check("the sources stay", fresh.sources.map(\.name) == ["TeamTalk"])
        check("and a microphone kept off the air stays off it", !fresh.stream.sendMic)
        let d = fresh.toDict()
        check("Windows' own halves of the studio go with it",
              d["device_hostapi"] as? String == "Windows WASAPI"
                && d["mic_output_name"] as? String == "Headphones"
                && d["send_device_hostapi"] == nil)
        check("the studio is all that is carried", fresh.assignedTotal == 0 && fresh.slots.count == 80)
    }

    private func testMuteSoloByName() {
        out.append("")
        out.append("Mute and solo survive a change of board, by source name")
        var guest = SourceConfig(); guest.id = "old-guest"; guest.name = "Guest"; guest.muted = true
        var phone = SourceConfig(); phone.id = "old-phone"; phone.name = "Phone"
        var carry = MainWindow.SourceCarry()
        carry.muted = ["Guest": true, "Phone": false]
        carry.soloedName = "Phone"
        carry.running = [guest, phone]
        var newGuest = SourceConfig(); newGuest.id = "new-guest"; newGuest.name = "Guest"
        var newPhone = SourceConfig(); newPhone.id = "new-phone"; newPhone.name = "Phone"
        let wanted = MainWindow.carriedConfigs([newGuest, newPhone], carry)
        check("a muted source stays muted under the new board",
              wanted.first?.muted == true && wanted.last?.muted == false)
        check("without touching the board's own list", !newGuest.muted)
        check("solo follows the source by name to its new id",
              MainWindow.carriedSolo(carry, wanted: wanted, micKey: micDuckKey) == "new-phone")
        var gone = carry; gone.soloedName = "Nobody here"
        check("a solo on a source the new board has not got is no solo, never silence",
              MainWindow.carriedSolo(gone, wanted: wanted, micKey: micDuckKey) == nil)
        var mic = carry; mic.micSoloed = true
        check("the microphone stays soloed",
              MainWindow.carriedSolo(mic, wanted: wanted, micKey: micDuckKey) == micDuckKey)
        check("the same sources with new ids and mute are the same list, left running",
              MainWindow.sameSources([guest, phone], wanted))
        var louder = newPhone; louder.gainDB = 6
        check("a real difference is not", !MainWindow.sameSources([guest, phone], [newGuest, louder]))
    }

    private func testBoardChangeWords() {
        out.append("")
        out.append("What a change of board says, in one line (Windows 4.0.1)")
        check("opening a board on air is refused, with the key for where the show is",
              MainWindow.onAirBoardRefusal(videoOn: true, radioOn: false, liveTo: C.liveToAudio)
                == "You are on air. Come off air first, Command B, then open another board"
                && MainWindow.onAirBoardRefusal(videoOn: false, radioOn: true, liveTo: C.liveToVideo)
                    == "You are on air. Come off air first, Option Shift B, then open another board")
        check("picking a station on air is refused in Windows' words",
              MainWindow.stationRefusal(videoOn: false, radioOn: true, liveTo: C.liveToAudio)
                == "Come off air first, Option Shift B, then change station")
        check("a station that changes the microphone says so",
              MainWindow.stationMicWords(true) == "Your microphone goes out with this station"
                && MainWindow.stationMicWords(false) == "Your microphone is not sent with this station")
        check("global hotkeys on, with how to turn them off",
              MainWindow.hotkeyNotes(wasOn: false, on: true, count: 3, refused: [], clashes: [])
                == ["Global hotkeys on, 3 active. Command G turns them off"])
        check("none assigned",
              MainWindow.hotkeyNotes(wasOn: false, on: true, count: 0, refused: [], clashes: [])
                == ["Global hotkeys on, none assigned"])
        check("off, when the board before had them on",
              MainWindow.hotkeyNotes(wasOn: true, on: false, count: 0, refused: [], clashes: [])
                == ["Global hotkeys off"]
                && MainWindow.hotkeyNotes(wasOn: false, on: false, count: 0, refused: [],
                                          clashes: []).isEmpty)
        let refused = MainWindow.hotkeyNotes(wasOn: false, on: true, count: 1,
                                             refused: ["Control Option 1"], clashes: [])
        check("a key another program holds is said",
              refused.last == "These global hotkeys could not be registered, most likely because "
                + "another program already uses them: Control Option 1")
        let board = Board()
        for i in 0..<3 { board.slots[i].filepath = "/m/\(i).wav" }
        check("the notes go on the end of the Loaded line, nothing cut off",
              MainWindow.loadedLine(name: "Show", board: board,
                                    notes: ["Still sending your whole show to Drop Deck Audio, as before",
                                            "Global hotkeys off"])
                == "Loaded Show, 3 sounds. 3 sounds still missing: File, Relink missing sounds. "
                 + "Still sending your whole show to Drop Deck Audio, as before. Global hotkeys off")
    }

    private func testStationSnapshot() {
        out.append("")
        out.append("Cancel in Preferences puts back everything a picked station changed")
        let board = Board()
        board.stream.name = "Mine"
        board.stream.host = "mine.example.org"
        board.stream.sendMic = true
        board.screen = C.screenAll
        board.colourAccent = C.colourAccent
        board.streamStations = [["stream_name": "Theirs", "stream_host": "theirs.example.org",
                                 "stream_mic": false, "video_server": "facebook",
                                 "picture": C.pictureCard, "colour_text": C.colourText,
                                 "video_width": 640, "video_height": 360]]
        let before = (board.toDict() as NSDictionary)
        let snapshot = StationSnapshot(board)
        check("loading the station changes the board", board.loadStation("Theirs")
                && board.stream.host == "theirs.example.org" && !board.stream.sendMic)
        snapshot.restore(to: board)
        check("and the snapshot puts every bit of it back",
              before.isEqual(to: board.toDict()))
    }
}
