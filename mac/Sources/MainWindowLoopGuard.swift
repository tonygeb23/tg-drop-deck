// The window's side of the send loop guard: the moments it is asked.
// The rule itself is LoopGuard.swift, which knows nothing of the window
// so the board model and the cross check can compile without it.

import Foundation
import CoreAudio

extension MainWindow {

    /// The send's card handed to the guard, and the voice a refused source
    /// speaks with. Called from `syncSend`, which every start and stop of the
    /// send goes through.
    func armLoopGuard(live: Bool) {
        LoopGuard.setSending(live ? .some(send?.deviceUID) : nil, say: { [weak self] line in
            DispatchQueue.main.async { self?.speaker.announce(line) }
        })
    }

    /// Why the microphone, turned on into the send's own cable, is refused:
    /// one sentence, or none. Asked of an OPEN microphone when Send my
    /// microphone is turned on mid send, by hand or by a station.
    func micSendLoops(turningOn on: Bool) -> [String] {
        guard on, sending, mic.isOpen, let send else { return [] }
        return LoopGuard.capturesItself(sendUID: send.deviceUID,
                                        captures: [(LoopGuard.yourMicrophone, mic.deviceUID)])
    }

    /// Who could put the send back into itself, for a send about to start:
    /// the microphone if it is OPEN and goes out, and every sound card source
    /// set to go on air, muted or not, because unmuting it must not be what
    /// closes the loop. Windows' `_captures`.
    func loopCaptures() -> [(who: String, uid: String?)] {
        var found: [(who: String, uid: String?)] = []
        if mic.isOpen && board.stream.sendMic {
            found.append((LoopGuard.yourMicrophone, mic.deviceUID))
        }
        for source in sourceGroup.all {
            let c = source.config
            if c.onAir, !c.isProcess, let uid = c.deviceUID, !uid.isEmpty {
                found.append((c.name, uid))
            }
        }
        return found
    }

    /// The sentences as Windows joins them into a longer line: without the
    /// last full stop, which the line supplies.
    static func loopWords(_ loops: [String]) -> String {
        var said = loops.joined(separator: " ")
        while said.hasSuffix(".") { said.removeLast() }
        return said
    }
}
