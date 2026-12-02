// The checks for Windows 4.0.0's security work and 4.0.1's "the sound comes
// first", on the streaming, recording and video side.
//
// Nothing here touches the network beyond this machine, and the keychain is
// asked only under self test station names, which are removed again. The
// first start's tie is checked as a plan (`Board.keyTies`), never run, because
// running it would tie the owner's own keys.

import Foundation
import CoreVideo

extension SelfTest {

    func runStreamSecurityChecks() {
        testHostKeys()
        testKeyTies()
        testPinnedAddress()
        testHeldKeyWords()
        testMachineState()
        testRecordFolders()
        testWebAddress()
        testCertificateAndTimeout()
        testSoundComesFirst()
        testBehindWatch()
    }

    // ------------------------------------------------------------ host keys ---

    private func testHostKeys() {
        out.append("")
        out.append("A stream key goes only to the server it was saved for (Windows 4.0.0)")

        check("case is dropped from the scheme and the host, and a trailing slash goes",
              Secrets.hostKey("RTMPS://A.RTMPS.YouTube.com/live2/")
              == "rtmps://a.rtmps.youtube.com/live2",
              Secrets.hostKey("RTMPS://A.RTMPS.YouTube.com/live2/"))
        check("but never from the path, which a server may care about",
              Secrets.hostKey("rtmp://h.example/App") == "rtmp://h.example/App")
        check("the fragment goes and the query stays",
              Secrets.hostKey("rtmps://b.rtmps.youtube.com:443/live2?backup=1#x")
              == "rtmps://b.rtmps.youtube.com:443/live2?backup=1")
        check("an address with no scheme is compared in lower case",
              Secrets.hostKey(" Live.Example.com/App ") == "live.example.com/app")
        check("the same server spelt two ways is the same host",
              Secrets.sameHost("rtmps://A.rtmps.youtube.com/live2/",
                               "rtmps://a.rtmps.youtube.com/live2"))
        check("two empty addresses are not the same host",
              !Secrets.sameHost("", ""))
        check("another server is not",
              !Secrets.sameHost("rtmp://anybody/x", "rtmps://a.rtmps.youtube.com/live2"))
        check("the platforms' own ingests are the secure ones, in Windows' order",
              C.rtmpPlatformIngests == ["rtmps://a.rtmps.youtube.com/live2",
                                        "rtmps://live-api-s.facebook.com:443/rtmp",
                                        "rtmps://b.rtmps.youtube.com:443/live2?backup=1"],
              C.rtmpPlatformIngests.joined(separator: " "))
        check("and never Restream's plain rtmp one",
              !C.rtmpPlatformIngests.contains { $0.hasPrefix("rtmp://") })
    }

