// What the window does about a board that may not be the user's own, and
// about staying awake while anything is going out.
//
// Windows 4.0.0: `ui._trust_own_board_once`, `ui._secure_board`,
// `ui._record_folder`, `ui._confirm_stream_key`, the key refusals in
// `ui.start_stream`, and `streamstats.fetch`. Kept in a file of its own so the
// window's shared files carry only one line calls into it.

import AppKit

extension MainWindow {

    // ------------------------------------------------------- the first start ---

    /// The first start of this version trusts the board it opens, once.
    ///
    /// 3.10.0 kept stream keys without saying which server each was for, and
    /// let a board record to any folder. This version hands a key only to its
    /// own server and will not record to a network folder a board names, which
    /// would refuse a broadcaster's custom server and their NAS at the top of
    /// the first show after updating. So once, on the board that opens at
    /// startup (never the demo), each kept key is tied to the server that
    /// board names for it, and a network folder it records to is remembered as
    /// picked here.
    ///
    /// **Written down FIRST, and nothing is trusted if that fails.** Done the
    /// other way round, a settings folder that could not be written trusted
    /// whatever board opened at every single start (Mark, 24 November 2026).
    ///
    /// **A key tied to a custom server is only provisional**: the first go
    /// live with it always shows the summary naming the server, and only Go
    /// live there makes the tie final (`keyWaitingForConfirm`).
    func trustOwnBoardOnce() {
        var state = MachineState.load()
        if state.upgradeTrusted { return }
        state.upgradeTrusted = true
        guard state.save() else { return }
        if loadedDemo { return }
        board.tieKeptKeys()
        let folder = board.recordFolder ?? ""
        if !RecordFolders.network(folder).isEmpty && RecordFolders.usable(folder) == nil {
            RecordFolders.remember(folder)
        }
    }

    // ------------------------------------------------------------- the keys ---

    /// Command+B asks even with the question turned off, once per key the
    /// first start tied to a custom server. That tie came from whatever board
    /// was open, which may have been somebody else's.
    func keyWaitingForConfirm(_ to: String) -> Bool {
        to == C.liveToVideo && board.videoKeyState().unconfirmed
    }

    /// Go live was pressed on a summary naming the server: the key the first
    /// start tied there provisionally now goes there for good.
    func confirmStreamKey() {
        let address = board.videoAddress()
        let station = Secrets.videoStation(server: board.videoServer, host: address)
        let key = board.videoKeyState().key
        if !key.isEmpty && Secrets.unconfirmed(station: station)
            && Secrets.sameHost(Secrets.tiedTo(station: station), address) {
            Secrets.store(station: station, key: key, host: address)
        }
    }

    static let confirmKeyFirst = "Press Command+B to hear where this stream key goes and "
        + "confirm it once, before it is sent"

    /// Why the video key must not be sent, or nil when it may. A key kept
    /// before keys were tied, about to go to a platform's own ingest, is tied
    /// there on the way: from now on it goes to that server and no other.
    func videoKeyRefusal() -> String? {
        let kept = board.videoKeyState()
        let address = board.videoAddress()
        if kept.held != nil {
            var settings = PreflightSettings()
            settings.host = address
            settings.keyHeld = kept.held
            settings.keyTiedTo = kept.tiedTo
            return Preflighter.heldKeySentence(settings)
        }
        if kept.unconfirmed { return MainWindow.confirmKeyFirst }
        if kept.untied {
            Secrets.store(station: Secrets.videoStation(server: board.videoServer,
                                                        host: address),
                          key: kept.key, host: address)
        }
        return nil
    }

    /// macOS's version of Windows' sentence, for the shot check key.
    static let visionKeyNotKept = "macOS would not keep your AI provider key, so it was "
        + "not saved. It is never put in your board file. Try again in Preferences, "
        + "AI Provider"

    // ---------------------------------------------------------- the folder ---

    /// Where recordings go on THIS computer, or nil for the usual folder. The
    /// board's own folder when this computer may record there, and the
    /// board's field is left exactly as it is either way.
    func recordFolder() -> String? {
        RecordFolders.usable(board.recordFolder)
    }

    /// Folders said this session, for when `this computer.json` cannot be
    /// written: still said once at each start, never at every reload.
    private static var foldersSaid = Set<String>()

