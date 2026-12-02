// What the presenter hears, at the rate of the card they hear it on.
//
// A port of dropdeck/mixer.py `RateAdapter` (Windows 4.0.0). The microphone and
// the sources are read at the MAIN output's rate and the confidence feed at the
// send's, and a monitor card can be at another rate from both.

import Foundation

/// Audio read at one rate and handed out at another. Never blocks.
///
/// For the monitor card. Read as though the rates matched, a 1000 Hz voice
/// came back at 943 Hz with 37 splices a second as the ring overflowed,
/// measured on Windows. So each member is read at its own rate, exactly as much
/// as the time asks for, and converted here.
///
/// The input taken per block is fixed by the two rates, so the member's own
/// ring sees a steady reader and keeps its fill target. What the converter
/// holds back varies with how its blocks fall, so `held` starts with
/// C.monitorResamplePadSeconds of silence, the most it holds back, and never
/// runs short after that.
///
/// Windows converts with soxr; the Mac uses the same `RTResampler` the
/// programme bus uses for a card at another rate. Its buffers are made here
/// and grown only if a card asks for a bigger block than any before it.
final class RateAdapter {

    let sourceRate: Double
    let rate: Double
    /// The member it reads, so an adapter is never handed to a new member that
    /// happens to reuse the old one's address.
    weak var member: AnyObject?

    private let resampler: RTResampler
    private var owed = 0.0

    private var held: UnsafeMutablePointer<Float>
    private var heldCount: Int
    private var heldCapacity: Int
    private var piece: UnsafeMutablePointer<Float>
    private var pieceCapacity: Int
    private var converted: UnsafeMutablePointer<Float>
    private var convertedCapacity: Int

    /// Blocks the conversion could not fill. Only ever a monitoring fault, and
    /// expected to stay at nought.
    private(set) var short = 0
    /// The block this adapter was last used in. See SourceGroup.
    var lastUsed = 0

    init(sourceRate: Double, rate: Double) {
        self.sourceRate = sourceRate
        self.rate = rate
        resampler = RTResampler(from: sourceRate, to: rate)
        let pad = Int(C.monitorResamplePadSeconds * rate)
        heldCapacity = pad + 16384
        held = .allocate(capacity: heldCapacity * 2)
        held.initialize(repeating: 0, count: heldCapacity * 2)
        heldCount = pad
        pieceCapacity = 8192
        piece = .allocate(capacity: pieceCapacity * 2)
        piece.initialize(repeating: 0, count: pieceCapacity * 2)
        convertedCapacity = 8192
        converted = .allocate(capacity: convertedCapacity * 2)
        converted.initialize(repeating: 0, count: convertedCapacity * 2)
    }

    deinit { held.deallocate(); piece.deallocate(); converted.deallocate() }

    /// One block of `frames` at `rate`, from a member read at `sourceRate` by
    /// `fetch(count, into)`. `out` is overwritten.
    func read(frames: Int, into out: UnsafeMutablePointer<Float>,
              fetch: (Int, UnsafeMutablePointer<Float>) -> Void) {
        guard frames > 0 else { return }
        let exact = Double(frames) * sourceRate / rate + owed
        let take = Int(exact)
        owed = exact - Double(take)
        if take > 0 {
            if take > pieceCapacity {
                piece.deallocate()
                pieceCapacity = take * 2
                piece = .allocate(capacity: pieceCapacity * 2)
            }
            fetch(take, piece)
            // A resampler fed a NaN carries it in its history for good, and
            // every block after it is NaN too.
            for i in 0..<(take * 2) where !piece[i].isFinite {
                piece[i] = piece[i].isNaN ? 0 : (piece[i] > 0 ? 1 : -1)
            }
            let room = Int(Double(take) * rate / sourceRate) + 8
            if room > convertedCapacity {
                converted.deallocate()
                convertedCapacity = room * 2
                converted = .allocate(capacity: convertedCapacity * 2)
            }
            let got = resampler.convert(piece, frames: take, into: converted,
                                        capacity: convertedCapacity)
            if got > 0 {
                if heldCount + got > heldCapacity {
                    let bigger = (heldCount + got) * 2
                    let grown = UnsafeMutablePointer<Float>.allocate(capacity: bigger * 2)
                    grown.update(from: held, count: heldCount * 2)
                    held.deallocate()
                    held = grown
                    heldCapacity = bigger
                }
                (held + heldCount * 2).update(from: converted, count: got * 2)
                heldCount += got
            }
        }
        if heldCount >= frames {
            out.update(from: held, count: frames * 2)
            let left = heldCount - frames
            if left > 0 { memmove(held, held + frames * 2, left * 2 * MemoryLayout<Float>.size) }
            heldCount = left
            return
        }
        out.update(repeating: 0, count: frames * 2)
        if heldCount > 0 { out.update(from: held, count: heldCount * 2) }
        heldCount = 0
        short += 1
    }
}