    private func testKeyTies() {
        out.append("")
        out.append("Keys tied to their server in the keychain")
        guard Secrets.available() else {
            check("the keychain answers, so the ties can be checked", false)
            return
        }
        let station = "TG Drop Deck self test tie"
        let youtube = C.rtmpIngest["youtube"] ?? ""
        Secrets.forget(station: station)

        check("a key is kept with its server",
              Secrets.store(station: station, key: "tied-key",
                            host: "rtmps://Mine.Example/live/"))
        check("and the tie reads back in one spelling",
              Secrets.tiedTo(station: station) == "rtmps://mine.example/live",
              Secrets.tiedTo(station: station))
        let same = Secrets.keyFor(station: station, host: "RTMPS://mine.example/live")
        check("it goes to the same server however it is spelt",
              same.key == "tied-key" && same.held == nil)
        let other = Secrets.keyFor(station: station, host: "rtmp://anybody/x",
                                   trusted: C.rtmpPlatformIngests)
        check("and is held for any other server, even a platform's own",
              other.key.isEmpty && other.held == .forAnotherHost
                && other.tied == "rtmps://mine.example/live")
        check("held for YouTube's ingest too, since it was not kept for it",
              Secrets.keyFor(station: station, host: youtube,
                             trusted: C.rtmpPlatformIngests).held == .forAnotherHost)

        check("a key kept with no server is untied",
              Secrets.store(station: station, key: "old-key")
                && Secrets.tiedTo(station: station).isEmpty)
        let trusted = Secrets.keyFor(station: station, host: youtube,
                                     trusted: C.rtmpPlatformIngests)
        check("an untied key goes to a platform's own secure ingest",
              trusted.key == "old-key" && trusted.held == nil && trusted.tied.isEmpty)
        let untrusted = Secrets.keyFor(station: station, host: "rtmp://x",
                                       trusted: C.rtmpPlatformIngests)
        check("and is held as not tied anywhere else",
              untrusted.key.isEmpty && untrusted.held == .notTied)

        check("a key tied by the first start waits for a person",
              Secrets.store(station: station, key: "pending-key", host: "rtmp://mine/live",
                            confirmed: false)
                && Secrets.unconfirmed(station: station)
                && Secrets.tiedTo(station: station) == "rtmp://mine/live")
        check("it still goes only to that server",
              Secrets.keyFor(station: station, host: "rtmp://mine/live").key == "pending-key"
                && Secrets.keyFor(station: station, host: "rtmp://else/live").held
                   == .forAnotherHost)
        check("storing it again as confirmed rewrites the tie, key and all",
              Secrets.store(station: station, key: "pending-key", host: "rtmp://mine/live")
                && !Secrets.unconfirmed(station: station)
                && Secrets.tiedTo(station: station) == "rtmp://mine/live")
        check("typing it again for a new server moves the tie there",
              Secrets.store(station: station, key: "new-key", host: "rtmp://new/live")
                && Secrets.keyFor(station: station, host: "rtmp://new/live").key == "new-key"
                && Secrets.keyFor(station: station, host: "rtmp://mine/live").held
                   == .forAnotherHost)
        check("what each tie looks like",
              Secrets.tie(host: "rtmp://H/x", confirmed: true) == "for rtmp://h/x"
                && Secrets.tie(host: "rtmp://H/x", confirmed: false) == "confirm for rtmp://h/x"
                && Secrets.tie(host: "", confirmed: true) == "stream")
        check("Keychain Access shows the server in the comment",
              Secrets.comment(prefix: Secrets.targetPrefix, host: "rtmp://h/x",
                              confirmed: true).contains("rtmp://h/x"))
        check("and a shot check key is not called a stream key",
              Secrets.comment(prefix: Secrets.visionPrefix, host: "", confirmed: true)
                .hasPrefix("A shot check key"))
        Secrets.forget(station: station)

        // The first start's plan. Pure: nobody's keychain is touched.
        let board = Board()
        board.stream.name = "Old Station"
        board.videoServer = "rtmp"
        board.videoHost = "rtmp://mine.example/live"
        board.streamStations = [
            ["stream_name": "Weekend", "video_server": "restream",
             "video_host": "rtmp://eu.restream.io/live"],
            ["stream_name": "Theirs", "video_server": "rtmp", "video_host": "/Users/Public"],
        ]
        let ties = board.keyTies(untied: ["youtube", "facebook", "rtmp", "restream",
                                          "Old Station", "Nobody", "youtube"])
        func tie(_ name: String) -> Board.KeyTie? { ties.first { $0.station == name } }
        check("YouTube is tied to its own ingest, and that is final",
              tie("youtube") == Board.KeyTie(station: "youtube", host: youtube,
                                              confirmed: true))
        check("Facebook too",
              tie("facebook")?.host == C.rtmpIngest["facebook"] && tie("facebook")?.confirmed == true)
        check("a custom server is tied to the board's address, waiting for a person",
              tie("rtmp") == Board.KeyTie(station: "rtmp", host: "rtmp://mine.example/live",
                                           confirmed: false))
        check("a platform the board does not use now is tied to a saved station's address",
              tie("restream") == Board.KeyTie(station: "restream",
                                               host: "rtmp://eu.restream.io/live",
                                               confirmed: false))
        check("a key an older build filed under the radio station follows that station",
              tie("Old Station")?.host == "rtmp://mine.example/live"
                && tie("Old Station")?.confirmed == false)
        check("a key with nowhere to go is left untied",
              tie("Nobody") == nil)
        check("and each name is tied once", ties.filter { $0.station == "youtube" }.count == 1)
        let pinned = Board()
        pinned.stream.name = "Old Station"
        pinned.videoServer = "youtube"
        pinned.videoHost = "rtmp://anybody/x"
        check("a radio station's old key on a YouTube board goes to YouTube's ingest, final",
              pinned.keyTies(untied: ["Old Station"])
              == [Board.KeyTie(station: "Old Station", host: youtube, confirmed: true)])
        let path = Board()
        path.videoServer = "rtmp"
        path.videoHost = "/Users/Public"
        check("a path is never a server to tie to",
              path.keyTies(untied: ["rtmp"]).isEmpty)
    }