    /// What a board just opened was refused, as sentences for the Loaded line
    /// or the startup line. Windows' `_secure_board`, less the plugin, which
    /// the Mac never hosts.
    func secureBoardNotes() -> [String] {
        let folder = (board.recordFolder ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.isEmpty else { return [] }
        let key = RecordFolders.normal(folder)
        guard !MainWindow.foldersSaid.contains(key), RecordFolders.usable(folder) == nil,
              !RecordFolders.said(folder) else { return [] }
        MainWindow.foldersSaid.insert(key)
        RecordFolders.noteSaid(folder)
        return [RecordFolders.notUsedSentence]
    }

    /// Preferences OK, the recording folder. Only when it was typed or
    /// chosen: left alone, the box still holds the board's own folder, which
    /// may be another computer's NAS, and OK must neither trust it here nor
    /// complain about it. Returns a sentence when the typed one was refused.
    func recordFolderAfterPreferences(typed: String, atOpen: String) -> String? {
        let folder = typed.trimmingCharacters(in: .whitespaces)
        guard folder != atOpen.trimmingCharacters(in: .whitespaces) else { return nil }
        if !folder.isEmpty && RecordFolders.local(folder).isEmpty
            && RecordFolders.network(folder).isEmpty {
            return RecordFolders.notAFolderSentence
        }
        // A network folder chosen HERE is the user's own, and is written down
        // on this computer so this computer records there.
        if !RecordFolders.network(folder).isEmpty { RecordFolders.remember(folder) }
        board.recordFolder = folder.isEmpty ? nil : folder
        return nil
    }

    // ------------------------------------------------------ staying awake ---

    private static var liveActivity: NSObjectProtocol?
    private static var liveActivityTimer: Timer?

    /// Whether anything is going out: either stream, either recording.
    var anythingGoingOut: Bool {
        streamer.isOn || videoStreamer.isOn || recorder.isRecording
            || videoRecorder.isRecording
    }

    /// Hold a user initiated, latency critical activity while anything is
    /// going out, and let go when nothing is. Latency critical stops macOS
    /// coalescing the twenty millisecond polls of the stream and recording
    /// threads, the counterpart of Windows' one millisecond timer, and the
    /// machine does not idle to sleep in the middle of a show. Checked again
    /// every second while held, so every way of stopping lets go.
    func syncLiveActivity() {
        if anythingGoingOut {
            if MainWindow.liveActivity == nil {
                MainWindow.liveActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
                    reason: "\(C.appName) is on the air or recording")
            }
            if MainWindow.liveActivityTimer == nil {
                MainWindow.liveActivityTimer = Timer.scheduledTimer(
                    withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                        self?.syncLiveActivity()
                    }
            }
            return
        }
        if let held = MainWindow.liveActivity {
            ProcessInfo.processInfo.endActivity(held)
            MainWindow.liveActivity = nil
        }
        MainWindow.liveActivityTimer?.invalidate()
        MainWindow.liveActivityTimer = nil
    }

    /// For the checks: is the activity held right now.
    static var holdingLiveActivity: Bool { liveActivity != nil }
}


/// Asking a statistics page who is listening. Web only, all the way down: no
/// file, no FTP, no redirect to anything but another web address, no cookies
/// kept, and **never a password**. Command+Shift+A used to send the Icecast
/// source password, as Basic authorisation, to whatever address the board's
/// `stream_stats_url` named. Windows never sent one: the statistics an
/// Icecast or SHOUTcast server publishes are the ones a listener sees.
final class StatsAsking: NSObject, URLSessionTaskDelegate {

    static let notWebSentence = "Where listeners connect has to be a web address starting "
        + "with http or https, so nothing was asked"

    static func isWeb(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    /// The request for an address, or nil when it is not a web address. No
    /// Authorization header, ever.
    static func request(_ text: String) -> URLRequest? {
        guard !Board.webAddress(text).isEmpty, let url = URL(string: text), isWeb(url)
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.httpShouldHandleCookies = false
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        return request
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: StatsAsking(), delegateQueue: nil)
    }()

    /// Follow a redirect only to another web address. An address on the local
    /// network is still fine: plenty of people run Icecast at home.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        var next = request
        next.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(StatsAsking.isWeb(request.url) ? next : nil)
    }
}
