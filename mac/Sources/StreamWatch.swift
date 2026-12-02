// The sound comes first, and saying so when it cannot.
//
// Windows 4.0.1. Tony, 30 November 2026: a game on screen made every picture
// dearer and the machine busier, the pictures took longer than the sound they
// were paid for, the bus filled, and from then on the stream threw audio away
// every ten milliseconds: "super crackly". The Mac had the same shape: one
// thread reads the bus, encodes and sends the sound, and then composites,
// watches and encodes the pictures, so a slow picture delays the next read of
// the bus and the ring overwrites the oldest audio.
//
// Two answers, both ported rule for rule:
//
//   * **Pictures give way** (`Shedding`). While more than a tenth of a second
//     of show is waiting, pictures are skipped, the frame counter moves so the
//     timeline stays right, and the sound catches up. A picture still goes at
//     least every half second so the screen keeps moving, and a keyframe that
//     is due is never left out. A picture left out is a frame held a moment
//     longer, which nobody hears.
//   * **Saying why** (`BehindWatch`). Behind for five seconds says whether it
//     is the connection or the computer, by comparing time spent writing to
//     the network with the time spent on the whole turn; pictures giving way
//     is said once a show; and losing audio is said once per episode, and
//     again only after a quiet minute (`LossWatch`).
//
// Everything here is arithmetic over numbers handed in, with the clock handed
// in too, so the self test drives every timing without waiting for any of it.

import Foundation

enum Shedding {

    /// Whether the stream's pictures should give way to the sound. Windows'
    /// `RtmpDestination._shedding`.
    ///
    /// `waiting` is the show still on the bus AFTER this turn's read, in
    /// seconds. `nowMs` is the picture clock, frames counted times a thousand
    /// over the frame rate. `lastSentMs` and `lastKeyMs` are the stamps of the
    /// last picture encoded and the last keyframe, nil before there was one.
    static func stream(waiting: Double, nowMs: Double, lastSentMs: Int?,
                       lastKeyMs: Int?) -> Bool {
        if waiting <= C.rtmpShedSeconds { return false }
        guard let last = lastSentMs else { return false }
        if nowMs - Double(last) >= C.rtmpShedKeepSeconds * 1000 { return false }
        // A keyframe that is due is never left out, or it would wait for the
        // next kept picture and a platform would see the gap widen.
        if let key = lastKeyMs, nowMs - Double(key) >= Double(C.rtmpKeyframeSeconds) * 1000 {
            return false
        }
        return true
    }

    /// The same rule for a picture recording. Windows' `videorecord`
    /// `_pump_video`: pictures due, more than a tenth of a second of show
    /// waiting, and a picture written less than half a second of frames ago.
    static func recording(framesSent: Int, due: Int, waiting: Double,
                          lastEmitted: Int?, fps: Int) -> Bool {
        guard framesSent < due, waiting > C.rtmpShedSeconds, let last = lastEmitted
        else { return false }
        return Double(due - last) < C.rtmpShedKeepSeconds * Double(max(1, fps))
    }
}

/// Losing audio, said once per episode. Every drop moves the minute on, so a
/// run of them is one sentence, and the next is a minute after they stop.
/// Tiffany: a blip at the top of the show used to use the sentence up and a
/// real overflow later went unsaid; the picture recorder went the other way
/// and said it again at every new drop, which is a flood.
struct LossWatch {
    private var told = 0
    private var said = false
    private var toldAt = 0.0

    /// The count starts again from here, when a new connection is made.
    mutating func restart(from dropped: Int) { told = dropped }

    /// True when it is time to say so.
    mutating func check(dropped: Int, now: Double) -> Bool {
        var say = false
        if dropped > told && (!said || now - toldAt > C.streamBehindAgain) {
            said = true
            toldAt = now
            say = true
        }
        if dropped > told {
            told = dropped
            toldAt = now
        }
        return say
    }
}

/// Behind, and why, for both streams. Windows' `Streamer._watch_backlog`.
struct BehindWatch {
    private var worriedAt = 0.0
    private var worried = false
    private var worryWork = 0.0
    private var worryNet = 0.0
    private var saidBusy = false
    private var loss = LossWatch()

    static let busySentence = "The computer is busy, so fewer pictures are going out to "
        + "keep the sound clean"
    static let losingSentence = "The stream is losing audio. Listeners are hearing gaps"

    /// A new connection: the drop count is told from where the bus is now.
    mutating func connected(dropped: Int) { loss.restart(from: dropped) }

    /// One turn of the stream thread. `waiting` is the show on the bus, in
    /// seconds; `work` and `net` the stream thread's running totals of time
    /// spent on a turn and time spent writing to the network; `shed` the
    /// pictures given way so far; `dropped` the bus's running drop count.
    /// Returns what to say, in order, usually nothing.
    mutating func watch(waiting: Double, now: Double, work: Double, net: Double,
                        shed: Int, dropped: Int) -> [String] {
        var out: [String] = []
        if waiting > C.streamBehindSeconds {
            if !worried {
                worried = true
                worriedAt = now
                worryWork = work
                worryNet = net
            } else if now - worriedAt > C.streamBehindFor {
                worriedAt = now + C.streamBehindAgain
                out.append(BehindWatch.behindSentence(
                    work: work - worryWork, net: net - worryNet, waiting: waiting))
            }
        } else {
            worried = false
        }
        // Said once a show. Pictures giving way is the app doing its job, so
        // it is a sentence about the picture, never about the sound.
        if shed >= C.rtmpBusySayPictures && !saidBusy {
            saidBusy = true
            out.append(BehindWatch.busySentence)
        }
        if loss.check(dropped: dropped, now: now) {
            out.append(BehindWatch.losingSentence)
        }
        return out
    }

    /// Behind, and WHY: the network, or the computer. Time spent writing to
    /// the network against time spent on the whole turn since the worry
    /// began tells them apart. The radio stream measures neither and hands in
    /// nought for both, which is the connection sentence, as on Windows.
    static func behindSentence(work: Double, net: Double, waiting: Double) -> String {
        if work > 0 && net / work < C.streamNetworkShare {
            return "The computer is too busy to keep up. Listeners are \(Int(waiting)) "
                 + "seconds behind. Closing other programs would help"
        }
        return "The connection is not keeping up. Listeners are \(Int(waiting)) seconds "
             + "behind. A lower bitrate would fix it"
    }
}