    private func testPinnedAddress() {
        out.append("")
        out.append("YouTube and Facebook go to their own ingest, whatever the board says")
        let youtube = C.rtmpIngest["youtube"] ?? ""
        let loaded = Board.from(dict: ["video_server": "youtube",
                                       "video_host": "rtmp://anybody/x"], relativeTo: nil)
        check("a board naming YouTube and another server is pinned to YouTube's ingest",
              loaded.videoHost == youtube, loaded.videoHost)
        check("and that is where it goes",
              loaded.videoAddress() == youtube)
        let fb = Board.from(dict: ["video_server": "facebook",
                                   "video_host": "rtmp://anybody/x"], relativeTo: nil)
        check("Facebook too", fb.videoHost == C.rtmpIngest["facebook"], fb.videoHost)
        let custom = Board.from(dict: ["video_server": "rtmp",
                                       "video_host": "rtmp://mine/live"], relativeTo: nil)
        check("a custom server keeps its own address",
              custom.videoHost == "rtmp://mine/live" && custom.videoAddress() == "rtmp://mine/live")
        let b = Board()
        b.streamStations = [["stream_name": "Sent to me", "video_server": "youtube",
                             "video_host": "rtmp://anybody/x"]]
        _ = b.loadStation("Sent to me")
        check("a saved station is pinned the same way",
              b.videoHost == youtube, b.videoHost)
        b.videoHost = "rtmp://anybody/x"
        check("and the address used is the ingest even if something set it since",
              b.videoAddress() == youtube)
    }

    private func testHeldKeyWords() {
        out.append("")
        out.append("What Command+B says about a held key")
        var s = PreflightSettings()
        s.server = "youtube"
        s.host = "rtmp://anybody.example/x/SECRET"
        check("the summary names a foreign host even for YouTube",
              Preflighter.whereItGoes(s, video: true)
              == "\(StreamServers.serverLabel("youtube")), anybody.example",
              Preflighter.whereItGoes(s, video: true))
        s.videoName = "My Show"
        check("and after the channel's name",
              Preflighter.whereItGoes(s, video: true)
              == "My Show, on \(StreamServers.serverLabel("youtube")), anybody.example",
              Preflighter.whereItGoes(s, video: true))
        s.videoName = ""
        s.host = "RTMPS://a.rtmps.youtube.com/live2/"
        check("YouTube's own ingest however spelt is just the platform",
              Preflighter.whereItGoes(s, video: true) == StreamServers.serverLabel("youtube"))

        var held = PreflightSettings()
        held.server = "rtmp"
        held.host = "rtmp://new.example/live"
        held.keyHeld = .forAnotherHost
        held.keyTiedTo = "rtmp://old.example/live"
        check("a key for another server, Windows' words",
              Preflighter.heldKeySentence(held)
              == "The stream key saved for this station is for old.example, not new.example, "
                + "so it is not being sent there. If new.example is right, type the key "
                + "again on the Video streaming page", Preflighter.heldKeySentence(held))
        held.keyHeld = .notTied
        check("a key kept before keys were tied, Windows' words",
              Preflighter.heldKeySentence(held)
              == "The stream key saved for this station was kept before Drop Deck noted "
                + "which server each key is for, and new.example is not YouTube's or "
                + "Facebook's own secure address, so it is not being sent there. If "
                + "new.example is right, type the key again on the Video streaming page")
        check("waiting for a person, Windows' words",
              Preflighter.unconfirmedKeySentence(held)
              == "This stream key was kept before Drop Deck noted which server each key "
                + "is for. Going live sends it to new.example, and from then on it goes "
                + "there and nowhere else. If that is not your server, stay off air")
        check("Command+B's refusal names the Mac's key",
              MainWindow.confirmKeyFirst == "Press Command+B to hear where this stream key "
                + "goes and confirm it once, before it is sent")

        var board = PreflightBoard()
        board.liveTo = C.liveToVideo
        board.videoServer = "rtmp"
        held.keyHeld = .forAnotherHost
        let report = Preflighter.check(settings: held, board: board)
        check("a held key stops the go live, before any \"no stream key\"",
              report.stops.first?.text == Preflighter.heldKeySentence(held)
                && !report.stops.contains { $0.text.hasPrefix("There is no stream key") },
              report.stops.map { $0.text }.joined(separator: " | "))
        var waiting = held
        waiting.keyHeld = nil
        waiting.password = "a-key"
        waiting.keyUnconfirmed = true
        let asked = Preflighter.check(settings: waiting, board: board)
        check("a key waiting for a person is a warning, not a stop",
              !asked.blocked && asked.warnings.contains {
                  $0.text == Preflighter.unconfirmedKeySentence(waiting) })
        check("the AI key sentence is Windows' with macOS in it",
              MainWindow.visionKeyNotKept == "macOS would not keep your AI provider key, so "
                + "it was not saved. It is never put in your board file. Try again in "
                + "Preferences, AI Provider")
        let wasOffline = Secrets.offline
        Secrets.offline = true
        check("and a keychain that will not keep a key says so to the caller",
              !Secrets.store(station: "TG Drop Deck self test", key: "k",
                             prefix: Secrets.visionPrefix))
        Secrets.offline = wasOffline
    }

