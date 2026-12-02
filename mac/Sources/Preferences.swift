// Preferences, and the window that proves what the keyboard really does.
//
// Eight tabs, the same eight the Windows copy has. Every field carries its own
// accessibility label, so the MSAA discipline of building each static text
// BEFORE its control, which most of dialogs.py is shaped around, is simply not
// needed here and a field cannot inherit the name of the row above it.
//
// The keyboard check is the Mac counterpart of tools/check_keyboard.py, and it
// is here rather than in a test for the same reason: some things can only be
// tested with a real keystroke. Whether VoiceOver hands a combination to this
// app is not knowable from any documentation, and calling the handler by hand
// proves nothing at all. So the app asks you to press the key and tells you
// exactly what arrived.

import AppKit
import Carbon.HIToolbox

extension MainWindow {

    /// `focusSendMic` opens on Send my microphone, for the go live window's
    /// Put it right when that box is why the microphone is not going out.
    func showPreferences(tab wanted: String? = nil, focusSendMic: Bool = false) {
        // The picture as it is before anything on these pages can change it,
        // so OK can tell whether the picture in use has to follow.
        let pictureAtOpen = pictureSettings()
        // The board's file changed while this was open: looked at once it
        // has closed, never under it (Windows' `_board_check_waiting`).
        defer {
            if keeper.checkWaiting {
                keeper.checkWaiting = false
                DispatchQueue.main.async { [weak self] in self?.checkBoardFile() }
            }
        }
        // Everything a station picked on these pages can change, so Cancel
        // puts it all back (Windows does, screen, corner, words and colours).
        let stationAtOpen = StationSnapshot(board)
        var stationPicked = false
        // The picture quality is not a picture setting, and it is fixed when
        // the encoder starts, so OK says when it changed live.
        let bitrateAtOpen = board.videoBitrate
        let alert = NSAlert()
        alert.messageText = "Preferences"
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let tabs = SettingsCategories()

        let outputs = AudioDevices.outputs()
        let inputs = AudioDevices.inputs()

        // ------------------------------------------------------------ output --
        let outputBox = stack()
        let devicePopup = NSPopUpButton()
        devicePopup.setAccessibilityLabel("Main output")
        devicePopup.addItem(withTitle: "System default output")
        for d in outputs { devicePopup.addItem(withTitle: d.name) }
        if let uid = board.deviceUID, let match = outputs.firstIndex(where: { $0.uid == uid }) {
            devicePopup.selectItem(at: match + 1)
        }
        outputBox.addArrangedSubview(field("Main output", devicePopup))
        outputBox.addArrangedSubview(note(
            "Leave a bank on the main output unless you want it on a separate channel of "
            + "your mixer. Ducking still works across outputs, and so does the stream: the "
            + "encoder takes the sum of everything whatever card it went to."))
        // Said HERE, under the control it is about, because this is the page
        // somebody hunting for "how do I get Drop Deck into Zoom" reads first,
        // and the answer is not on it. The Windows copy's version of this note
        // claimed the opposite outright until 3.6.1.
        outputBox.addArrangedSubview(note(
            "This is where your SOUNDS play, and it is not the whole show: your "
            + "microphone and every source you are catching live on the on air mix "
            + "rather than on this output. To give TeamTalk, Zoom or OBS the whole "
            + "show, use On air, Send this show to another program, Option+Shift+O. "
            + "Command+Shift+W reads out where everything is going."))

        var bankPopups: [Int: NSPopUpButton] = [:]
        for bank in 1...C.bankCount {
            let popup = NSPopUpButton()
            popup.setAccessibilityLabel("\(board.bankName(bank)) output")
            popup.addItem(withTitle: "Main output")
            for d in outputs { popup.addItem(withTitle: d.name) }
            if let uid = board.bankDevices[bank],
               let match = outputs.firstIndex(where: { $0.uid == uid }) {
                popup.selectItem(at: match + 1)
            }
            bankPopups[bank] = popup
            outputBox.addArrangedSubview(field("\(board.bankName(bank)) output", popup))
        }
        add(tabs, "Output", outputBox)

        // --------------------------------------------------- sounds and beds --
        let soundsBox = stack()
        let duckSlider = slider(Double(board.duckDB), -24, 0, 25, "How far the beds duck, in decibels")
        soundsBox.addArrangedSubview(field("How far the beds duck, in decibels", duckSlider))
        let talkDuckRows = TalkDuckRows(board: board)
        talkDuckRows.add(to: soundsBox)
        let fadeIn = text(String(format: "%.2f", board.bedFadeIn), "Bed fade in, seconds")
        soundsBox.addArrangedSubview(field("Bed fade in, seconds", fadeIn))
        let fadeOut = text(String(format: "%.2f", board.bedFadeOut), "Bed fade out, seconds")
        soundsBox.addArrangedSubview(field("Bed fade out, seconds", fadeOut))
        soundsBox.addArrangedSubview(note(
            "Zero is a real setting and means the bed plays exactly as recorded. A bed cued "
            + "on its first beat cannot ease in. Up to \(Int(C.maxBedFade)) seconds."))
        let stopPopup = NSPopUpButton()
        stopPopup.setAccessibilityLabel("Presses of Escape to stop everything")
        for n in C.minStopPresses...C.maxStopPresses {
            stopPopup.addItem(withTitle: n == 1 ? "1 press" : "\(n) presses")
        }
        stopPopup.selectItem(at: board.stopPresses - C.minStopPresses)
        soundsBox.addArrangedSubview(field("Presses of Escape to stop everything", stopPopup))
        let fadeStopBox = check("Fade when stopping, rather than cutting dead", board.stopFade)
        soundsBox.addArrangedSubview(fadeStopBox)
        add(tabs, "Sounds and beds", soundsBox)

        // ---------------------------------------------------------- playlist --
        let playlistBox = stack()
        let crossfade = text(String(format: "%.1f", board.playlist.crossfade),
                             "Crossfade between tracks, seconds")
        playlistBox.addArrangedSubview(field("Crossfade between tracks, seconds", crossfade))
        let warnBox = check("Beep before a track ends", board.warnBeforeEnd)
        playlistBox.addArrangedSubview(warnBox)
        let warnSeconds = text(String(format: "%.0f", board.warnSeconds),
                               "How many seconds before the end")
        playlistBox.addArrangedSubview(field("How many seconds before the end", warnSeconds))
        let cuePopup = NSPopUpButton()
        cuePopup.setAccessibilityLabel("Which sound")
        for cue in C.cueSounds { cuePopup.addItem(withTitle: cue.label) }
        cuePopup.selectItem(at: C.cueSounds.firstIndex { $0.key == board.cueSound } ?? 0)
        playlistBox.addArrangedSubview(field("Which sound", cuePopup))
        let cueLevel = slider(Double(board.cueLevelDB), Double(C.minCueLevelDB),
                              Double(C.maxCueLevelDB), 31, "How loud the beep is, in decibels")
        playlistBox.addArrangedSubview(field("How loud the beep is, in decibels", cueLevel))
        playlistBox.addArrangedSubview(note(
            "The beep plays on What I listen on, so it stays out of the show. It never "
            + "reaches the stream or a recording."))
        let monitorOnlyBox = check("The playlist fader only changes what YOU hear",
                                   board.playlistMonitorOnly)
        playlistBox.addArrangedSubview(monitorOnlyBox)
        playlistBox.addArrangedSubview(note(
            "On by default. Pull the music down in your own ears to hear your screen reader "
            + "and the listener hears no such thing, which is what a desk does. Turn it off "
            + "to make F7 and F8 change the level on air too."))
        add(tabs, "Playlist", playlistBox)

        // -------------------------------------------------------- microphone --
        let micBox = stack()
        let micPopup = NSPopUpButton()
        micPopup.setAccessibilityLabel("Microphone")
        micPopup.addItem(withTitle: "Default input")
        for d in inputs { micPopup.addItem(withTitle: d.name) }
        if let uid = board.micDeviceUID, let match = inputs.firstIndex(where: { $0.uid == uid }) {
            micPopup.selectItem(at: match + 1)
        }
        micBox.addArrangedSubview(field("Microphone", micPopup))

        let micChannelPopup = NSPopUpButton()
        micChannelPopup.setAccessibilityLabel("Which channel the voice is on")
        for c in MicChannel.allCases { micChannelPopup.addItem(withTitle: c.label) }
        micChannelPopup.selectItem(at: MicChannel.allCases.firstIndex(of: board.micChannel) ?? 0)
        micBox.addArrangedSubview(field("Which channel the voice is on", micChannelPopup))

        let micGain = slider(Double(board.micGainDB), Double(C.minMicGainDB),
                             Double(C.maxMicGainDB), 49, "Microphone gain, in decibels")
        micBox.addArrangedSubview(field("Microphone gain, in decibels", micGain))

        // "What I listen on" first, then the box (Windows 4.0.1). It was
        // "Hear yourself through", and it chooses far more than that: the
        // beep before a track ends and, on a card of its own, the whole show.
        // "There" in the box is this, right above it.
        let micOutputPopup = NSPopUpButton()
        micOutputPopup.setAccessibilityLabel("What I listen on")
        micOutputPopup.addItem(withTitle: "The main output")
        for d in outputs { micOutputPopup.addItem(withTitle: d.name) }
        if let uid = board.micOutputUID, let match = outputs.firstIndex(where: { $0.uid == uid }) {
            micOutputPopup.selectItem(at: match + 1)
        }
        micBox.addArrangedSubview(field("What I listen on", micOutputPopup))
        let micMonitorBox = check("Hear my own voice there (headphones only)", board.micMonitor)
        micMonitorBox.toolTip = "On headphones this is how you know you are live. On speakers "
            + "it is a feedback loop, which is why it is off to begin with."
        micBox.addArrangedSubview(micMonitorBox)
        // Whether you are in the show at all. It sat on Streaming as "Put the
        // microphone on the air", and it also decides both recordings and the
        // send, so somebody who only records or only sends never found it.
        // Here, beside hearing yourself, which is the other half of the same
        // question (Windows 4.0.1). Still the board's stream_mic and still
        // saved with a station: loading one sets it below.
        let micAirBox = check("Send my microphone to streams, recordings and other programs",
                              board.stream.sendMic)
        micAirBox.toolTip = "Separate from hearing yourself. With this on your voice goes "
            + "into the stream, both recordings and what is sent to other programs whenever "
            + "the microphone is open, whether or not you are monitoring. Off, you still hear "
            + "yourself and nobody else does. A saved station remembers it."
        micBox.addArrangedSubview(micAirBox)
        micBox.addArrangedSubview(note(
            "Nothing opens your microphone but pressing Command M. The device, the gain and "
            + "whether you want to hear yourself are remembered; whether it was on is not."))
        add(tabs, "Microphone", micBox)

        // ------------------------------------------------------------- voice --
        //
        // Every parameter is a row in a list, in plain words with real units,
        // read out as you change it. That is what makes a chain somebody
        // cannot see usable, and it is the same shape a plugin would get.
        let voiceBox = stack()
        let voiceOnBox = check("Process my voice", board.voiceOn)
        voiceBox.addArrangedSubview(voiceOnBox)
        let voiceList = VoiceParameterList(chain: mic.chain, speaker: speaker)
        voiceBox.addArrangedSubview(field("Voice settings", voiceList.view))
        voiceBox.addArrangedSubview(note(
            "Left and right arrows change the setting you are on, and hold Shift to move ten "
            + "at a time. A gate, a high pass filter, a three band equaliser, a compressor "
            + "and a ceiling, in that order."))
        add(tabs, "Voice", voiceBox)

        // ----------------------------------------------------- on air sound --
        let onAirPage = OnAirSoundPage(board: board, speaker: speaker)
        add(tabs, "On air sound", onAirPage.box)

        // --------------------------------------------------------- streaming --
        let streamBox = stack()
        let serverPopup = NSPopUpButton()
        serverPopup.setAccessibilityLabel("What kind of server")
        for key in C.streamServers {
            serverPopup.addItem(withTitle: C.streamServerLabels[key] ?? key)
        }
        serverPopup.selectItem(at: C.streamServers.firstIndex(of: board.stream.server) ?? 0)
        streamBox.addArrangedSubview(field("What kind of server", serverPopup))

        let hostField = text(board.stream.host, "Address")
        streamBox.addArrangedSubview(field("Address", hostField))
        let portField = text("\(board.stream.port)", "Port")
        streamBox.addArrangedSubview(field("Port", portField))
        let mountField = text(board.stream.mount, "Mount point")
        streamBox.addArrangedSubview(field("Mount point", mountField))
        let userField = text(board.stream.user, "User name")
        streamBox.addArrangedSubview(field("User name", userField))
        let passwordField = NSSecureTextField(string: board.stream.password)
        passwordField.setAccessibilityLabel("Password")
        streamBox.addArrangedSubview(field("Password", passwordField))

        let streamFormatPopup = NSPopUpButton()
        streamFormatPopup.setAccessibilityLabel("Send as")
        for key in C.streamFormatKeys {
            streamFormatPopup.addItem(withTitle: C.streamFormatLabels[key] ?? key)
        }
        streamFormatPopup.selectItem(
            at: C.streamFormatKeys.firstIndex(of: board.stream.format) ?? 0)
        streamBox.addArrangedSubview(field("Send as", streamFormatPopup))

        let bitratePopup = NSPopUpButton()
        bitratePopup.setAccessibilityLabel("Bit rate")
        for b in C.streamBitrates { bitratePopup.addItem(withTitle: "\(b) kbps") }
        bitratePopup.selectItem(at: C.streamBitrates.firstIndex(of: board.stream.bitrate) ?? 2)
        streamBox.addArrangedSubview(field("Bit rate", bitratePopup))
        streamBox.addArrangedSubview(note(
            "MP3 is what every server and every player takes, and it is the safe answer if "
            + "you are not sure what your mount wants. AAC is smaller at the same quality and "
            + "most mounts take it. Opus in Ogg sounds better again at half the bit rate and "
            + "is what Icecast recommends now; an Ogg mount wants it. WAV is uncompressed and "
            + "has no bit rate: it is for a relay or for feeding another encoder, not for an "
            + "audience, because anyone who joins part way through a WAV stream misses the "
            + "header and hears nothing.\n\n"
            + "macOS has no MP3 encoder of its own, so MP3 here is LAME, included with the "
            + "app as a separate library. Help, About says where it comes from."))

        let nameField = text(board.stream.name, "Station name")
        streamBox.addArrangedSubview(field("Station name", nameField))
        let genreField = text(board.stream.genre, "Genre")
        streamBox.addArrangedSubview(field("Genre", genreField))
        let statsField = text(board.stream.statsURL, "Where to ask who is listening")
        streamBox.addArrangedSubview(field("Where to ask who is listening", statsField))
        streamBox.addArrangedSubview(note(
            "Leave that empty and it asks the server you send to. Fill it in when the server "
            + "people listen on is a different one."))
        let publicBox = check("List this station publicly", board.stream.isPublic)
        streamBox.addArrangedSubview(publicBox)
        // Send my microphone moved to the Microphone page (Windows 4.0.1).
        // Said where the box used to be, for whoever comes looking for it.
        streamBox.addArrangedSubview(note(
            "Whether your microphone goes out is on the Microphone page"))
        let titlesBox = check("Send what is playing", board.stream.sendTitles)
        streamBox.addArrangedSubview(titlesBox)
        // How a track with an artist is written, wherever it is named: the
        // station's title, the card, the window and what is said as it starts.
        // Tyler asked for the choice, 20 September 2026. See TitleFormat.
        let titleFormatPopup = NSPopUpButton()
        for key in TitleFormat.all {
            titleFormatPopup.addItem(withTitle: TitleFormat.labels[key] ?? key)
        }
        titleFormatPopup.selectItem(at: TitleFormat.all.firstIndex(of: board.titleFormat) ?? 0)
        titleFormatPopup.setAccessibilityLabel("How a song is named")
        streamBox.addArrangedSubview(field("How a song is named", titleFormatPopup))
        streamBox.addArrangedSubview(note(
            "Used for what your station shows as playing, the card, the window's title "
            + "and what is said as a song starts. Whatever a song's file does not say is "
            + "left out, and a song with no title is named by its file."))

        // More than one station, because Tony runs two and retyping an address
        // and a password to move between them is the friction that stops you
        // bothering. Saving or forgetting one is a deliberate act and survives
        // Cancel, so the board is marked dirty on the spot.
        let stationPopup = NSPopUpButton()
        stationPopup.setAccessibilityLabel("Saved stations")
        let fillStations = { [board] in
            stationPopup.removeAllItems()
            let names = board.stationNames
            if names.isEmpty {
                stationPopup.addItem(withTitle: "No stations saved yet")
                stationPopup.item(at: 0)?.isEnabled = false
            } else {
                for (offset, name) in names.enumerated() {
                    stationPopup.addItem(withTitle: Board.stationLabel(name, at: offset))
                }
                if let at = names.firstIndex(of: board.stream.name) { stationPopup.selectItem(at: at) }
            }
        }
        fillStations()
        let stationControls = StationControls()
        let videoControls = VideoControls()
        // Filled in once the Video streaming page exists, so a station
        // picked here puts its video half in those boxes too. Otherwise OK
        // wrote the boxes as they were over what the station had just set.
        var refreshVideoForStation: () -> Void = {}
        var stationShown = stationPopup.indexOfSelectedItem
        stationControls.onPick = { [weak self, board] in
            let names = board.stationNames
            let at = stationPopup.indexOfSelectedItem
            guard let self, at >= 0, at < names.count else { return }
            let name = names[at]
            // A station loads into the board at once, so picking one on air
            // would swap the server and the destination under a live stream.
            if self.streamer.isOn || self.videoStreamer.isOn {
                if name != board.stream.name {
                    stationPopup.selectItem(at: stationShown)
                    self.speaker.announce(MainWindow.stationRefusal(
                        videoOn: self.videoStreamer.isOn, radioOn: self.streamer.isOn,
                        liveTo: board.liveTo))
                }
                return
            }
            let micWas = micAirBox.state == .on
            guard board.loadStation(name) else { return }
            stationPicked = true
            stationShown = at
            let micLoop = self.micSendLoops(turningOn: board.stream.sendMic)
            if !micLoop.isEmpty { board.stream.sendMic = false }
            serverPopup.selectItem(at: C.streamServers.firstIndex(of: board.stream.server) ?? 0)
            hostField.stringValue = board.stream.host
            portField.stringValue = "\(board.stream.port)"
            mountField.stringValue = board.stream.mount
            userField.stringValue = board.stream.user
            passwordField.stringValue = board.stream.password
            streamFormatPopup.selectItem(
                at: C.streamFormatKeys.firstIndex(of: board.stream.format) ?? 0)
            bitratePopup.selectItem(at: C.streamBitrates.firstIndex(of: board.stream.bitrate) ?? 2)
            nameField.stringValue = board.stream.name
            genreField.stringValue = board.stream.genre
            statsField.stringValue = board.stream.statsURL
            publicBox.state = board.stream.isPublic ? .on : .off
            micAirBox.state = board.stream.sendMic ? .on : .off
            titlesBox.state = board.stream.sendTitles ? .on : .off
            refreshVideoForStation()
            var said = "Loaded \(Board.stationLabel(name, at: at))."
            if !micLoop.isEmpty { said += " " + micLoop.joined(separator: " ") }
            if board.stream.sendMic != micWas {
                said += " " + MainWindow.stationMicWords(board.stream.sendMic) + "."
            }
            self.speaker.announce(said)
        }
        stationControls.onSave = { [weak self, board] in
            guard let self else { return }
            let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                self.speaker.announce("Give the station a name first, in Station name.")
                nameField.window?.makeFirstResponder(nameField)
                return
            }
            board.stream.server = C.streamServers[max(0, serverPopup.indexOfSelectedItem)]
            board.stream.host = hostField.stringValue.trimmingCharacters(in: .whitespaces)
            board.stream.port = Int(portField.stringValue) ?? 8000
            board.stream.mount = mountField.stringValue.trimmingCharacters(in: .whitespaces)
            board.stream.user = userField.stringValue.trimmingCharacters(in: .whitespaces)
            board.stream.password = passwordField.stringValue
            board.stream.format = C.streamFormatKeys[
                max(0, min(C.streamFormatKeys.count - 1,
                           streamFormatPopup.indexOfSelectedItem))]
            board.stream.bitrate = C.streamBitrates[max(0, bitratePopup.indexOfSelectedItem)]
            board.stream.name = name
            board.stream.genre = genreField.stringValue
            board.stream.statsURL = statsField.stringValue.trimmingCharacters(in: .whitespaces)
            board.stream.isPublic = publicBox.state == .on
            board.stream.sendMic = micAirBox.state == .on
            board.stream.sendTitles = titlesBox.state == .on
            board.saveStation(name)
            fillStations()
            self.speaker.announce("Saved \(name).")
        }
        stationControls.onForget = { [weak self, board] in
            let names = board.stationNames
            let at = stationPopup.indexOfSelectedItem
            guard let self, at >= 0, at < names.count else { return }
            let name = names[at]
            guard board.forgetStation(name) else {
                self.speaker.announce("There is nothing saved by that name.")
                return
            }
            fillStations()
            self.speaker.announce("Forgot \(Board.stationLabel(name, at: at)).")
        }
        stationControls.onTest = { [weak self] in
            guard let self else { return }
            var trial = StreamSettings()
            trial.server = C.streamServers[max(0, serverPopup.indexOfSelectedItem)]
            trial.host = hostField.stringValue.trimmingCharacters(in: .whitespaces)
            trial.port = Int(portField.stringValue) ?? 8000
            trial.mount = mountField.stringValue.trimmingCharacters(in: .whitespaces)
            trial.user = userField.stringValue.trimmingCharacters(in: .whitespaces)
            trial.password = passwordField.stringValue
            trial.bitrate = C.streamBitrates[max(0, bitratePopup.indexOfSelectedItem)]
            trial.name = nameField.stringValue
            trial.genre = genreField.stringValue
            trial.isPublic = publicBox.state == .on
            self.speaker.announce("Testing \(trial.host.isEmpty ? "the connection" : trial.host)")
            DispatchQueue.global(qos: .userInitiated).async {
                let verdict = Streamer.testConnection(trial)
                DispatchQueue.main.async {
                    self.speaker.announce(verdict)
                    self.say("Test the connection", verdict)
                }
            }
        }
        stationPopup.target = stationControls
        stationPopup.action = #selector(StationControls.pick)
        streamBox.addArrangedSubview(field("Saved stations", stationPopup))
        streamBox.addArrangedSubview(note(
            "Pick one to load its settings into the boxes above. Save this station remembers "
            + "whatever is in the boxes under the station name, and the On air menu, Station, "
            + "switches between them without coming in here."))
        let saveStation = NSButton(title: "Save this station", target: stationControls,
                                   action: #selector(StationControls.save))
        saveStation.bezelStyle = .rounded
        let forgetStation = NSButton(title: "Forget this station", target: stationControls,
                                     action: #selector(StationControls.forget))
        forgetStation.bezelStyle = .rounded
        let testButton = NSButton(title: "Test the connection", target: stationControls,
                                  action: #selector(StationControls.test))
        testButton.bezelStyle = .rounded
        testButton.toolTip = "Connects with the settings above, says what the server answered, "
                           + "and disconnects. It sends no audio."
        // **The way back on.** Go live has a box that turns the asking off for
        // good, and a "do not ask again" with no way back is a one way door.
        // Both go live keys ask, so both are named. Windows' "before Ctrl+B
        // goes live" was made incomplete by its own key split.
        let askBox = check(VideoPrefs.askLabel, board.askBeforeLive)
        askBox.toolTip = VideoPrefs.askHelp
        streamBox.addArrangedSubview(askBox)

        let stationRow = NSStackView(views: [saveStation, forgetStation, testButton])
        stationRow.orientation = .horizontal
        stationRow.spacing = 8
        streamBox.addArrangedSubview(stationRow)
        add(tabs, "Streaming", streamBox)

        // ---------------------------------------------------- video streaming --
        //
        // The video half. NOTHING IS HIDDEN, only made unavailable, and the
        // reason is always in a line a Tab user will pass: a control that
        // appears and disappears as you move moves everything under it, and a
        // disabled control leaves the Tab loop, so a reason in a tooltip is a
        // reason nobody meets.
        let videoBox = stack()
        let platformPopup = NSPopUpButton()
        platformPopup.addItems(withTitles: C.videoServerOrder.map {
            StreamServers.serverLabel($0) })
        platformPopup.selectItem(at: C.videoServerOrder.firstIndex(of: board.videoServer) ?? 0)
        platformPopup.setAccessibilityLabel("Platform")
        videoBox.addArrangedSubview(field("Platform", platformPopup))

        let videoHostField = text(board.videoHost, "Address")
        videoBox.addArrangedSubview(field("Address", videoHostField))
        videoBox.addArrangedSubview(note(
            "YouTube and Facebook each have one address and it is filled in for you. "
            + "Restream hands out its own along with the key, so paste theirs over "
            + "this one if it differs."))

        // The CHANNEL's name (W382-03). The radio station's name is on the
        // Streaming page and this is not it: the go live summary used to say
        // "Blindside Radio, on YouTube Live", which names an Icecast station as
        // though it were a YouTube channel. Optional, because a platform with
        // one address speaks for itself.
        let channelField = text(board.videoName, "Channel name")
        channelField.setAccessibilityHelp(VideoPrefs.channelHelp)
        videoBox.addArrangedSubview(field("Channel name", channelField))
        videoBox.addArrangedSubview(note(VideoPrefs.channelHelp))

        // The key is NOT in the board file. Anybody holding a YouTube key can
        // broadcast to that channel, and a board is plain JSON that people
        // send each other.
        //
        // **The box shows the key that is really in force**, the keychain's
        // OR the board file's, in the same order the streamer reads them
        // (W384-20). And what was in it when the window opened is kept, so OK
        // can tell an untouched box from an edited one: a keychain that could
        // not be read at open, locked or asking after a re-signing, gave an
        // empty box, and OK then deleted a working key.
        var keyAtOpen = VideoPrefs.cleanKey(board.videoKeyInForce())
        let keyField = NSSecureTextField(string: keyAtOpen)
        keyField.setAccessibilityLabel("Stream key")
        videoBox.addArrangedSubview(field("Stream key", keyField))
        videoBox.addArrangedSubview(note(
            "Kept in your keychain rather than in the board file, because a board "
            + "is a plain file people send each other and anybody holding this key "
            + "can broadcast to your channel."))

        let getKeyButton = NSButton(title: "Get my stream key", target: videoControls,
                                    action: #selector(VideoControls.getKey))
        getKeyButton.bezelStyle = .rounded
        // Check my stream key (W384-10). It asks the platform and sends no
        // sound and no picture. **Never disabled while it works**: it is the
        // button with the focus, and disabling a focused button moves the
        // focus, silently, to the next control. A flag and a spoken line.
        let checkKeyButton = NSButton(title: "Check my stream key", target: videoControls,
                                      action: #selector(VideoControls.checkKey))
        checkKeyButton.bezelStyle = .rounded
        checkKeyButton.toolTip = StreamKeyCheck.buttonHelp
        checkKeyButton.setAccessibilityHelp(StreamKeyCheck.buttonHelp)
        let helpButton = NSButton(title: "How do I set this up?", target: videoControls,
                                  action: #selector(VideoControls.help))
        helpButton.bezelStyle = .rounded
        let videoRow = NSStackView(views: [getKeyButton, checkKeyButton, helpButton])
        videoRow.orientation = .horizontal
        videoRow.spacing = 8
        videoBox.addArrangedSubview(videoRow)
        // The reassurance goes HERE and not only on the button, because a
        // box is read out with its label the moment somebody tabs to it.
        let (checkScroll, checkText) = readOnlyText(
            StreamKeyCheck.nothingTriedYet, label: "What happened", width: 460, height: 70)
        checkScroll.heightAnchor.constraint(equalToConstant: 70).isActive = true
        videoBox.addArrangedSubview(field("What happened", checkScroll))
        let keyChecking = WorkFlag()

        let showPopup = NSPopUpButton()
        showPopup.addItems(withTitles: C.pictureSources.map { C.pictureLabels[$0] ?? $0 })
        showPopup.selectItem(at: C.pictureSources.firstIndex(of: board.picture) ?? 0)
        showPopup.setAccessibilityLabel("Show")
        videoBox.addArrangedSubview(field("Show", showPopup))
        videoBox.addArrangedSubview(note(
            "Something has to be on the screen: YouTube will not take sound on its "
            + "own. A card with your station name costs almost nothing to send."))

        let cameraPopup = NSPopUpButton()
        let cameras = Cameras.all()
        // A saved camera that is not plugged in today is offered as itself,
        // "(not connected)", and chosen, so OK keeps it rather than quietly
        // swapping in whichever camera happens to be first (W384-30).
        let cameraChoice = VideoPrefs.cameraChoices(cameras: cameras, saved: board.camera)
        cameraPopup.addItems(withTitles: cameraChoice.titles)
        cameraPopup.selectItem(at: cameraChoice.selected)
        cameraPopup.setAccessibilityLabel("Camera")
        videoBox.addArrangedSubview(field("Camera", cameraPopup))
        // Windows' button, before a show: not "does the camera work" but "am
        // I in it". Command+Shift+F asks the same of a camera already open.
        let lookButton = NSButton(title: "Look through the camera now", target: videoControls,
                                  action: #selector(VideoControls.lookThrough))
        lookButton.bezelStyle = .rounded
        lookButton.toolTip = "Opens the camera, says what it can see, and closes it again. "
            + "Nothing is broadcast."
        lookButton.setAccessibilityHelp(lookButton.toolTip)
        videoBox.addArrangedSubview(lookButton)

        let pictureField = text(board.pictureFile, "My own picture")
        let browseButton = NSButton(title: "Browse...", target: videoControls,
                                    action: #selector(VideoControls.browse))
        browseButton.bezelStyle = .rounded
        let pictureRow = NSStackView(views: [pictureField, browseButton])
        pictureRow.orientation = .horizontal
        pictureRow.spacing = 8
        videoBox.addArrangedSubview(field("My own picture", pictureRow))

        let sizePopup = NSPopUpButton()
        let sizes = [(1280, 720), (1920, 1080), (854, 480), (640, 360)]
        sizePopup.addItems(withTitles: sizes.map {
            Cameras.describeSize($0.0, $0.1) })
        sizePopup.selectItem(at: sizes.firstIndex(where: {
            $0.0 == board.videoWidth && $0.1 == board.videoHeight }) ?? 0)
        sizePopup.setAccessibilityLabel("Picture size")
        videoBox.addArrangedSubview(field("Picture size", sizePopup))

        let videoRatePopup = NSPopUpButton()
        videoRatePopup.addItems(withTitles: C.rtmpVideoBitrates.map { "\($0) kbps" })
        videoRatePopup.selectItem(at: C.rtmpVideoBitrates.firstIndex(
            of: board.videoBitrate) ?? 3)
        videoRatePopup.setAccessibilityLabel("Picture quality")
        videoBox.addArrangedSubview(field("Picture quality", videoRatePopup))

        let framingPopup = NSPopUpButton()
        framingPopup.addItems(withTitles: C.framingLevels.map {
            C.framingLevelLabels[$0] ?? $0 })
        framingPopup.selectItem(at: C.framingLevels.firstIndex(
            of: board.framingLevel) ?? 1)
        framingPopup.setAccessibilityLabel("Tell me what the camera can see")
        videoBox.addArrangedSubview(field("Tell me what the camera can see", framingPopup))
        videoBox.addArrangedSubview(note(
            "Command Shift F says what the camera can see whenever you ask, whatever "
            + "this is set to."))

        // The box a user already knows, kept, and made TRUE. Windows still
        // reads "Go live here when I press Ctrl+B", which its own key split
        // made false: Command B goes live here whatever this box says.
        let liveHereBox = check(VideoPrefs.locationLabel, board.liveTo == C.liveToVideo)
        videoBox.addArrangedSubview(liveHereBox)
        videoBox.addArrangedSubview(note(VideoPrefs.locationNote))

        // **What happens when you connect**, which is the most important thing
        // on this page and the one a presenter cannot find out any other way.
        // A focusable read only block rather than a label, because a label
        // that changes says nothing to a screen reader.
        let (whatScroll, whatText) = readOnlyText(
            GoingLive.note(board.videoServer),
            label: "What happens when you go live", width: 460, height: 70)
        videoBox.addArrangedSubview(whatScroll)
        add(tabs, "Video streaming", videoBox)
        refreshVideoForStation = { [board] in
            platformPopup.selectItem(at: C.videoServerOrder.firstIndex(of: board.videoServer) ?? 0)
            videoHostField.stringValue = board.videoHost
            videoHostField.isEditable = !C.rtmpFixedAddress.contains(board.videoServer)
            channelField.stringValue = board.videoName
            // The key in force for the station's platform, and what OK
            // compares against, so an untouched box is left alone.
            keyAtOpen = VideoPrefs.cleanKey(board.videoKeyInForce())
            keyField.stringValue = keyAtOpen
            showPopup.selectItem(at: C.pictureSources.firstIndex(of: board.picture) ?? 0)
            let choice = VideoPrefs.cameraChoices(cameras: cameras, saved: board.camera)
            cameraPopup.removeAllItems()
            cameraPopup.addItems(withTitles: choice.titles)
            cameraPopup.selectItem(at: choice.selected)
            pictureField.stringValue = board.pictureFile
            sizePopup.selectItem(at: sizes.firstIndex(where: {
                $0.0 == board.videoWidth && $0.1 == board.videoHeight }) ?? 0)
            videoRatePopup.selectItem(at: C.rtmpVideoBitrates.firstIndex(
                of: board.videoBitrate) ?? 3)
            liveHereBox.state = board.liveTo == C.liveToVideo ? .on : .off
            whatText.string = GoingLive.note(board.videoServer)
            whatText.setSelectedRange(NSRange(location: 0, length: 0))
        }

        // --------------------------------------------------------- AI provider --
        let aiBox = stack()
        let providerPopup = NSPopUpButton()
        providerPopup.addItems(withTitles: ShotCheck.providers.map {
            ShotCheck.providerNames[$0] ?? $0 })
        providerPopup.selectItem(at: ShotCheck.providers.firstIndex(
            of: board.visionProvider) ?? 0)
        providerPopup.setAccessibilityLabel("Who is asked")
        aiBox.addArrangedSubview(field("Who is asked", providerPopup))

        let visionKeyField = NSSecureTextField(string: Secrets.fetch(
            station: board.visionProvider, prefix: Secrets.visionPrefix))
        visionKeyField.setAccessibilityLabel("Key")
        aiBox.addArrangedSubview(field("Key", visionKeyField))
        aiBox.addArrangedSubview(note(
            "Kept in your keychain, on your own account with that service, and it is "
            + "billed to you. Nothing is ever sent without you asking for it."))

        // A list you can arrow through rather than an empty box, because model
        // names change faster than this app ships.
        let modelBox = NSComboBox()
        modelBox.addItems(withObjectValues: ShotCheck.knownModels[board.visionProvider] ?? [])
        modelBox.stringValue = board.visionModel.isEmpty
            ? (ShotCheck.defaultModels[board.visionProvider] ?? "") : board.visionModel
        modelBox.setAccessibilityLabel("Model")
        let listButton = NSButton(title: "Get the list", target: videoControls,
                                  action: #selector(VideoControls.listModels))
        listButton.bezelStyle = .rounded
        let modelRow = NSStackView(views: [modelBox, listButton])
        modelRow.orientation = .horizontal
        modelRow.spacing = 8
        aiBox.addArrangedSubview(field("Model", modelRow))
        aiBox.addArrangedSubview(note(
            "Get the list asks your service what it can really see, because model "
            + "names change faster than this app ships."))
        aiBox.addArrangedSubview(note(
            "Option Shift D checks your shot. It is never needed to go live, going "
            + "live never waits for it, and a picture of your screen is never sent "
            + "without asking you first, every single time."))
        add(tabs, "AI Provider", aiBox)

        videoControls.onGetKey = { [weak self] in
            let which = C.videoServerOrder[max(0, platformPopup.indexOfSelectedItem)]
            guard let page = C.rtmpKeyPage[which], let url = URL(string: page) else {
                self?.speaker.announce("There is no page to open for that server. "
                                     + "Ask whoever runs it.")
                return
            }
            NSWorkspace.shared.open(url)
            self?.speaker.announce("Opened the page where your key is.")
        }
        videoControls.onCheckKey = { [weak self] in
            guard let self else { return }
            let which = C.videoServerOrder[
                max(0, min(C.videoServerOrder.count - 1, platformPopup.indexOfSelectedItem))]
            func say(_ text: String) {
                checkText.string = text
                checkText.setSelectedRange(NSRange(location: 0, length: 0))
                self.speaker.announceAnswer(text)
            }
            switch VideoPrefs.checkPress(running: keyChecking.running, server: which,
                                         host: videoHostField.stringValue,
                                         key: keyField.stringValue) {
            case .refuse(let said, let focusKey):
                say(said)
                if focusKey { keyField.window?.makeFirstResponder(keyField) }
                return
            case .stillChecking:
                say(StreamKeyCheck.stillChecking)
                return
            case .ask(let question):
                let alert = NSAlert()
                alert.messageText = StreamKeyCheck.questionTitle
                alert.informativeText = question
                alert.addButton(withTitle: "Check the key")
                let no = alert.addButton(withTitle: "Do not check")
                no.keyEquivalent = "\u{1b}"
                guard alert.runModal() == .alertFirstButtonReturn else {
                    say(StreamKeyCheck.declined)
                    return
                }
            case .start:
                break
            }
            guard keyChecking.begin() else {
                say(StreamKeyCheck.stillChecking)
                return
            }
            // The UNSAVED boxes: the popup, the address and the key as they
            // stand, every space and newline out of the key (M11), because
            // checking the key saved last week is not what anybody pressed
            // the button for.
            let key = VideoPrefs.cleanKey(keyField.stringValue)
            say(StreamKeyCheck.checkingWith(server: which))
            StreamKeyCheck.check(host: videoHostField.stringValue, key: key,
                                 server: which) { result in
                keyChecking.end()
                say(StreamKeyCheck.verdict(result, server: which, key: key))
            }
        }
        videoControls.onLook = { [weak self, board] in
            guard let self else { return }
            let show = C.pictureSources[max(0, min(C.pictureSources.count - 1,
                                                   showPopup.indexOfSelectedItem))]
            let camera = VideoPrefs.cameraAfterOK(cameras: cameras, saved: board.camera,
                                                  selected: cameraPopup.indexOfSelectedItem)
            self.lookThroughCamera(show: show, camera: camera) { said in
                checkText.string = said
                checkText.setSelectedRange(NSRange(location: 0, length: 0))
                self.speaker.announceAnswer(said)
            }
        }
        videoControls.onHelp = { [weak self] in
            guard let self else { return }
            StreamHelpPanel(speaker: self.speaker).run(over: self.window)
        }
        videoControls.onBrowse = { [weak self] in
            let open = NSOpenPanel()
            open.allowedContentTypes = [.image]
            open.message = "Which picture? It is fitted inside the frame without "
                         + "being stretched out of shape."
            let already = pictureField.stringValue
            if !already.isEmpty {
                open.directoryURL = URL(fileURLWithPath: already).deletingLastPathComponent()
            }
            guard open.runModal() == .OK, let url = open.url else { return }
            pictureField.stringValue = url.path
            self?.speaker.announceState("Picture set to \(url.lastPathComponent)")
        }
        videoControls.onListModels = { [weak self] in
            guard let self else { return }
            let which = ShotCheck.providers[max(0, providerPopup.indexOfSelectedItem)]
            let key = visionKeyField.stringValue.isEmpty
                ? Secrets.fetch(station: which, prefix: Secrets.visionPrefix)
                : visionKeyField.stringValue
            if key.isEmpty {
                self.speaker.announce("Put a key in first, then ask for the list.")
                return
            }
            self.speaker.announce("Asking what it can see.")
            DispatchQueue.global(qos: .userInitiated).async {
                let got = ShotCheck.listModels(provider: which, key: key)
                DispatchQueue.main.async {
                    guard got.ok else { self.speaker.announceAnswer(got.text); return }
                    let chosen = modelBox.stringValue
                    modelBox.removeAllItems()
                    modelBox.addItems(withObjectValues: got.models)
                    modelBox.stringValue = chosen
                    self.speaker.announceAnswer("\(got.models.count) models. "
                                              + "Arrow through the Model box to pick one.")
                }
            }
        }
        // **Changing the provider has to change the model list**, or the box
        // keeps the name that was in it: Tony's board came out of 3.5.2 with
        // Gemini chosen and "claude-sonnet-5" in the model box, which is a
        // 404 with a confusing message.
        videoControls.onProviderChanged = { [weak self] in
            let which = ShotCheck.providers[
                max(0, min(ShotCheck.providers.count - 1, providerPopup.indexOfSelectedItem))]
            modelBox.removeAllItems()
            modelBox.addItems(withObjectValues: ShotCheck.knownModels[which] ?? [])
            modelBox.stringValue = ShotCheck.defaultModels[which] ?? ""
            visionKeyField.stringValue = Secrets.fetch(station: which,
                                                       prefix: Secrets.visionPrefix)
            self?.speaker.announceState(
                "\(ShotCheck.providerNames[which] ?? which). Model "
                + "\(modelBox.stringValue). "
                + (visionKeyField.stringValue.isEmpty
                   ? "No key for it yet." : "Its key is already in."))
        }
        providerPopup.target = videoControls
        providerPopup.action = #selector(VideoControls.providerChanged)

        // **And changing the platform has to change the address**, which for
        // YouTube and Facebook is not the user's to type, and the line saying
        // what that platform does the moment you connect.
        videoControls.onPlatformChanged = { [weak self, board] in
            let which = C.videoServerOrder[
                max(0, min(C.videoServerOrder.count - 1, platformPopup.indexOfSelectedItem))]
            if C.rtmpFixedAddress.contains(which) {
                videoHostField.stringValue = C.rtmpIngest[which] ?? ""
                videoHostField.isEditable = false
            } else {
                if videoHostField.stringValue.isEmpty
                    || C.rtmpIngest.values.contains(videoHostField.stringValue) {
                    videoHostField.stringValue = C.rtmpIngest[which] ?? ""
                }
                videoHostField.isEditable = true
            }
            // Each platform keeps its own key, so moving between them brings
            // the right one back rather than showing the last one typed.
            // The board's own key only for the platform it was saved for, so
            // one platform's key never appears in another's box (audit 1,
            // finding 5).
            keyAtOpen = VideoPrefs.cleanKey(board.videoKeyInForce(
                server: which, host: videoHostField.stringValue))
            keyField.stringValue = keyAtOpen
            whatText.string = GoingLive.note(which)
            whatText.setSelectedRange(NSRange(location: 0, length: 0))
            self?.speaker.announceState("\(StreamServers.serverLabel(which)). "
                + GoingLive.note(which))
        }
        platformPopup.target = videoControls
        platformPopup.action = #selector(VideoControls.platformChanged)
        // Set the address up for whatever is chosen right now.
        videoControls.onPlatformChanged?()
        whatText.isEditable = false

        // --------------------------------------------------------- recording --
        let recordBox = stack()
        let formatPopup = NSPopUpButton()
        formatPopup.setAccessibilityLabel("Record as")
        for key in C.recordFormatKeys {
            formatPopup.addItem(withTitle: C.recordFormatLabels[key] ?? key)
        }
        formatPopup.selectItem(at: C.recordFormatKeys.firstIndex(of: board.recordFormat) ?? 0)
        recordBox.addArrangedSubview(field("Record as", formatPopup))
        let recordBitrate = NSPopUpButton()
        recordBitrate.setAccessibilityLabel("Bit rate, for AAC")
        for b in C.streamBitrates { recordBitrate.addItem(withTitle: "\(b) kbps") }
        recordBitrate.selectItem(at: C.streamBitrates.firstIndex(of: board.recordBitrate) ?? 4)
        recordBox.addArrangedSubview(field("Bit rate, for AAC", recordBitrate))
        let folderField = text(board.recordFolder ?? Recorder.defaultFolder(),
                               "Where recordings go")
        // What the box held at open, so OK can tell a folder chosen here from
        // the board's own, which may be another computer's (Windows 4.0.0).
        let folderAtOpen = folderField.stringValue
        // Ali Moosa, 17 October 2026: "there is a path to enter a location,
        // but there isn't a browse button, where a location can be selected
        // in Finder." The same button the picture has, choosing a folder.
        let folderBrowse = NSButton(title: "Browse...", target: videoControls,
                                    action: #selector(VideoControls.browseRecordings))
        folderBrowse.bezelStyle = .rounded
        folderBrowse.setAccessibilityLabel("Choose where recordings go")
        let folderRow = NSStackView(views: [folderField, folderBrowse])
        folderRow.orientation = .horizontal
        folderRow.spacing = 8
        recordBox.addArrangedSubview(field("Where recordings go", folderRow))
        videoControls.onBrowseRecordings = { [weak self] in
            let open = NSOpenPanel()
            open.canChooseFiles = false
            open.canChooseDirectories = true
            open.canCreateDirectories = true
            open.prompt = "Record here"
            open.message = "Which folder should recordings go in?"
            let already = folderField.stringValue.trimmingCharacters(in: .whitespaces)
            // Never opened on the board's own folder when this computer does
            // not use it: listing it reaches whoever's server it names.
            if !already.isEmpty && (folderField.stringValue != folderAtOpen
                                    || RecordFolders.usable(already) != nil) {
                open.directoryURL = URL(fileURLWithPath: already)
            }
            let answer = open.runModal()
            Speaker.interfaceClosed()
            guard answer == .OK, let url = open.url else { return }
            folderField.stringValue = url.path
            // The folder's own name, never the path, which VoiceOver reads as
            // one long run of slashes. Saved with OK, like everything here.
            self?.speaker.announceState("Recordings will go in \(url.lastPathComponent)")
        }
        recordBox.addArrangedSubview(note(VideoPrefs.recordingNote))
        add(tabs, "Recording", recordBox)

        // ---------------------------------------------------------- keyboard --
        let keyBox = stack()
        let schemePopup = NSPopUpButton()
        schemePopup.setAccessibilityLabel("Which keys fire banks 2 and 3")
        schemePopup.addItem(withTitle: "Command, the Mac translation (recommended)")
        schemePopup.addItem(withTitle: "Control and Option, exactly as Windows")
        schemePopup.selectItem(at: KeyMap.scheme == .command ? 0 : 1)
        keyBox.addArrangedSubview(field("Which keys fire banks 2 and 3", schemePopup))
        keyBox.addArrangedSubview(note(
            "The Windows copy uses Control for the drops and Option plus Control for the "
            + "beds. On a Mac, Control plus Option is VoiceOver's own modifier: VoiceOver "
            + "takes those combinations for its hot spots before this app sees them, so the "
            + "beds bank would not work. Control plus a digit is also how macOS switches "
            + "desktops. Choose the Windows keys only if you have moved VoiceOver's modifier "
            + "to Caps Lock and turned the desktop shortcuts off. Help, Check the keyboard, "
            + "will tell you what actually arrives."))
        let hotkeyBox = check("Global hotkeys on", board.globalHotkeysOn)
        keyBox.addArrangedSubview(hotkeyBox)
        keyBox.addArrangedSubview(note(
            "A global hotkey fires a sound while another program has focus, and always needs "
            + "a modifier: a bare key would be taken away from everything else on the Mac."))
        add(tabs, "Keyboard", keyBox)

        // ------------------------------------------------------------ speech --
        let speechBox = stack()
        let speechPopup = NSPopUpButton()
        speechPopup.setAccessibilityLabel("Spoken feedback from the app")
        for label in C.speechLabels { speechPopup.addItem(withTitle: label) }
        speechPopup.selectItem(at: C.speechLevels.firstIndex(of: board.speechLevel) ?? 0)
        speechBox.addArrangedSubview(field("Spoken feedback from the app", speechPopup))
        let playbackBox = check("Say the name when a sound starts or stops",
                                board.announcePlayback)
        speechBox.addArrangedSubview(playbackBox)
        speechBox.addArrangedSubview(note(
            "The line at the bottom of the window shows everything at every level, so nothing "
            + "this app has to say is ever only spoken."))
        add(tabs, "Speech", speechBox)

        tabs.select(wanted ?? "Output")
        alert.accessoryView = tabs.view
        alert.window.initialFirstResponder = focusSendMic ? micAirBox : tabs.list

        // The Voice tab changes the live chain as you move, so Cancel has to
        // put it back.
        let voiceBefore = mic.chain.settings
        guard ModalAudit.run(alert) == .alertFirstButtonReturn else {
            mic.chain.settings = voiceBefore
            // A station picked here loaded into the board at once; Cancel
            // puts back everything it changed, the microphone switch too.
            if stationPicked {
                stationAtOpen.restore(to: board)
                mic.onAir = board.stream.sendMic
            }
            speaker.announceHelp("Nothing changed")
            // A station saved or forgotten on the Streaming tab is a deliberate
            // act and survives Cancel, so the board still has to reach the disk.
            if board.dirty { touch() }
            updateAirMenu()
            return
        }

        // ------------------------------------------------------------ applying --
        var deviceChanged = false
        let chosen = devicePopup.indexOfSelectedItem
        let newUID = chosen == 0 ? nil : outputs[chosen - 1].uid
        if newUID != board.deviceUID {
            board.deviceUID = newUID
            board.deviceName = chosen == 0 ? nil : outputs[chosen - 1].name
            deviceChanged = true
        }
        for (bank, popup) in bankPopups {
            let i = popup.indexOfSelectedItem
            let uid = i == 0 ? nil : outputs[i - 1].uid
            if uid != board.bankDevices[bank] {
                if let uid { board.bankDevices[bank] = uid }
                else { board.bankDevices.removeValue(forKey: bank) }
                deviceChanged = true
            }
        }

        board.askBeforeLive = askBox.state == .on

        // ------------------------------------------------------------- video --
        // Whose the board key is, pinned BEFORE the platform can change, so a
        // key kept on the board stays the one platform's it was typed for.
        board.videoKeyFor = board.videoKeyOwner
        board.videoServer = C.videoServerOrder[max(0, platformPopup.indexOfSelectedItem)]
        let typedHost = videoHostField.stringValue.trimmingCharacters(in: .whitespaces)
        // YouTube and Facebook have one address each and it is not the user's
        // to get wrong.
        board.videoHost = C.rtmpFixedAddress.contains(board.videoServer)
            ? (C.rtmpIngest[board.videoServer] ?? typedHost)
            : (typedHost.isEmpty ? (C.rtmpIngest[board.videoServer] ?? "") : typedHost)
        board.picture = C.pictureSources[max(0, showPopup.indexOfSelectedItem)]
        board.camera = VideoPrefs.cameraAfterOK(cameras: cameras, saved: board.camera,
                                                selected: cameraPopup.indexOfSelectedItem)
        board.pictureFile = pictureField.stringValue.trimmingCharacters(in: .whitespaces)
        let size = sizes[max(0, min(sizes.count - 1, sizePopup.indexOfSelectedItem))]
        board.videoWidth = size.0
        board.videoHeight = size.1
        board.videoBitrate = C.rtmpVideoBitrates[
            max(0, min(C.rtmpVideoBitrates.count - 1, videoRatePopup.indexOfSelectedItem))]
        board.framingLevel = C.framingLevels[
            max(0, min(C.framingLevels.count - 1, framingPopup.indexOfSelectedItem))]
        // Not while on air: moving Streaming location under a live stream
        // is refused, as the menu refuses it (Windows).
        let wantedLiveTo = liveHereBox.state == .on ? C.liveToVideo : C.liveToAudio
        var liveToRefused = ""
        if wantedLiveTo != board.liveTo && (streamer.isOn || videoStreamer.isOn) {
            liveToRefused = OnAir.comeOffFirst(videoOn: videoStreamer.isOn, radioOn: streamer.isOn)
        } else {
            board.liveTo = wantedLiveTo
        }
        board.videoName = channelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // The key goes to the keychain, never to the board file.
        // Filed by platform. NOT by the station name, which is the radio
        // station's and can be cleared: when it was, the key was still in the
        // keychain and nothing could find it, so it had to be fetched from the
        // platform again every single time.
        let station = Secrets.videoStation(server: board.videoServer, host: board.videoHost)
        // Every space and newline out, not only the ends: a key pasted from a
        // web page often carries one, and it is one of the commonest reasons
        // a key that LOOKS right is refused (M11, Windows' rule).
        let typedKey = VideoPrefs.cleanKey(keyField.stringValue)
        var keyWarning = ""
        switch VideoPrefs.videoKeyAction(typed: typedKey, atOpen: keyAtOpen) {
        case .leave:
            break
        case .forget:
            board.videoKey = ""
            board.videoKeyFor = ""
            Secrets.forget(station: station)
        case .store:
            // Kept for the server it was typed beside, and handed to no other
            // (Windows 4.0.0): the platform's own ingest for YouTube and
            // Facebook, the address in the box for anything else.
            if Secrets.store(station: station, key: typedKey, host: board.videoAddress()) {
                board.videoKey = ""
                board.videoKeyFor = ""
            } else {
                // W384-23. The keychain would not keep it, so it goes where it
                // always used to, and that is SAID: a broadcast credential in
                // a file people send each other is not something to do quietly.
                board.videoKey = typedKey
                board.videoKeyFor = station
                keyWarning = VideoPrefs.keyNotKept
            }
        }
        board.visionProvider = ShotCheck.providers[
            max(0, min(ShotCheck.providers.count - 1, providerPopup.indexOfSelectedItem))]
        board.visionModel = String(modelBox.stringValue
            .trimmingCharacters(in: .whitespaces).prefix(80))
        let typedVisionKey = visionKeyField.stringValue.trimmingCharacters(in: .whitespaces)
        if typedVisionKey != Secrets.fetch(station: board.visionProvider,
                                           prefix: Secrets.visionPrefix) {
            // Said when the keychain would not keep it (Windows 4.0.0): it was
            // dropped without a word, and the next shot check had no key.
            if !Secrets.store(station: board.visionProvider, key: typedVisionKey,
                              prefix: Secrets.visionPrefix) && !typedVisionKey.isEmpty {
                keyWarning += (keyWarning.isEmpty ? "" : ". ") + MainWindow.visionKeyNotKept
            }
        }

        board.duckDB = Float(duckSlider.doubleValue.rounded())
        talkDuckRows.apply(to: board)
        let matchingTurnedOn = onAirPage.apply(to: board)
        board.bedFadeIn = Board.fade(Double(fadeIn.stringValue), fallback: board.bedFadeIn)
        board.bedFadeOut = Board.fade(Double(fadeOut.stringValue), fallback: board.bedFadeOut)
        board.stopPresses = stopPopup.indexOfSelectedItem + C.minStopPresses
        board.stopFade = fadeStopBox.state == .on

        if let value = Double(crossfade.stringValue) {
            board.playlist.crossfade = min(C.maxCrossfade, max(0, value))
        }
        board.warnBeforeEnd = warnBox.state == .on
        if let value = Double(warnSeconds.stringValue) {
            board.warnSeconds = min(C.maxWarnSeconds, max(C.minWarnSeconds, value))
        }
        board.cueSound = C.cueSounds[max(0, cuePopup.indexOfSelectedItem)].key
        board.cueLevelDB = Float(cueLevel.doubleValue.rounded())
        board.playlistMonitorOnly = monitorOnlyBox.state == .on
        player.warnBeforeEnd = board.warnBeforeEnd
        player.warnSeconds = board.warnSeconds
        for m in group.mixers.values { m.playlistMonitorOnly = board.playlistMonitorOnly }

        let micIndex = micPopup.indexOfSelectedItem
        board.micDeviceUID = micIndex == 0 ? nil : inputs[micIndex - 1].uid
        board.micDeviceName = micIndex == 0 ? nil : inputs[micIndex - 1].name
        board.micChannel = MicChannel.allCases[max(0, micChannelPopup.indexOfSelectedItem)]
        board.micGainDB = Float(micGain.doubleValue.rounded())
        board.micMonitor = micMonitorBox.state == .on
        let micOut = micOutputPopup.indexOfSelectedItem
        let newMonitorUID = micOut == 0 ? nil : outputs[micOut - 1].uid
        if newMonitorUID != board.micOutputUID {
            board.micOutputUID = newMonitorUID
            // The card you listen on is a real output now, so changing it
            // rebuilds the group exactly as changing the main output does.
            // Until 3.7.1 this setting was saved and never read.
            deviceChanged = true
        }
        mic.gainDB = board.micGainDB
        mic.channel = board.micChannel
        mic.monitorWanted = board.micMonitor
        board.voiceOn = voiceOnBox.state == .on
        board.voiceSettings = mic.chain.settings

        board.stream.server = C.streamServers[max(0, serverPopup.indexOfSelectedItem)]
        board.stream.host = hostField.stringValue.trimmingCharacters(in: .whitespaces)
        board.stream.port = Int(portField.stringValue) ?? 8000
        board.stream.mount = mountField.stringValue.trimmingCharacters(in: .whitespaces)
        board.stream.user = userField.stringValue.trimmingCharacters(in: .whitespaces)
        board.stream.password = passwordField.stringValue
        board.stream.bitrate = C.streamBitrates[max(0, bitratePopup.indexOfSelectedItem)]
        board.stream.name = nameField.stringValue
        board.stream.genre = genreField.stringValue
        board.stream.statsURL = statsField.stringValue.trimmingCharacters(in: .whitespaces)
        board.stream.isPublic = publicBox.state == .on
        board.stream.sendMic = micAirBox.state == .on
        // Refused the way Command M refuses: the microphone would put the far
        // end of the send's own cable back into the send. Whether it was on
        // before is not part of the question (LoopGuard).
        let micLoop = micSendLoops(turningOn: board.stream.sendMic)
        if !micLoop.isEmpty { board.stream.sendMic = false }
        board.stream.sendTitles = titlesBox.state == .on
        board.titleFormat = TitleFormat.all[
            max(0, min(TitleFormat.all.count - 1, titleFormatPopup.indexOfSelectedItem))]
        mic.onAir = board.stream.sendMic

        board.recordFormat = C.recordFormatKeys[max(0, formatPopup.indexOfSelectedItem)]
        board.stream.format = C.streamFormatKeys[
            max(0, min(C.streamFormatKeys.count - 1, streamFormatPopup.indexOfSelectedItem))]
        board.recordBitrate = C.streamBitrates[max(0, recordBitrate.indexOfSelectedItem)]
        let folderRefused = recordFolderAfterPreferences(typed: folderField.stringValue,
                                                         atOpen: folderAtOpen)

        let wantScheme: BankScheme = schemePopup.indexOfSelectedItem == 0 ? .command : .literal
        let schemeChanged = wantScheme != KeyMap.scheme
        KeyMap.scheme = wantScheme
        board.bankScheme = wantScheme
        if (hotkeyBox.state == .on) != hotkeys.enabled {
            if hotkeyBox.state == .on { armGlobalHotkeys(announce: false) }
            else { hotkeys.unregisterAll(); board.globalHotkeysOn = false }
        }

        board.speechLevel = C.speechLevels[speechPopup.indexOfSelectedItem]
        board.announcePlayback = playbackBox.state == .on
        speaker.level = board.speechLevel
        speaker.playbackEnabled = board.announcePlayback

        group.apply(board)
        if deviceChanged {
            group.stopAll(fadeOut: 0.0, atOnce: true)
            group.rebuild(mainDeviceUID: board.deviceUID,
                          bankDevices: board.bankDevices,
                          monitorDeviceUID: board.micOutputUID)
            group.apply(board)
            group.start()
            group.primary.airSource = sourceGroup
            group.monitorMixer.monitorSource = sourceMonitor
            for m in group.mixers.values { m.playlistMonitorOnly = board.playlistMonitorOnly }
            group.warmCache(board)
            // The microphone and every source onto the new card's rate.
            followOutputRate()
            // **The send has to be put back, and this is the line Windows was
            // missing.** Rebuilding makes new mixers, and a new mixer has no
            // send tap on it, so changing any output device while sending
            // stopped the other program receiving audio and never started it
            // again until the send was switched off and on. Recorded off a
            // real cable there: 57.7 per cent of the audio missing, one gap
            // 8.4 seconds long and still going, with nothing anywhere saying
            // so. The send is restarted rather than merely re-pointed, because
            // its own card may be one of the ones that just moved.
            if sending {
                startSend(quiet: true)
            } else {
                syncSend()
            }
        }
        applyOnAir()
        if matchingTurnedOn { measureLoudness() }
        if schemeChanged { refreshAllPads() }
        playlistView.refresh(rowsChanged: false)
        // Send what is playing, or how a song is named, may have changed: the
        // station, the card and the window follow now rather than at the next
        // song, as they do on Windows.
        titlesFollowTrack()
        if player.isPlaying, let track = player.currentTrack {
            window?.title = "\(track.named(board.titleFormat)) - \(C.appName)"
        }
        // The picture in use follows a picture changed here (audit 1, finding
        // 4). OK changed the board and nothing else, so a camera, a size or a
        // colour changed mid show did nothing until some later holder came
        // along and rebuilt the camera under the air at a moment nobody chose.
        let pictureChange = MainWindow.picturePrefsChange(
            before: pictureAtOpen, after: pictureSettings(),
            held: pictureFeed.held, live: pictureLive(),
            bitrateBefore: bitrateAtOpen, bitrateAfter: board.videoBitrate)
        if pictureChange.rebuild { pictureFeed.rebuild() }
        if pictureChange.tellResult { sayPictureWhenReady() }
        updateStatusLine()
        touch()

        var line = "Preferences saved"
        if deviceChanged {
            line += ". Everything playing through "
                 + (board.deviceName ?? "the system default output")
        }
        if schemeChanged {
            line += ". Banks 2 and 3 now fire on \(KeyMap.bank2Spoken) and \(KeyMap.bank3Spoken)"
        }
        if let said = pictureChange.say { line += ". " + said }
        if deviceChanged, !group.problems.isEmpty { line += ". " + group.problems.joined(separator: ". ") }
        if !micLoop.isEmpty { line += ". " + MainWindow.loopWords(micLoop) }
        line += ". " + micSummary()
        if !keyWarning.isEmpty { line += ". " + keyWarning }
        if !liveToRefused.isEmpty { line += ". " + liveToRefused }
        if let folderRefused { line += ". " + folderRefused }
        speaker.announce(line)
    }

    // ------------------------------------------------------ keyboard check ---

    /// Press a key, and be told exactly what reached the app.
    ///
    /// Whether VoiceOver hands a combination through is not knowable from
    /// documentation, and it differs with the user's own VoiceOver settings.
    /// So this asks the machine in front of you rather than guessing.
    func showKeyboardCheck() {
        let panel = KeyboardCheckPanel()
        panel.run(speaker: speaker)
    }

    // ------------------------------------------------------------- helpers ---

    private func add(_ tabs: SettingsCategories, _ label: String, _ box: NSStackView) {
        tabs.add(label, wrap(box))
    }

    private func stack() -> NSStackView {
        let s = NSStackView()
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 8
        s.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        return s
    }

    private func wrap(_ box: NSStackView) -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = box
        return scroll
    }

    private func note(_ words: String) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: words)
        t.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        t.textColor = .secondaryLabelColor
        t.preferredMaxLayoutWidth = 560
        return t
    }

    private func text(_ value: String, _ label: String) -> NSTextField {
        let f = NSTextField(string: value)
        f.setAccessibilityLabel(label)
        return f
    }

    private func check(_ title: String, _ on: Bool) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        b.state = on ? .on : .off
        b.setAccessibilityLabel(title)
        return b
    }

    private func slider(_ value: Double, _ minimum: Double, _ maximum: Double,
                        _ ticks: Int, _ label: String) -> NSSlider {
        let s = NSSlider(value: value, minValue: minimum, maxValue: maximum,
                         target: nil, action: nil)
        s.numberOfTickMarks = ticks
        s.allowsTickMarkValuesOnly = true
        s.setAccessibilityLabel(label)
        return s
    }

    private func field(_ label: String, _ control: NSView) -> NSView {
        let text = NSTextField(labelWithString: label)
        text.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        text.textColor = .secondaryLabelColor
        let s = NSStackView(views: [text, control])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 2
        control.widthAnchor.constraint(greaterThanOrEqualToConstant: 420).isActive = true
        return s
    }
}

// ------------------------------------------------------------ video buttons ---

/// The buttons on the Video streaming and AI Provider pages need a target that
/// outlives the click. Closures set by the window; nothing else.
final class VideoControls: NSObject {
    var onGetKey: (() -> Void)?
    var onCheckKey: (() -> Void)?
    var onHelp: (() -> Void)?
    var onBrowse: (() -> Void)?
    var onBrowseRecordings: (() -> Void)?
    var onListModels: (() -> Void)?
    var onProviderChanged: (() -> Void)?
    var onPlatformChanged: (() -> Void)?
    var onLook: (() -> Void)?
    @objc func lookThrough() { onLook?() }
    @objc func getKey() { onGetKey?() }
    @objc func checkKey() { onCheckKey?() }
    @objc func help() { onHelp?() }
    @objc func browse() { onBrowse?() }
    @objc func browseRecordings() { onBrowseRecordings?() }
    @objc func listModels() { onListModels?() }
    @objc func providerChanged() { onProviderChanged?() }
    @objc func platformChanged() { onPlatformChanged?() }
}

enum GoingLive {
    /// What the platform itself does the moment the stream connects.
    ///
    /// The two behave in opposite ways and both surprises are expensive. This
    /// is the single most important fact on the page and, on Windows, it is
    /// static text that is never spoken.
    static func note(_ server: String) -> String {
        switch server {
        case "youtube":
            // Windows' words since 3.8.4 (W384-11), key translated. Careful,
            // and honest about the part the app cannot see: auto start is a
            // YouTube setting nothing here can read, and a flat promise either
            // way is wrong for half the users.
            return "Careful: with auto start on, pressing Command B puts you live on "
                 + "YouTube straight away, with no preview, your subscribers notified "
                 + "and the stream saved to your channel. With auto start off, YouTube "
                 + "waits for you to press Go live in your live control room."
        case "facebook":
            return "Facebook shows you a preview and posts NOTHING until you press Go "
                 + "Live Now on Facebook's own page, so going live here is safe to try."
        case "restream":
            return "Restream sends your show on to whichever channels you have switched "
                 + "on there. Turn every channel off and the stream reaches Restream "
                 + "and goes nowhere, which makes it the safe place to practise."
        default:
            return "What happens when you connect is up to whoever runs the server. "
                 + "Ask them whether connecting puts you on the air."
        }
    }
}

// ---------------------------------------------------------- station buttons ---

/// The three station controls on the Streaming tab need a target that outlives
/// the click. Closures set by the window; nothing else.
final class StationControls: NSObject {
    var onPick: (() -> Void)?
    var onSave: (() -> Void)?
    var onForget: (() -> Void)?
    var onTest: (() -> Void)?
    @objc func pick() { onPick?() }
    @objc func save() { onSave?() }
    @objc func forget() { onForget?() }
    @objc func test() { onTest?() }
}

// ------------------------------------------------------- the voice as a list ---

/// Every parameter of the voice chain as a row you can arrow through.
///
/// This is the thing that makes a chain usable without seeing it, and it is the
/// same shape a hosted plugin would get: a name, a value, a real unit, spoken
/// as you change it. Left and right adjust; Shift moves ten steps.
final class VoiceParameterList: NSObject, NSTableViewDataSource, NSTableViewDelegate {

    private let chain: MicChain
    private let speaker: Speaker
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var monitor: Any?

    var view: NSView { scroll }

    init(chain: MicChain, speaker: Speaker) {
        self.chain = chain
        self.speaker = speaker
        super.init()

        for (id, title, width) in [("group", "Section", 130), ("name", "Setting", 200),
                                   ("value", "Value", 150)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = CGFloat(width)
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Voice settings")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.frame = NSRect(x: 0, y: 0, width: 500, height: 200)
        scroll.heightAnchor.constraint(equalToConstant: 200).isActive = true
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) {
            [weak self] event in
            guard let self, self.table.window?.firstResponder === self.table
            else { return event }
            return self.handle(event) ? nil : event
        }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

    private func handle(_ event: NSEvent) -> Bool {
        let row = table.selectedRow
        guard row >= 0, row < MicChain.parameters.count else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods.isEmpty || mods == .shift else { return false }
        let step: Double
        switch event.keyCode {
        case UInt16(kVK_LeftArrow): step = -1
        case UInt16(kVK_RightArrow): step = 1
        default: return false
        }
        let parameter = MicChain.parameters[row]
        // Ten at a time with Shift. Page Up and Page Down are deliberately left
        // to the list, so it can still be moved through quickly.
        let multiplier = mods == .shift ? 10.0 : 1.0
        let current = chain.value(parameter.key)
        chain.set(parameter.key, current + step * parameter.step * multiplier)
        table.reloadData(forRowIndexes: IndexSet(integer: row),
                         columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        speaker.announceAnswer(parameter.spoken(chain.value(parameter.key)))
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { MicChain.parameters.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard let tableColumn, row < MicChain.parameters.count else { return nil }
        let parameter = MicChain.parameters[row]
        let value = chain.value(parameter.key)
        let text: String
        switch tableColumn.identifier.rawValue {
        case "group": text = parameter.group
        case "name": text = parameter.label
        default:
            if let choices = parameter.choices {
                text = choices[min(choices.count - 1, max(0, Int(value.rounded())))]
            } else if parameter.unit == "Hz" && value >= 1000 {
                text = String(format: "%.1f kHz", value / 1000)
            } else if parameter.unit == "ratio" {
                text = String(format: "%.1f to 1", value)
            } else if parameter.unit.isEmpty {
                text = String(format: "%.2f", value)
            } else {
                text = String(format: "%.1f %@", value, parameter.unit)
            }
        }
        let field = NSTextField(labelWithString: text)
        // The whole row is what a screen reader should read, so the value cell
        // carries the full sentence rather than a bare number.
        field.setAccessibilityLabel(tableColumn.identifier.rawValue == "value"
                                    ? parameter.spoken(value) : text)
        return field
    }
}

// ------------------------------------------------------ the settings layout ---

/// Categories down the left, the chosen category's settings beside them.
///
/// The same shape as VoiceOver Utility, and chosen for the same reason it is
/// the shape VoiceOver Utility uses: a list is one object with rows you arrow
/// through, and a tab view is a control you have to interact with before its
/// tabs exist at all. Eight tabs meant eight VO interactions to find out what
/// was in them. A list says where you are the moment you arrow onto it, and the
/// settings for that category are the very next thing in the Tab order.
///
/// Nothing here is a new preference. The tabs, their contents and the OK and
/// Cancel behaviour are exactly what they were; only the way you move between
/// them has changed.
final class SettingsCategories: NSObject, NSTableViewDataSource, NSTableViewDelegate {

    private(set) var labels: [String] = []
    private var panes: [NSView] = []

    let list = NSTableView()
    private let detail = NSView(frame: NSRect(x: 216, y: 0, width: 464, height: 420))
    private let box = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 420))
    private let heading = NSTextField(labelWithString: "")

    var view: NSView { box }

    override init() {
        super.init()

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("category"))
        column.title = "Category"
        column.width = 190
        list.addTableColumn(column)
        list.headerView = nil
        list.rowHeight = 22
        list.dataSource = self
        list.delegate = self
        list.setAccessibilityLabel("Settings categories")
        list.allowsEmptySelection = false

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 206, height: 420))
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        box.addSubview(scroll)

        // The heading is what a sighted user reads to know which pane this is,
        // and what VoiceOver reads when it enters the pane, because the group
        // itself carries the same name.
        heading.frame = NSRect(x: 216, y: 396, width: 464, height: 20)
        heading.font = NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)
        box.addSubview(heading)

        detail.frame = NSRect(x: 216, y: 0, width: 464, height: 392)
        box.addSubview(detail)
    }

    func add(_ label: String, _ pane: NSView) {
        labels.append(label)
        pane.frame = detail.bounds
        pane.autoresizingMask = [.width, .height]
        pane.setAccessibilityLabel("\(label) settings")
        panes.append(pane)
        list.reloadData()
    }

    func select(_ label: String) {
        let index = labels.firstIndex(of: label) ?? 0
        guard index < panes.count else { return }
        list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        show(index)
    }

    private func show(_ index: Int) {
        guard index >= 0, index < panes.count else { return }
        detail.subviews.forEach { $0.removeFromSuperview() }
        detail.addSubview(panes[index])
        heading.stringValue = labels[index]
        detail.setAccessibilityLabel("\(labels[index]) settings")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { labels.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard row < labels.count else { return nil }
        let field = NSTextField(labelWithString: labels[row])
        field.setAccessibilityLabel(labels[row])
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        show(list.selectedRow)
    }
}

// ------------------------------------------------ the video page's rules ---

/// The Video streaming page's decisions, as plain functions so each can be
/// asserted without a window.
enum VideoPrefs {

    /// The Recording page's note (W381-49). It names the picture key, because
    /// a presenter who records video looks here first and the picture lives
    /// on another page.
    static let recordingNote =
        "A recording is the same mix that goes on air: every sound card, the running "
        + "order, the microphone if it is on air. Never your preview and never the beep "
        + "before a track ends. It does not need you to be on air. "
        + "Command+Shift+R records the picture as well, to one MP4. Which picture that "
        + "is, and its size, are on the Video streaming page, and Option+Shift+V "
        + "changes it from anywhere."

    enum KeyAction: Equatable { case leave, store, forget }

    /// The Channel name box's help, Windows' words with the Mac's page name
    /// (W382-03): the radio station's name is on the Streaming page here.
    static let channelHelp = "What this channel is called, if you want it said on the "
        + "way to air. Nothing to do with your radio station's name, which is on the "
        + "Streaming page. Leave it empty and Drop Deck just says the platform."

    /// The Streaming page's ask first box. Both go live keys ask.
    static let askLabel = "Say what is going out before going live"
    static let askHelp = "Command B and Option Shift B say where the show is going, what "
        + "it is sending, what will be on the screen and whether your microphone is on "
        + "the air, and then Return puts you live."

    /// The Video streaming page's Streaming location box. It was "Go live here
    /// when I press Command B", which the key split made false: Command B goes
    /// live on the video platform whatever the box says.
    static let locationLabel = "Streaming location is this platform"
    static let locationNote = "The same choice as On air, Streaming location, and the "
        + "two move together. Command B always goes live on this platform and Option "
        + "Shift B on your radio station, and each one moves Streaming location as it "
        + "goes. It is the one Command Shift B describes while you are off air."

    /// What one press of Check my stream key does.
    enum CheckPress: Equatable {
        /// Nothing to check with: say this. No network, no question.
        case refuse(String, focusKey: Bool)
        /// A check is already out: say so, and leave the focus where it is.
        case stillChecking
        /// Ask this first.
        case ask(String)
        /// Go straight ahead.
        case start
    }

    /// Windows' order: the instant checks that need no network (an address
    /// that is not one, no key at all), then the re-entry guard, then the
    /// question for any platform not known to be safe (W384-09, W384-10).
    /// `key` is the box as typed; every space in it is taken out first (M11).
    static func checkPress(running: Bool, server: String, host: String,
                           key: String) -> CheckPress {
        if StreamKeyCheck.split(StreamKeyCheck.address(server: server, typed: host)) == nil {
            return .refuse(StreamKeyCheck.verdict(StreamKeyCheck.Result(.badAddress),
                                                  server: server, key: ""),
                           focusKey: false)
        }
        if cleanKey(key).isEmpty {
            return .refuse(StreamKeyCheck.verdict(StreamKeyCheck.Result(.noKey),
                                                  server: server, key: ""),
                           focusKey: true)
        }
        if running { return .stillChecking }
        if let question = StreamKeyCheck.question(server: server) { return .ask(question) }
        return .start
    }

    /// What OK does with the stream key box.
    ///
    /// **An untouched box changes nothing at all** (W384-20, W384-21). The box
    /// is filled from the keychain OR the board file, and a board file is a
    /// thing people send each other: merely opening Preferences and pressing
    /// OK must not promote somebody else's key into this user's keychain, and
    /// a box that came up empty because the keychain could not be read must
    /// not delete a key that works. **An emptied box means forget it**, which
    /// is the only way to remove a key.
    ///
    /// One deliberate difference from Windows, which forgets on an empty box
    /// even when it was empty at open: on a Mac that is exactly the locked
    /// keychain case, and forgetting there deletes the key the read missed.
    static func videoKeyAction(typed: String, atOpen: String) -> KeyAction {
        if typed == atOpen { return .leave }
        return typed.isEmpty ? .forget : .store
    }

    /// A stream key with every space and newline taken out, which is Windows'
    /// `"".join(key.split())`.
    static func cleanKey(_ key: String) -> String {
        String(key.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }

    /// Windows' sentence, with the operating system's name changed.
    static let keyNotKept = "macOS would not store your stream key safely, so it is in "
        + "your board file. Do not send that file to anybody."

    /// What the camera list offers and which is chosen.
    ///
    /// A saved camera that is not in the list today is offered FIRST as
    /// "<name> (not connected)" and chosen, so OK keeps it. It used to sit on
    /// item 0, which is somebody's other camera, and OK then replaced the
    /// user's camera with it for good.
    static func cameraChoices(cameras: [String], saved: String)
        -> (titles: [String], selected: Int) {
        if !saved.isEmpty && !cameras.contains(saved) {
            return (["\(saved) (not connected)"] + cameras, 0)
        }
        if cameras.isEmpty { return (["No camera found"], 0) }
        return (cameras, cameras.firstIndex(of: saved) ?? 0)
    }

    /// The camera OK leaves on the board, from the item chosen.
    static func cameraAfterOK(cameras: [String], saved: String, selected: Int) -> String {
        let placeholder = !saved.isEmpty && !cameras.contains(saved)
        if placeholder {
            if selected <= 0 { return saved }
            let at = selected - 1
            return at < cameras.count ? cameras[at] : saved
        }
        if cameras.isEmpty { return saved }
        return cameras[max(0, min(cameras.count - 1, selected))]
    }
}
