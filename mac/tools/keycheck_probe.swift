// The app's own RTMP code, driven from the command line, for
// mac/tools/check_keycheck.py. Built the way check_rtmp.py builds
// rtmp_publish.swift: every file in mac/Sources except main.swift, plus this
// as main.swift. Prints one line starting RESULT with JSON after it.
//
//   keycheck_probe keycheck <base> <key> [timeout]
//       StreamKeyCheck.verify, exactly as the Preferences button will call it.
//   keycheck_probe video <base> <key> <server> <seconds>
//       A headless VideoStreamer with no sound going into it, for the
//       refusal, hang up and silence proofs.
//   keycheck_probe radio <host> <port> <seconds>
//       A headless Streamer, for the refused password proof.
//   keycheck_probe stopconnect <base> <key> <after>
//       An RTMPClient connecting to a server that never answers, hung up
//       after <after> seconds the way Command+B coming off air hangs it up,
//       for the proof that the attempt ends at once rather than at its
//       deadline.

import Foundation
import Darwin

func maxResident() -> Int {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Int(usage.ru_maxrss)          // bytes, on macOS
}

func emit(_ fields: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    print("RESULT " + String(decoding: data, as: UTF8.self))
    fflush(stdout)
}

/// Spin the main run loop, because the streamers tell the window on main.
func spin(_ seconds: Double, until done: () -> Bool = { false }) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end && !done() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let mode = args.first else { print("need a mode"); exit(2) }

switch mode {
case "keycheck":
    guard args.count >= 3 else { print("keycheck <base> <key> [timeout]"); exit(2) }
    let timeout = args.count > 3 ? (Double(args[3]) ?? C.streamKeyCheckTimeout)
                                 : C.streamKeyCheckTimeout
    let before = maxResident()
    let result = StreamKeyCheck.verify(base: args[1], key: args[2], timeout: timeout)
    let after = maxResident()
    emit([
        "outcome": result.outcome.rawValue,
        "said": result.serverSaid,
        "detail": result.detail,
        "stage": result.stage?.rawValue ?? "",
        "sent": result.sent,
        "tags_sent": result.tagsSent,
        "seconds": result.seconds,
        "timeout": timeout,
        "rss_before": before,
        "rss_after": after,
        "verdict": StreamKeyCheck.verdict(result, server: "rtmp", key: args[2]),
    ])

case "video":
    guard args.count >= 5 else { print("video <base> <key> <server> <seconds>"); exit(2) }
    let group = MixerGroup(mainDeviceUID: nil, bankDevices: [:])
    let streamer = VideoStreamer()
    var states: [String] = []
    // When each state arrived, from the start, so a give up can be timed.
    var times: [Double] = []
    let began = ProcessInfo.processInfo.systemUptime
    streamer.onState = { state, detail in
        states.append(detail.isEmpty ? state.rawValue : "\(state.rawValue): \(detail)")
        times.append(ProcessInfo.processInfo.systemUptime - began)
    }
    var settings = VideoStreamSettings()
    settings.host = args[1]
    settings.key = args[2]
    settings.server = args[3]
    settings.width = 320
    settings.height = 180
    let started = streamer.start(group: group, settings: settings)
    let seconds = Double(args[4]) ?? 8
    // Stops early once it has given up, but spins on a moment after, so a
    // retry that should not happen has the chance to show itself.
    spin(seconds, until: { streamer.state == .failed })
    spin(1.5)
    let line = streamer.statusLine()
    emit([
        "started": started,
        "states": states,
        "times": times,
        "final": streamer.state.rawValue,
        "detail": streamer.detail,
        "attempts": streamer.attempts,
        "media_bytes": streamer.bytesSent,
        "status": line,
    ])
    streamer.stop(group: group)
    group.stop()

case "radio":
    guard args.count >= 4 else { print("radio <host> <port> <seconds>"); exit(2) }
    let group = MixerGroup(mainDeviceUID: nil, bankDevices: [:])
    let streamer = Streamer()
    var states: [String] = []
    streamer.onState = { state, detail in
        states.append(detail.isEmpty ? state.rawValue : "\(state.rawValue): \(detail)")
    }
    var settings = StreamSettings()
    settings.host = args[1]
    settings.port = Int(args[2]) ?? 8000
    settings.mount = "/live"
    settings.password = "wrong"
    let started = streamer.start(group: group, settings: settings)
    spin(Double(args[3]) ?? 6, until: { streamer.state == .failed })
    spin(1.5)
    emit([
        "started": started,
        "states": states,
        "final": streamer.state.rawValue,
        "detail": streamer.detail,
        "attempts": streamer.attempts,
    ])
    streamer.stop(group: group)
    group.stop()

case "stopconnect":
    guard args.count >= 4 else { print("stopconnect <base> <key> <after>"); exit(2) }
    let client = RTMPClient(url: args[1], key: args[2])
    let after = Double(args[3]) ?? 1
    let began = ProcessInfo.processInfo.systemUptime
    let done = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var said = ""
    var endedAt = 0.0
    let worker = Thread {
        var text = "connected"
        do { try client.connect(timeout: C.streamTimeout) } catch { text = "\(error)" }
        lock.lock(); said = text; endedAt = ProcessInfo.processInfo.systemUptime; lock.unlock()
        done.signal()
    }
    worker.start()
    Thread.sleep(forTimeInterval: after)
    let closedAt = ProcessInfo.processInfo.systemUptime
    client.close()
    _ = done.wait(timeout: .now() + 20)
    lock.lock()
    emit([
        "error": said,
        "after_close": endedAt > 0 ? endedAt - closedAt : -1,
        "seconds": endedAt > 0 ? endedAt - began : -1,
    ])
    lock.unlock()

default:
    print("unknown mode \(mode)")
    exit(2)
}