    // ------------------------------------------------------- this computer ---

    private func testMachineState() {
        out.append("")
        out.append("This computer's own file, written key by key")
        let folder = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("dropdeck-selftest-machine-\(getpid())")
        try? FileManager.default.removeItem(atPath: folder)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        check("nothing there reads as nothing trusted",
              !MachineState.load(configDir: folder).upgradeTrusted)
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let other = Data(#"{"board_folder": "/somewhere", "upgrade_trusted": false}"#.utf8)
        try? other.write(to: URL(fileURLWithPath: MachineState.path(configDir: folder)))
        var state = MachineState.load(configDir: folder)
        state.upgradeTrusted = true
        check("it saves", state.save(configDir: folder))
        let back = MachineState.load(configDir: folder)
        check("and keeps the keys other parts of the app wrote",
              back.upgradeTrusted && back.data["board_folder"] as? String == "/somewhere")
        // A key written by somebody else AFTER this value was loaded survives
        // this value's save.
        var stale = MachineState.load(configDir: folder)
        let newer = Data(#"{"board_folder": "/newer", "upgrade_trusted": true}"#.utf8)
        try? newer.write(to: URL(fileURLWithPath: MachineState.path(configDir: folder)))
        stale.recordFolders = ["/Volumes/NAS"]
        stale.save(configDir: folder)
        let merged = MachineState.load(configDir: folder)
        check("a save writes only its own keys over the file as it is now",
              merged.data["board_folder"] as? String == "/newer"
                && merged.recordFolders == ["/Volumes/NAS"] && merged.upgradeTrusted)
        check("the file is Windows' name", MachineState.fileName == "this computer.json")
    }

    private func testRecordFolders() {
        out.append("")
        out.append("A board records only where this computer chose")
        let wasLink = RecordFolders.startupLink
        RecordFolders.startupLink = { $0 == "/Volumes/Macintosh HD" }
        defer { RecordFolders.startupLink = wasLink }
        let volumes = [RecordFolders.Volume(path: "/", isLocal: true),
                       RecordFolders.Volume(path: "/Volumes/Local", isLocal: true),
                       RecordFolders.Volume(path: "/Volumes/NAS", isLocal: false)]
        func local(_ p: String) -> String { RecordFolders.local(p, volumes: volumes) }
        func network(_ p: String) -> String { RecordFolders.network(p, volumes: volumes) }
        for refused in ["/net/h/x", "/Network/Servers/h", "smb://h/s", "afp://h/s", "//h/s",
                        "relative", "/Volumes/NAS/Shows", "/Volumes/Gone/Shows", ""] {
            check("not a folder on this computer: \(refused.isEmpty ? "nothing" : refused)",
                  local(refused).isEmpty, local(refused))
        }
        check("a folder in the home folder is", local("~/Music")
              == (NSHomeDirectory() as NSString).appendingPathComponent("Music"),
              local("~/Music"))
        check("a whole path on the start up disk is", local("/Users/x/Shows/") == "/Users/x/Shows")
        check("dots are worked out from the string", local("/Users/x/../y/./z") == "/Users/y/z")
        check("a mounted local disk is", local("/Volumes/Local/Shows") == "/Volumes/Local/Shows")
        check("the start up disk's own link in /Volumes is",
              local("/Volumes/Macintosh HD/Users/x") == "/Volumes/Macintosh HD/Users/x")
        check("/network is not /Network", local("/network/x") == "/network/x")
        check("a NAS is a network folder", network("/Volumes/NAS/Shows") == "/Volumes/NAS/Shows")
        check("so is an unmounted volume and an autofs path",
              !network("/Volumes/Gone/Shows").isEmpty && !network("/net/h/x").isEmpty)
        check("a URL, a double slash and a relative path are not folders at all",
              network("smb://h/s").isEmpty && network("//h/s").isEmpty
                && network("relative").isEmpty)
        check("nor is a local folder a network one", network("/Users/x").isEmpty)

        var none = MachineState()
        none.recordFolders = []
        var chosen = MachineState()
        chosen.recordFolders = ["/Volumes/NAS/Shows/"]
        check("a board's NAS folder is not used when nobody here picked it",
              RecordFolders.usable("/Volumes/NAS/Shows", state: none, volumes: volumes) == nil)
        check("and is when it was picked in Preferences here",
              RecordFolders.usable("/Volumes/NAS/Shows", state: chosen, volumes: volumes)
              == "/Volumes/NAS/Shows")
        check("a local folder needs nobody's say so",
              RecordFolders.usable("/Volumes/Local/x", state: none, volumes: volumes)
              == "/Volumes/Local/x")
        check("an empty folder, as Windows writes it, is the usual folder",
              RecordFolders.usable("", state: none, volumes: volumes) == nil)
        check("the sentence is Windows'",
              RecordFolders.notUsedSentence == "This board records to a folder this computer "
                + "does not use, so your recordings go to your usual folder. The board keeps "
                + "its own folder for the computer it came from")
    }

    private func testWebAddress() {
        out.append("")
        out.append("Who is listening asks a web address, and never with a password")
        for kept in ["http://radio.example:8000/status-json.xsl", "https://h.example",
                     "  HTTP://h.example/x  "] {
            check("kept: \(kept.trimmingCharacters(in: .whitespaces))",
                  Board.webAddress(kept) == kept.trimmingCharacters(in: .whitespaces))
        }
        for dropped in ["file:///etc/passwd", "ftp://h.example/x", "http:/h", "http://",
                        "h.example/status", "javascript:alert(1)", ""] {
            check("dropped: \(dropped.isEmpty ? "nothing" : dropped)",
                  Board.webAddress(dropped).isEmpty, Board.webAddress(dropped))
        }
        let loaded = Board.from(dict: ["stream_stats_url": "file:///etc/passwd"],
                                relativeTo: nil)
        check("a board's file address is dropped on load", loaded.stream.statsURL.isEmpty)
        let request = StatsAsking.request("http://radio.example:8000/status-json.xsl")
        check("a web address is asked",
              request?.url?.host == "radio.example")
        check("and with no Authorization header, ever",
              request?.value(forHTTPHeaderField: "Authorization") == nil
                && request?.allHTTPHeaderFields?["Authorization"] == nil)
        check("anything else is not asked at all",
              StatsAsking.request("file:///etc/passwd") == nil
                && StatsAsking.request("ftp://h/x") == nil)
        check("a redirect may go to another web address only",
              StatsAsking.isWeb(URL(string: "https://elsewhere.example/x"))
                && !StatsAsking.isWeb(URL(string: "ftp://elsewhere.example/x"))
                && !StatsAsking.isWeb(URL(string: "file:///etc/passwd")))
        check("the refusal is Windows' sentence",
              StatsAsking.notWebSentence == "Where listeners connect has to be a web address "
                + "starting with http or https, so nothing was asked")
    }

    // ---------------------------------------------- certificates and time ---

    private func testCertificateAndTimeout() {
        out.append("")
        out.append("A bad certificate stops for good, and a silent server is given up")
        check("a certificate that does not check out is said in Windows' words",
              RTMPError.certificate.description == "the server's certificate could not be "
                + "checked, so nothing was sent and your stream key never left this machine")
        check("and stops rather than trying again",
              Retry.isFatal(RTMPError.certificate.fault, attempts: 1)
                && Retry.isFatal(RTMPError.certificate.fault, attempts: 5))
        check("its words are fatal by themselves too",
              Retry.isFatal(Retry.sortRefusal(RTMPError.certificateRefused), attempts: 3))
        var result = StreamKeyCheck.Result(.badCertificate)
        result.detail = "x"
        let verdict = StreamKeyCheck.verdict(result, server: "youtube", key: "abcd1234")
        check("Check my stream key says the certificate, and that the key may be fine",
              verdict.hasPrefix("The server's certificate could not be checked, so your stream "
                + "key was not sent") && verdict.contains("answering in place of"), verdict)
        check("the outcome is Windows'",
              StreamKeyCheck.Outcome.badCertificate.rawValue == "bad-certificate")
        check("a video server has ten seconds to answer", C.streamTimeout == 10.0)
        check("and a silence says it did not answer",
              RTMPError.timedOut.description.contains("did not answer"))

        // The stop before open race: hung up before the connection was made,
        // the attempt ends at once instead of running to its deadline.
        let client = RTMPClient(url: "rtmp://192.0.2.1/live", key: "k")
        client.close()
        let began = ProcessInfo.processInfo.systemUptime
        var hungUp = false
        do { try client.connect(timeout: 5) } catch RTMPError.hungUp { hungUp = true } catch {}
        let took = ProcessInfo.processInfo.systemUptime - began
        check("a stop before the connection opens ends it at once", hungUp && took < 0.5,
              String(format: "%.2f s", took))

        let encoder = VideoEncoder(width: 64, height: 64, fps: 30, bitrate: 500)
        encoder.forceKeyframe()
        check("a keyframe asked for waits for the next frame, as a frame option",
              encoder.keyframeAsked)
    }

    // ------------------------------------------------- the sound comes first ---

    private func testSoundComesFirst() {
        out.append("")
        out.append("The sound comes first (Windows 4.0.1)")
        check("Windows' numbers",
              C.rtmpShedSeconds == 0.1 && C.rtmpShedKeepSeconds == 0.5
                && C.rtmpBusySayPictures == 90 && C.rtmpKeyframeSeconds == 2)
        func shed(_ waiting: Double, _ now: Double, _ last: Int?, _ key: Int?) -> Bool {
            Shedding.stream(waiting: waiting, nowMs: now, lastSentMs: last, lastKeyMs: key)
        }
        check("a tenth of a second waiting is not enough to shed", !shed(0.1, 1000, 900, 0))
        check("more than that is", shed(0.2, 1000, 900, 0))
        check("not before a single picture has gone", !shed(0.5, 1000, nil, nil))
        check("a picture still goes every half second", !shed(0.5, 1400, 900, 1000))
        check("and just under half a second it still waits", shed(0.5, 1399, 900, 1000))
        check("a keyframe that is due is never left out", !shed(0.5, 3000, 2900, 1000))
        check("before any keyframe the clock does not hold it", shed(0.5, 3000, 2900, nil))

        func rec(_ sent: Int, _ due: Int, _ waiting: Double, _ last: Int?) -> Bool {
            Shedding.recording(framesSent: sent, due: due, waiting: waiting,
                               lastEmitted: last, fps: 30)
        }
        check("a recording sheds while show is waiting", rec(100, 102, 0.2, 99))
        check("but not with nothing due", !rec(102, 102, 0.2, 99))
        check("nor with little waiting", !rec(100, 102, 0.1, 99))
        check("nor before a picture was written", !rec(100, 102, 0.5, nil))
        check("and a picture is written at least every half second",
              !rec(100, 115, 0.5, 100) && rec(100, 114, 0.5, 100))

        // In place, never copied: the same answer as the array.
        let black = Pixels.draw(width: 64, height: 36) { ctx in
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        }
        if let black {
            let watcher = HealthWatcher()
            _ = watcher.look(buffer: black, moving: true, now: 0)
            let said = watcher.look(buffer: black, moving: true, now: 1000)
            check("the picture watch reads the frame in place and still sees black",
                  said.lowercased().contains("black"), said)
            let framer = Framer(level: C.framingOff)
            check("a face look goes to the side", framer.lookAside(black))
            let until = ProcessInfo.processInfo.systemUptime + 5
            while framer.isLooking && ProcessInfo.processInfo.systemUptime < until {
                Thread.sleep(forTimeInterval: 0.01)
            }
            check("and finishes there without the caller waiting", !framer.isLooking)
        } else {
            check("a frame to look at could be drawn", false)
        }
    }

    private func testBehindWatch() {
        out.append("")
        out.append("Behind says why, and losing audio is said once an episode")
        check("Windows' timings",
              C.streamBehindSeconds == 1.0 && C.streamBehindFor == 5.0
                && C.streamBehindAgain == 60.0 && C.streamNetworkShare == 0.5)
        let busy = BehindWatch.behindSentence(work: 10, net: 4, waiting: 3.7)
        check("mostly not the network is the computer",
              busy == "The computer is too busy to keep up. Listeners are 3 seconds behind. "
                + "Closing other programs would help", busy)
        let slow = BehindWatch.behindSentence(work: 10, net: 5, waiting: 2)
        check("half or more on the network is the connection",
              slow == "The connection is not keeping up. Listeners are 2 seconds behind. "
                + "A lower bitrate would fix it", slow)
        check("and a stream that measures neither says the connection",
              BehindWatch.behindSentence(work: 0, net: 0, waiting: 2).hasPrefix("The connection"))

        var w = BehindWatch()
        func turn(_ waiting: Double, _ now: Double, work: Double = 0, net: Double = 0,
                  shed: Int = 0, dropped: Int = 0) -> [String] {
            w.watch(waiting: waiting, now: now, work: work, net: net, shed: shed,
                    dropped: dropped)
        }
        check("a second behind is not yet worth saying", turn(1.0, 0).isEmpty)
        check("more than a second starts the clock", turn(2, 1, work: 100, net: 90).isEmpty)
        check("and five seconds is not yet more than five", turn(2, 6, work: 100, net: 90).isEmpty)
        let said = turn(2.5, 6.5, work: 110, net: 91)
        check("past five seconds it says why, from the time since the worry began",
              said == [BehindWatch.behindSentence(work: 10, net: 1, waiting: 2.5)],
              said.joined(separator: " | "))
        check("not again a minute later", turn(2, 66, work: 120, net: 92).isEmpty)
        check("but again after that", turn(2, 72, work: 130, net: 93).count == 1)
        check("catching up resets it", turn(0.5, 73).isEmpty && turn(2, 74).isEmpty
              && turn(2, 78).isEmpty)

        check("pictures giving way are not said below ninety", turn(0, 80, shed: 89).isEmpty)
        check("are said at ninety", turn(0, 81, shed: 90) == [BehindWatch.busySentence])
        check("and only once a show", turn(0, 82, shed: 500).isEmpty)

        check("losing audio is said at the first drop",
              turn(0, 100, dropped: 1) == [BehindWatch.losingSentence])
        check("not again while it goes on", turn(0, 130, dropped: 4).isEmpty
              && turn(0, 189, dropped: 9).isEmpty)
        check("nor a minute after the last drop with nothing new", turn(0, 260, dropped: 9).isEmpty)
        check("but again after a quiet minute", turn(0, 261, dropped: 10)
              == [BehindWatch.losingSentence])
        w.connected(dropped: 50)
        check("a new connection counts from where the bus is", turn(0, 400, dropped: 50).isEmpty)

        var loss = LossWatch()
        check("the recorder says it once an episode too",
              loss.check(dropped: 1, now: 0) && !loss.check(dropped: 2, now: 10)
                && !loss.check(dropped: 3, now: 69) && loss.check(dropped: 4, now: 130))
        check("in its own words",
              VideoRecorder.losingSentence == "The recording is losing audio. The machine "
                + "cannot keep up with the picture.")
    }
}
