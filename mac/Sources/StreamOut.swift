// Streaming to your own station.
//
// It sends everything you can hear: sounds, beds, the running order and,
// unless you turn it off, the microphone. It does NOT send a preview or the
// beep before a track ends, because those are yours and not the listener's.
//
// Encoding and the network run on their own thread, so a bad connection costs
// the stream and never your own audio. That is the right way round and it is
// the whole reason the programme goes through a ring rather than being handed
// to the encoder from the audio callback.
//
// Nothing goes out until you press the key.

import Foundation
import AVFoundation
import AudioToolbox
import Network

/// What a stream can be encoded as, and the one thing every encoder has to do.
///
/// THE FORMAT IS THE SERVER'S CHOICE, NOT OURS. A mount somebody set up years
/// ago expects what it expects, so this build offers every format macOS can
/// really produce rather than the one that was easiest to write.
///
///   AAC in ADTS   native, self framing, what most Icecast and SHOUTcast 2
///                 mounts take, and the default.
///   Opus in Ogg   native encoder, and the Ogg pages are written here. This is
///                 the one Icecast recommends now: better than MP3 at half the
///                 bitrate, and an Ogg mount expects an Ogg stream.
///   WAV           16 bit PCM with a streaming header. Not a broadcast format
///                 and it is not offered as one: it is for a local relay or
///                 for feeding another encoder, and the Preferences window
///                 says exactly that.
///
/// MP3 IS NOT HERE AND CANNOT BE, and it is worth writing down why so nobody
/// spends another evening on it. macOS has no MP3 encoder at any layer. Asked
/// directly, kAudioFormatProperty_Encoders returns nothing for '.mp3' while
/// returning Apple's own encoders for AAC, Opus, FLAC and ALAC, and
/// AVAudioConverter to MP3 is nil at every rate. afconvert lists MP3 because it
/// can READ it. Shipping MP3 out means vendoring LAME, which is a licensing
/// decision and a signed and notarized third party binary inside the bundle,
/// and that is Tony's call rather than something to slip into a release.
protocol StreamEncoder: AnyObject {
    /// How many frames of the CARD's audio to hand over at a time.
    var frameSize: Int { get }
    /// The Content-Type the server is told.
    var mimeType: String { get }
    var isUsable: Bool { get }
    var lastError: String? { get }
    /// Bytes to send once, before any audio. Nil for a self framing format.
    func preamble() -> Data?
    func encode(_ pcm: AVAudioPCMBuffer) -> Data?
}

/// The encoder for one format, or nil when this build cannot make one.
func makeStreamEncoder(format: String, rate: Double, bitrate: Int) -> StreamEncoder? {
    switch format {
    case C.streamFormatOpus: return OggOpusEncoder(rate: rate, bitrate: bitrate)
    case C.streamFormatWAV: return PCMEncoder(rate: rate)
    case C.streamFormatMP3: return MP3Encoder(rate: rate, bitrate: bitrate)
    default: return AACEncoder(rate: rate, bitrate: bitrate)
    }
}

/// AAC low complexity, wrapped in ADTS.
///
/// ADTS is self framing, so a listener can join a stream part way through and
/// there is no container to keep in step. macOS encodes AAC natively, which is
/// why it is the default here.
final class AACEncoder: StreamEncoder {

    private var converter: AVAudioConverter?
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let rate: Double
    private let bitrate: Int
    private(set) var lastError: String?

    /// One AAC frame is always 1024 samples.
    static let frameSize = 1024
    var frameSize: Int { AACEncoder.frameSize }
    var mimeType: String { "audio/aac" }
    func preamble() -> Data? { nil }

    init?(rate: Double, bitrate: Int) {
        self.rate = rate
        self.bitrate = bitrate
        guard let input = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)
        else { return nil }
        var description = AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(AACEncoder.frameSize),
            mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        guard let output = AVAudioFormat(streamDescription: &description) else { return nil }
        inputFormat = input
        outputFormat = output
        guard let c = AVAudioConverter(from: input, to: output) else { return nil }
        c.bitRate = bitrate * 1000
        converter = c
    }

    /// Sample rate index, as ADTS writes it.
    private static let rateIndex: [Double: UInt8] = [
        96000: 0, 88200: 1, 64000: 2, 48000: 3, 44100: 4, 32000: 5,
        24000: 6, 22050: 7, 16000: 8, 12000: 9, 11025: 10, 8000: 11,
    ]

    var isUsable: Bool { AACEncoder.rateIndex[rate] != nil && converter != nil }

    /// Encode one buffer and return the ADTS framed bytes, or nil when the
    /// encoder wanted more input before it could say anything.
    func encode(_ pcm: AVAudioPCMBuffer) -> Data? {
        guard let converter, let index = AACEncoder.rateIndex[rate] else { return nil }
        let compressed = AVAudioCompressedBuffer(
            format: outputFormat, packetCapacity: 8,
            maximumPacketSize: converter.maximumOutputPacketSize)

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: compressed, error: &error) { _, statusOut in
            if supplied {
                statusOut.pointee = .noDataNow
                return nil
            }
            supplied = true
            statusOut.pointee = .haveData
            return pcm
        }
        if let error {
            lastError = error.localizedDescription
            return nil
        }
        guard status != .error, compressed.packetCount > 0,
              let descriptions = compressed.packetDescriptions else { return nil }

        var out = Data()
        let base = compressed.data.assumingMemoryBound(to: UInt8.self)
        for i in 0..<Int(compressed.packetCount) {
            let d = descriptions[i]
            let length = Int(d.mDataByteSize)
            guard length > 0 else { continue }
            out.append(contentsOf: AACEncoder.adtsHeader(payload: length, rateIndex: index))
            out.append(base + Int(d.mStartOffset), count: length)
        }
        return out.isEmpty ? nil : out
    }

    /// Seven bytes, no CRC. Written out rather than pulled from a library so
    /// there is one place to look when a player refuses the stream.
    static func adtsHeader(payload: Int, rateIndex: UInt8,
                           channels: UInt8 = 2) -> [UInt8] {
        let total = payload + 7
        var h = [UInt8](repeating: 0, count: 7)
        h[0] = 0xFF
        // MPEG-4, layer 00, no CRC.
        h[1] = 0xF1
        // Profile is object type minus one; AAC-LC is object type 2, so 01.
        h[2] = (0x01 << 6) | ((rateIndex & 0x0F) << 2) | ((channels >> 2) & 0x01)
        h[3] = UInt8((channels & 0x03) << 6) | UInt8((total >> 11) & 0x03)
        h[4] = UInt8((total >> 3) & 0xFF)
        h[5] = UInt8((total & 0x07) << 5) | 0x1F
        h[6] = 0xFC
        return h
    }
}

// ------------------------------------------------------------------- Ogg ---

/// Ogg pages, written here because macOS cannot write one.
///
/// Apple encodes Opus natively and then has nowhere to put it: afconvert
/// produces a zero byte file for an Ogg output, measured. The container is 27
/// bytes of header, a lacing table and a CRC, so it is written rather than
/// vendored. One packet per page, which is what every live Opus encoder does
/// and what keeps a listener joining part way through in sync.
struct OggStream {

    let serial: UInt32
    private var sequence: UInt32 = 0

    init(serial: UInt32 = UInt32.random(in: 1...UInt32.max)) { self.serial = serial }

    /// The Ogg variant: polynomial 0x04c11db7, no reflection, no final xor.
    /// Not the CRC32 in zlib, and a stream with the wrong one is refused by
    /// every player with no useful message.
    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var r = UInt32(i) << 24
            for _ in 0..<8 {
                r = (r & 0x8000_0000) != 0 ? (r << 1) ^ 0x04c1_1db7 : (r << 1)
            }
            table[i] = r
        }
        return table
    }()

    static func crc(_ bytes: [UInt8]) -> UInt32 {
        var r: UInt32 = 0
        for b in bytes { r = (r << 8) ^ crcTable[Int(((r >> 24) & 0xFF) ^ UInt32(b))] }
        return r
    }

    /// One packet in one page. Every packet this app writes is far below the
    /// 255 by 255 a single page can carry.
    mutating func page(_ packet: [UInt8], granule: Int64,
                       bos: Bool = false, eos: Bool = false) -> Data {
        var lacing: [UInt8] = []
        var left = packet.count
        while left >= 255 { lacing.append(255); left -= 255 }
        lacing.append(UInt8(left))

        var page: [UInt8] = Array("OggS".utf8)
        page.append(0)                                        // version
        page.append((bos ? 0x02 : 0) | (eos ? 0x04 : 0))      // header type
        withUnsafeBytes(of: granule.littleEndian) { page.append(contentsOf: $0) }
        withUnsafeBytes(of: serial.littleEndian) { page.append(contentsOf: $0) }
        withUnsafeBytes(of: sequence.littleEndian) { page.append(contentsOf: $0) }
        let crcAt = page.count
        page.append(contentsOf: [0, 0, 0, 0])                 // CRC, filled below
        page.append(UInt8(lacing.count))
        page.append(contentsOf: lacing)
        page.append(contentsOf: packet)
        withUnsafeBytes(of: OggStream.crc(page).littleEndian) { bytes in
            for (i, b) in bytes.enumerated() { page[crcAt + i] = b }
        }
        sequence &+= 1
        return Data(page)
    }
}

/// Opus in Ogg, as RFC 7845 lays it out.
///
/// Opus only ever runs at 48 kHz, so a 44.1 kHz card is resampled by the same
/// converter that encodes. The granule position is counted in 48 kHz samples
/// whatever the card is doing, which is the part that is easy to get wrong and
/// which makes a stream that plays at the wrong speed.
final class OggOpusEncoder: StreamEncoder {

    /// Twenty milliseconds at 48 kHz, the ordinary Opus frame.
    private static let opusFrames = 960
    private static let opusRate = 48000.0
    /// libopus always throws away this much at the start.
    private static let preSkip: UInt16 = 312

    private var converter: AVAudioConverter?
    private let outputFormat: AVAudioFormat
    private let cardRate: Double
    private var ogg = OggStream()
    private var granule: Int64 = Int64(OggOpusEncoder.preSkip)
    private(set) var lastError: String?

    /// Fed at the card's rate, so a 44.1 kHz card hands over a little more than
    /// twenty milliseconds each time and the converter sorts it out.
    var frameSize: Int {
        Int(((Double(OggOpusEncoder.opusFrames) / OggOpusEncoder.opusRate) * cardRate).rounded())
    }
    var mimeType: String { "audio/ogg" }
    var isUsable: Bool { converter != nil }

    init?(rate: Double, bitrate: Int) {
        cardRate = rate
        guard let input = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)
        else { return nil }
        var description = AudioStreamBasicDescription(
            mSampleRate: OggOpusEncoder.opusRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(OggOpusEncoder.opusFrames),
            mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        guard let output = AVAudioFormat(streamDescription: &description) else { return nil }
        outputFormat = output
        guard let c = AVAudioConverter(from: input, to: output) else { return nil }
        // Opus tops out well below the AAC list; asking for 320 gets 256 and a
        // stream nobody needed that much of.
        c.bitRate = min(256, max(32, bitrate)) * 1000
        converter = c
    }

    /// The two header pages every Ogg Opus stream begins with.
    func preamble() -> Data? {
        var head: [UInt8] = Array("OpusHead".utf8)
        head.append(1)                                        // version
        head.append(2)                                        // channels
        withUnsafeBytes(of: OggOpusEncoder.preSkip.littleEndian) { head.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(cardRate).littleEndian) { head.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(0).littleEndian) { head.append(contentsOf: $0) }
        head.append(0)                                        // mapping family

        var tags: [UInt8] = Array("OpusTags".utf8)
        let vendor = Array("\(C.appName) \(C.appVersion)".utf8)
        withUnsafeBytes(of: UInt32(vendor.count).littleEndian) { tags.append(contentsOf: $0) }
        tags.append(contentsOf: vendor)
        withUnsafeBytes(of: UInt32(0).littleEndian) { tags.append(contentsOf: $0) }

        var out = ogg.page(head, granule: 0, bos: true)
        out.append(ogg.page(tags, granule: 0))
        return out
    }

    func encode(_ pcm: AVAudioPCMBuffer) -> Data? {
        guard let converter else { return nil }
        let compressed = AVAudioCompressedBuffer(
            format: outputFormat, packetCapacity: 8,
            maximumPacketSize: converter.maximumOutputPacketSize)

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: compressed, error: &error) { _, statusOut in
            if supplied {
                statusOut.pointee = .noDataNow
                return nil
            }
            supplied = true
            statusOut.pointee = .haveData
            return pcm
        }
        if let error {
            lastError = error.localizedDescription
            return nil
        }
        guard status != .error, compressed.packetCount > 0,
              let descriptions = compressed.packetDescriptions else { return nil }

        var out = Data()
        let base = compressed.data.assumingMemoryBound(to: UInt8.self)
        for i in 0..<Int(compressed.packetCount) {
            let d = descriptions[i]
            let length = Int(d.mDataByteSize)
            guard length > 0 else { continue }
            var packet = [UInt8](repeating: 0, count: length)
            packet.withUnsafeMutableBytes { raw in
                raw.baseAddress!.copyMemory(from: base + Int(d.mStartOffset), byteCount: length)
            }
            granule += Int64(OggOpusEncoder.opusFrames)
            out.append(ogg.page(packet, granule: granule))
        }
        return out.isEmpty ? nil : out
    }
}

/// MP3, through LAME.
///
/// **macOS has no MP3 encoder**, so this is the one format in the app that
/// comes from somewhere else. LAME is dynamically linked and lives in
/// Contents/Frameworks as its own file, which is what keeps its LGPL and this
/// app's MIT apart; `vendor/README.md` is the whole reasoning and
/// `vendor/build-lame.sh` reproduces the library from published source.
///
/// It is worth having. A great many Icecast mounts and every SHOUTcast v1
/// server want MP3, and a soundboard that cannot send it is one some people
/// cannot use.
///
/// MP3 frames are self framing, like ADTS and unlike Ogg, so there is no
/// container and a listener can join part way through.
final class MP3Encoder: StreamEncoder {

    private var lame: OpaquePointer?
    private let rate: Double
    private(set) var lastError: String?

    /// LAME's own advice for the output buffer: 1.25 times the input plus a
    /// slack of 7200, which is enough for any frame it can emit.
    private var mp3Buffer: [UInt8]

    /// A comfortable lump. Nothing about MP3 requires a particular size, and
    /// LAME keeps whatever it cannot make a frame out of yet.
    var frameSize: Int { 1152 }
    var mimeType: String { "audio/mpeg" }
    var isUsable: Bool { lame != nil }
    func preamble() -> Data? { nil }

    /// The sample rates MPEG-1 and MPEG-2 layer III actually have. A card
    /// running at something else is resampled by LAME itself, which is what
    /// `lame_set_out_samplerate` at zero asks it to decide.
    static let supportedRates: Set<Double> = [
        48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000,
    ]

    /// `forFile` is the one difference between a stream and a recording.
    ///
    /// A file gets LAME's Info tag, the frame at the very start that carries
    /// the length and the encoder delay so a player seeks accurately and does
    /// not play the padding. Writing it means going back to the beginning
    /// afterwards, which a file allows and a socket does not, so a STREAM
    /// leaves it off: with it on, the blank placeholder frame goes out as the
    /// first thing a listener hears and some players report a zero length
    /// track and refuse to start.
    init?(rate: Double, bitrate: Int, forFile: Bool = false) {
        self.rate = rate
        mp3Buffer = [UInt8](repeating: 0, count: Int(Double(1152) * 1.25) + 7200)
        guard let flags = lame_init() else { return nil }
        lame_set_in_samplerate(flags, Int32(rate))
        lame_set_num_channels(flags, 2)
        lame_set_brate(flags, Int32(min(320, max(32, bitrate))))
        lame_set_mode(flags, JOINT_STEREO)
        // 2 is LAME's "near best quality, not too slow". 0 is slower for a
        // difference nobody hears on a stream, and 5 is audibly worse.
        lame_set_quality(flags, 2)
        lame_set_bWriteVbrTag(flags, forFile ? 1 : 0)
        guard lame_init_params(flags) >= 0 else {
            lame_close(flags)
            return nil
        }
        lame = flags
    }

    /// The Info tag frame, once everything has been encoded and flushed. It is
    /// exactly the same size as the placeholder LAME put at the start of the
    /// file, so it is written over it rather than inserted.
    func infoTagFrame() -> Data? {
        guard let lame else { return nil }
        var tag = [UInt8](repeating: 0, count: 16384)
        let written = tag.withUnsafeMutableBufferPointer { buffer in
            lame_get_lametag_frame(lame, buffer.baseAddress, buffer.count)
        }
        guard written > 0, written <= tag.count else { return nil }
        return Data(tag[0..<written])
    }

    deinit {
        if let lame { lame_close(lame) }
    }

    func encode(_ pcm: AVAudioPCMBuffer) -> Data? {
        guard let lame, let channels = pcm.floatChannelData else { return nil }
        let frames = Int(pcm.frameLength)
        guard frames > 0 else { return nil }

        let needed = Int(Double(frames) * 1.25) + 7200
        if mp3Buffer.count < needed { mp3Buffer = [UInt8](repeating: 0, count: needed) }

        // THE SCALE MATTERS AND LAME HAS TWO OF THEM. The `ieee_float` entry
        // points take plus or minus ONE, which is what the mixer works in;
        // `lame_encode_buffer_float`, one letter away in the header, takes plus
        // or minus 32768. Feeding the second scale to the first multiplies
        // everything by 32768 and ships a stream that is nothing but clipping,
        // and it still decodes as a perfectly valid MP3, so only listening to
        // it, or the round trip check in the self test, catches it.
        //
        // The planar form is used rather than the interleaved one because the
        // mixer's buffer is already two separate channels, so there is nothing
        // to copy.
        let written = mp3Buffer.withUnsafeMutableBufferPointer { output in
            lame_encode_buffer_ieee_float(
                lame, channels[0], channels[1], Int32(frames),
                output.baseAddress, Int32(output.count))
        }
        if written < 0 {
            lastError = written == -1 ? "the MP3 buffer was too small"
                                      : "LAME refused the audio (\(written))"
            return nil
        }
        guard written > 0 else { return nil }   // it wanted more before a frame
        return Data(mp3Buffer[0..<Int(written)])
    }

    /// Whatever LAME is still holding. A stream that stops mid frame leaves a
    /// fragment on the wire, which players cope with, but flushing is free.
    func flush() -> Data? {
        guard let lame else { return nil }
        let written = mp3Buffer.withUnsafeMutableBufferPointer { output in
            lame_encode_flush(lame, output.baseAddress, Int32(output.count))
        }
        guard written > 0 else { return nil }
        return Data(mp3Buffer[0..<Int(written)])
    }
}

/// Sixteen bit PCM, with a WAV header that never ends.
///
/// Honest about what it is: the sizes in the header are the streaming
/// convention of "unknown", so a player takes it as a stream rather than a
/// file, and a listener who joins part way through gets no header at all and
/// hears nothing. That is a property of PCM over HTTP and not something this
/// can fix, which is why Preferences says it is for a relay or for feeding
/// another encoder rather than for an audience.
final class PCMEncoder: StreamEncoder {

    private let rate: Double
    private(set) var lastError: String?

    var frameSize: Int { 2048 }
    var mimeType: String { "audio/wav" }
    var isUsable: Bool { rate > 0 }

    init(rate: Double) { self.rate = rate }

    func preamble() -> Data? {
        let bytesPerSecond = UInt32(rate) * 4
        var h: [UInt8] = Array("RIFF".utf8)
        // "Unknown length", which is what every streaming WAV writes.
        withUnsafeBytes(of: UInt32.max.littleEndian) { h.append(contentsOf: $0) }
        h.append(contentsOf: Array("WAVEfmt ".utf8))
        withUnsafeBytes(of: UInt32(16).littleEndian) { h.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { h.append(contentsOf: $0) }   // PCM
        withUnsafeBytes(of: UInt16(2).littleEndian) { h.append(contentsOf: $0) }   // channels
        withUnsafeBytes(of: UInt32(rate).littleEndian) { h.append(contentsOf: $0) }
        withUnsafeBytes(of: bytesPerSecond.littleEndian) { h.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(4).littleEndian) { h.append(contentsOf: $0) }   // block align
        withUnsafeBytes(of: UInt16(16).littleEndian) { h.append(contentsOf: $0) }  // bits
        h.append(contentsOf: Array("data".utf8))
        withUnsafeBytes(of: UInt32.max.littleEndian) { h.append(contentsOf: $0) }
        return Data(h)
    }

    func encode(_ pcm: AVAudioPCMBuffer) -> Data? {
        guard let channels = pcm.floatChannelData else { return nil }
        let frames = Int(pcm.frameLength)
        guard frames > 0 else { return nil }
        var out = [Int16](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            // Clamped, because a float that has crept above one wraps round to
            // full scale the other way and puts a bang on the air.
            out[i * 2] = Int16(max(-32768, min(32767, (channels[0][i] * 32767).rounded())))
            out[i * 2 + 1] = Int16(max(-32768, min(32767, (channels[1][i] * 32767).rounded())))
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

// ---------------------------------------------------------- what it is doing ---

enum StreamState: String {
    case off, connecting, live, retrying, failed
    var spoken: String {
        switch self {
        case .off: return "Off air"
        case .connecting: return "Connecting to the server"
        case .live: return "On air"
        case .retrying: return "Off air, trying again"
        case .failed: return "Could not go on air"
        }
    }
}

struct StreamSettings {
    var server = C.streamServerIcecast
    var host = ""
    var port = 8000
    var mount = "/live"
    var user = "source"
    var password = ""
    var format = C.defaultStreamFormat
    var bitrate = C.defaultStreamBitrate
    var name = ""
    var description = ""
    var genre = ""
    var url = ""
    var isPublic = false
    var sendMic = true
    var sendTitles = true
    var statsURL = ""
}

/// The encoder and the socket, on their own thread.
final class Streamer {

    private(set) var state: StreamState = .off
    private(set) var detail: String = ""
    private(set) var startedAt: Date?
    private(set) var reconnects = 0
    private(set) var droppedBlocks = 0
    private(set) var behindSeconds: Double = 0

    var settings = StreamSettings()
    /// Told when the state changes, so the window can speak it and relabel a
    /// menu. Always called on the main queue.
    var onState: ((StreamState, String) -> Void)?
    /// Told, on the main queue, when the stream falls behind or loses audio
    /// (Windows 4.0.1, `on_trouble`). One sentence.
    var onSay: ((String) -> Void)?

    private var bus: AirBus?
    private weak var group: MixerGroup?
    private var thread: Thread?
    private var stopping = false
    private let lock = NSLock()
    private var connection: NWConnection?
    private var connected = false
    private var currentTitle = ""
    /// Which run a worker thread belongs to. A worker from a run that has
    /// been stopped, or replaced by a new Option Shift B, may not change the
    /// state (M6): it used to be able to say ON AIR after the go live key had
    /// taken the show off.
    private(set) var generation = 0
    /// Connection attempts in this run, the first being 1.
    private(set) var attempts = 0
    /// Encoded audio that really went out, across every connection of this
    /// run. Not the handshake and not the Ogg or WAV preamble.
    private(set) var mediaBytes = 0
    private(set) var liveSince: Date?

    var isOn: Bool {
        lock.lock(); defer { lock.unlock() }
        return state != .off && state != .failed
    }

    var elapsed: Double { startedAt.map { -$0.timeIntervalSinceNow } ?? 0 }

    // -------------------------------------------------------------- going on ---

    @discardableResult
    func start(group: MixerGroup, settings: StreamSettings) -> Bool {
        guard !isOn else { return true }
        guard !settings.host.isEmpty else {
            set(.failed, "there is no server set up yet")
            return false
        }
        self.settings = settings
        let rate = group.sampleRate
        guard makeStreamEncoder(format: settings.format, rate: rate,
                                bitrate: settings.bitrate)?.isUsable == true else {
            set(.failed, "this sound card's rate cannot be encoded as "
                         + (C.streamFormatLabels[settings.format] ?? settings.format))
            return false
        }

        let bus = AirBus(sampleRate: rate, cut: true)
        self.bus = bus
        self.group = group
        group.addAirBus(bus)

        lock.lock()
        stopping = false
        generation += 1
        let run = generation
        attempts = 0
        mediaBytes = 0
        liveSince = nil
        lock.unlock()
        reconnects = 0
        droppedBlocks = 0
        startedAt = Date()
        applyState(.connecting, settings.host, generation: run)

        let t = Thread { [weak self] in self?.run(rate: rate, generation: run) }
        t.name = "dropdeck-stream"
        // The thread that sends the show. It had no QoS at all, which under
        // load is the lowest a thread can be scheduled at (Windows 4.0.1).
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
        return true
    }

    func stop(group: MixerGroup) {
        lock.lock()
        stopping = true
        let open = connection
        connection = nil
        lock.unlock()
        open?.cancel()
        if let bus { group.removeAirBus(bus) }
        bus = nil
        thread = nil
        startedAt = nil
        liveSince = nil
        connected = false
        applyState(.off, "")
    }

    private func set(_ newState: StreamState, _ newDetail: String) {
        applyState(newState, newDetail)
    }

    /// Change the state, and tell the window, unless nothing changed.
    ///
    /// **An unchanged state and detail are not said again** (M13). Every
    /// retry used to be spoken, "Off air, trying again" and the same reason,
    /// all night. And a worker from a run that has been stopped or replaced
    /// changes nothing at all (M6). Returns whether the window was told, for
    /// the checks.
    @discardableResult
    func applyState(_ newState: StreamState, _ newDetail: String,
                    generation run: Int? = nil) -> Bool {
        lock.lock()
        if let run, run != generation || stopping {
            lock.unlock()
            return false
        }
        if state == newState && detail == newDetail {
            lock.unlock()
            return false
        }
        state = newState
        detail = newDetail
        lock.unlock()
        let s = newState, d = newDetail
        DispatchQueue.main.async { [weak self] in self?.onState?(s, d) }
        return true
    }

    /// Whether this worker's run is still the one that counts.
    private func current(_ run: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return run == generation && !stopping
    }

    /// A run that ended itself, on a refusal or on silence, lets go of the
    /// programme bus, which Option Shift B would otherwise leave being filled for
    /// nobody until the app quits.
    private func releaseAfterFailure(_ run: Int, bus used: AirBus) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // The bus THIS run used, whatever has happened since: an Option
            // Shift B straight after the failure has already made a new one.
            self.group?.removeAirBus(used)
            if self.bus === used { self.bus = nil }
        }
    }

    private func dropConnection() {
        lock.lock()
        let open = connection
        connection = nil
        lock.unlock()
        open?.cancel()
        connected = false
    }

    // ------------------------------------------------------------ the thread ---

    private func run(rate: Double, generation run: Int) {
        guard let bus, let encoder = makeStreamEncoder(format: settings.format, rate: rate,
                                                       bitrate: settings.bitrate)
        else { return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)
        else { return }

        let chunk = encoder.frameSize
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format,
                                         frameCapacity: AVAudioFrameCount(chunk))
        else { return }
        var interleaved = [Float](repeating: 0, count: chunk * 2)
        // The on air sound, this stream's own. See OnAirSound.swift.
        let onAir = ProgramChain(samplerate: rate, maxFrames: chunk)

        var backoff = 1.0
        var lastAudio = ProcessInfo.processInfo.systemUptime
        var failed = false
        // Behind and losing audio, said as they happen (Windows 4.0.1).
        var watch = BehindWatch()

        /// One failure, decided: stop for good, or wait and go round again.
        /// Returns false when the run is over.
        func survive(_ fault: StreamFault) -> Bool {
            dropConnection()
            lock.lock(); let tries = attempts; lock.unlock()
            if Retry.isFatal(fault, attempts: tries) {
                applyState(.failed, fault.said, generation: run)
                failed = true
                return false
            }
            reconnects += 1
            applyState(.retrying, fault.said, generation: run)
            var waited = 0.0
            while waited < backoff && current(run) {
                Thread.sleep(forTimeInterval: 0.1)
                waited += 0.1
            }
            backoff = min(15.0, backoff * 2)
            return true
        }

        while current(run) {
            if !connected {
                lock.lock(); attempts += 1; lock.unlock()
                if let fault = connect() {
                    if survive(fault) { continue }
                    break
                }
                guard current(run) else { break }
                connected = true
                backoff = 1.0
                // Ogg and WAV both begin with bytes that are not audio, and
                // a reconnect is a new request body, so they go again. AAC
                // is self framing and has none.
                if let preamble = encoder.preamble(), !send(preamble) {
                    if survive(.dropped("the connection dropped")) { continue }
                    break
                }
                applyState(.live, settings.host, generation: run)
                liveSince = Date()
                lastAudio = ProcessInfo.processInfo.systemUptime
                watch.connected(dropped: bus.dropped)
                // Whatever is playing, again on every new connection: a
                // server that dropped us has forgotten the title too.
                lock.lock(); let title = currentTitle; lock.unlock()
                if !title.isEmpty { pushMetadata(title) }
            }

            let ready = bus.available()
            behindSeconds = Double(ready) / rate
            if ready < chunk {
                Thread.sleep(forTimeInterval: C.streamPollSeconds)
                let idle = ProcessInfo.processInfo.systemUptime - lastAudio
                lock.lock(); let sent = mediaBytes; lock.unlock()
                if let fault = SilenceWatch.fault(idle: idle, mediaBytes: sent) {
                    lastAudio = ProcessInfo.processInfo.systemUptime
                    if survive(fault) { continue }
                    break
                }
                continue
            }
            lastAudio = ProcessInfo.processInfo.systemUptime
            // No time measured on this stream, so a stream that is behind is
            // put down to the connection, exactly as Windows' Icecast one is.
            for said in watch.watch(waiting: behindSeconds, now: lastAudio, work: 0, net: 0,
                                    shed: 0, dropped: bus.dropped) {
                DispatchQueue.main.async { [weak self] in self?.onSay?(said) }
            }

            interleaved.withUnsafeMutableBufferPointer { raw in
                bus.read(frames: chunk, into: raw.baseAddress!)
                onAir.process(raw.baseAddress!, frames: chunk)
                pcm.frameLength = AVAudioFrameCount(chunk)
                guard let channels = pcm.floatChannelData else { return }
                for i in 0..<chunk {
                    channels[0][i] = raw[i * 2]
                    channels[1][i] = raw[i * 2 + 1]
                }
            }
            guard let packet = encoder.encode(pcm) else { continue }
            if send(packet) {
                lock.lock(); mediaBytes += packet.count; lock.unlock()
            } else {
                // A drop, not a refusal: straight back round to reconnect.
                dropConnection()
                reconnects += 1
                applyState(.retrying, "the connection dropped", generation: run)
            }
        }
        dropConnection()
        if failed { releaseAfterFailure(run, bus: bus) }
    }

    // ------------------------------------------------------------ the socket ---

    /// One attempt at the source connection. Nil when the server took it,
    /// otherwise what went wrong, sorted for `Retry`.
    private func connect() -> StreamFault? {
        let host = NWEndpoint.Host(settings.host)
        guard settings.port > 0, let port = NWEndpoint.Port(rawValue: UInt16(clamping: settings.port))
        else {
            return .refused("that port number is not valid")
        }
        let connection = NWConnection(host: host, port: port, using: .tcp)
        lock.lock(); self.connection = connection; lock.unlock()

        let ready = DispatchSemaphore(value: 0)
        let settle = NSLock()
        var settled = false
        var failure: StreamFault?
        let named = settings.host
        func finish(_ fault: StreamFault?) {
            settle.lock()
            if !settled { settled = true; failure = fault; ready.signal() }
            settle.unlock()
        }
        func sorted(_ error: NWError) -> StreamFault {
            if case .dns = error {
                return .notFound("could not find \(named). Check the server address")
            }
            return .dropped("the server could not be reached")
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(nil)
            // Waiting is an answer (M2): a name that will not resolve or a
            // port nothing listens on leaves the connection WAITING, and this
            // used to sit out the whole eight seconds for it.
            case .waiting(let error): finish(sorted(error))
            case .failed(let error): finish(sorted(error))
            case .cancelled: finish(.dropped("the server could not be reached"))
            default: break
            }
        }
        connection.start(queue: DispatchQueue.global(qos: .userInitiated))
        if ready.wait(timeout: .now() + 8) == .timedOut {
            dropConnection()
            return .dropped("the server did not answer")
        }
        settle.lock(); let why = failure; settle.unlock()
        if let why {
            dropConnection()
            return why
        }

        guard send(Data(handshake().utf8)) else {
            dropConnection()
            return .dropped("the server would not take the connection")
        }

        // Icecast answers a PUT with a status line. SHOUTcast answers "OK2".
        // Either way, silence for a moment means it took it: a source that
        // insists on a reply before sending would hang on a harbor that sends
        // none.
        let answer = readAnswer(timeout: 3.0)
        if let answer, let fault = Streamer.fault(answer: answer) {
            dropConnection()
            return fault
        }
        return nil
    }

    /// What the server's answer to the source request means, or nil when it
    /// took it. `connect()` asks this and nothing else, so the checks can
    /// hold the real mapping.
    ///
    /// **A 403 is NOT a refusal on any attempt** (audit 1, finding 1). It is
    /// what Icecast says while it still holds the last connection on the
    /// mount, for its source timeout of about ten seconds, which is exactly
    /// where a reconnect after a Wi-Fi blip lands. Windows' `_explain` calls it
    /// "the server refused the mount point, which usually means something else
    /// is already connected to it" and `streamout.REFUSED` does not contain
    /// that sentence, so Windows retries it; the Mac ended the show instead.
    /// A password and a missing mount point stay fatal, as they are there.
    static func fault(answer: String) -> StreamFault? {
        guard !answer.isEmpty else { return nil }
        let head = answer.split(separator: "\r\n").first.map(String.init) ?? answer
        let low = head.lowercased()
        if head.contains("401") || low.contains("unauthor") {
            return .refused("the server refused the password")
        }
        if head.contains("403") || low.contains("forbidden") || low.contains("in use") {
            return .dropped("the server refused the mount point")
        }
        if head.contains("404") {
            return .refused("the server has no such mount point")
        }
        return nil
    }

    /// Prove the settings before the show rather than during it: connect,
    /// send the source handshake, read what the server says, and disconnect.
    /// No audio is ever sent, and the streamer's own state is not touched, so
    /// this is safe to run while another station is on air. Blocking; call it
    /// off the main thread.
    static func testConnection(_ settings: StreamSettings) -> String {
        guard !settings.host.isEmpty else { return "There is no server address to test." }
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: settings.port)), settings.port > 0
        else { return "That port number is not valid." }
        let probe = Streamer()
        probe.settings = settings
        let connection = NWConnection(host: NWEndpoint.Host(settings.host), port: port, using: .tcp)
        probe.connection = connection
        defer { connection.cancel(); probe.connection = nil }

        let ready = DispatchSemaphore(value: 0)
        var reached = false
        var why = ""
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: reached = true; ready.signal()
            case .failed(let error): why = error.localizedDescription; ready.signal()
            case .cancelled: ready.signal()
            default: break
            }
        }
        connection.start(queue: DispatchQueue.global(qos: .userInitiated))
        let where_ = "\(settings.host), port \(settings.port)"
        if ready.wait(timeout: .now() + 8) == .timedOut {
            return "Nothing answered at \(where_) within eight seconds. Check the address and the port."
        }
        guard reached else {
            return "Could not reach \(where_). \(why.isEmpty ? "The connection was refused." : why)"
        }
        guard probe.send(Data(probe.handshake().utf8)) else {
            return "Connected to \(where_), but the server closed the connection before it would take a source."
        }
        let answer = probe.readAnswer(timeout: 3.0) ?? ""
        let head = answer.split(separator: "\r\n").first.map(String.init) ?? answer
        let mount = settings.mount.hasPrefix("/") ? settings.mount : "/" + settings.mount
        if head.contains("401") || head.lowercased().contains("unauthor") {
            return "\(where_) answered, and refused the password. That is the source password it wants, "
                 + "not the listener one, and the user name is almost always source. It said: \(head)"
        }
        if head.contains("403") {
            return "\(where_) answered, and refused the mount point \(mount). It said: \(head)"
        }
        if head.contains("404") {
            return "\(where_) has no mount point called \(mount). It said: \(head)"
        }
        if head.contains("200") || head.uppercased().hasPrefix("OK") || head.contains("100") {
            return "Good. \(where_) took the connection for \(mount) and is ready for a source. "
                 + "It said: \(head). Nothing was broadcast, and the connection is closed again."
        }
        if head.isEmpty {
            return "\(where_) took the connection for \(mount) and said nothing, which is what a "
                 + "Liquidsoap harbor does until audio arrives. That is a pass. Nothing was broadcast."
        }
        return "\(where_) answered with something unexpected: \(head)"
    }

    private func handshake() -> String {
        let credentials = "\(settings.user):\(settings.password)"
        let auth = Data(credentials.utf8).base64EncodedString()
        let mount = settings.mount.hasPrefix("/") ? settings.mount : "/" + settings.mount
        // The server is told what is really coming. Getting this wrong is how a
        // mount ends up serving Opus as audio/aac and every player refusing it.
        let mime = makeStreamEncoder(format: settings.format, rate: C.defaultSampleRate,
                                     bitrate: settings.bitrate)?.mimeType ?? "audio/aac"

        if settings.server == C.streamServerShoutcast {
            // SHOUTcast's own source verb, which predates HTTP PUT.
            var lines = ["SOURCE \(mount) HTTP/1.0",
                         "Authorization: Basic \(auth)",
                         "User-Agent: \(C.appName)/\(C.appVersion)",
                         "Content-Type: \(mime)",
                         "icy-name: \(settings.name)",
                         "icy-genre: \(settings.genre)",
                         "icy-br: \(settings.bitrate)",
                         "icy-pub: \(settings.isPublic ? 1 : 0)"]
            if !settings.url.isEmpty { lines.append("icy-url: \(settings.url)") }
            return lines.joined(separator: "\r\n") + "\r\n\r\n"
        }

        var lines = ["PUT \(mount) HTTP/1.1",
                     "Host: \(settings.host):\(settings.port)",
                     "Authorization: Basic \(auth)",
                     "User-Agent: \(C.appName)/\(C.appVersion)",
                     "Content-Type: \(mime)",
                     "Ice-Public: \(settings.isPublic ? 1 : 0)",
                     "Ice-Name: \(settings.name)",
                     "Ice-Description: \(settings.description)",
                     "Ice-Genre: \(settings.genre)",
                     "Ice-Audio-Info: bitrate=\(settings.bitrate)",
                     "Expect: 100-continue"]
        if !settings.url.isEmpty { lines.append("Ice-URL: \(settings.url)") }
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    @discardableResult
    private func send(_ data: Data) -> Bool {
        lock.lock(); let connection = self.connection; lock.unlock()
        guard let connection else { return false }
        let done = DispatchSemaphore(value: 0)
        var ok = true
        connection.send(content: data, completion: .contentProcessed { error in
            if error != nil { ok = false }
            done.signal()
        })
        // A send that does not complete in five seconds is a receiver whose
        // window has closed for far too long to be a pause.
        if done.wait(timeout: .now() + 5) == .timedOut { return false }
        return ok
    }

    private func readAnswer(timeout: Double) -> String? {
        lock.lock(); let connection = self.connection; lock.unlock()
        guard let connection else { return nil }
        let done = DispatchSemaphore(value: 0)
        var text: String?
        connection.receive(minimumIncompleteLength: 1, maximumLength: 2048) {
            data, _, _, _ in
            if let data, !data.isEmpty { text = String(data: data, encoding: .utf8) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
        return text
    }

    // ------------------------------------------------------------- metadata ---

    /// What is playing, sent to the server's admin door rather than in band.
    /// AAC has nowhere to carry it, which is exactly how Icecast expects it.
    ///
    /// **The window decides whether a title is wanted**, and hands "" when it
    /// is not: `MainWindow.titlesFollowTrack` reads the board's Send what is
    /// playing every time, as Windows' `_push_stream_title` does, so the box
    /// can be changed mid show. The settings snapshot taken at go live used to
    /// decide instead, and could not hear the change. An empty title is held
    /// and never sent, so a reconnect does not put a finished song back.
    ///
    /// Until 3.8.4 nothing called this at all (analysis N1): no title ever left
    /// the Mac once it was live.
    func nowPlaying(_ title: String) {
        lock.lock()
        let changed = title != currentTitle
        currentTitle = title
        lock.unlock()
        guard changed, isOn, !title.isEmpty else { return }
        pushMetadata(title)
    }

    /// Where a title update goes, in Windows' shape for each server
    /// (`streamout.IcecastSink.metadata_url` and `ShoutcastSink.metadata_url`).
    ///
    /// Icecast takes it at /admin/metadata with the source's own password;
    /// SHOUTcast at admin.cgi with the password in the address. Every value is
    /// escaped by hand: URLComponents leaves "&" and "+" alone in a query, so
    /// "Tom & Jerry" would have arrived as "Tom ".
    static func metadataURL(_ settings: StreamSettings, title: String) -> URL? {
        guard !settings.host.isEmpty, !title.isEmpty else { return nil }
        let mount = settings.mount.hasPrefix("/") ? settings.mount : "/" + settings.mount
        let pairs: [(String, String)]
        let path: String
        if settings.server == C.streamServerShoutcast {
            path = "/admin.cgi"
            pairs = [("pass", settings.password), ("mode", "updinfo"), ("song", title)]
        } else {
            path = "/admin/metadata"
            pairs = [("mount", mount), ("mode", "updinfo"), ("song", title),
                     ("charset", "UTF-8")]
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let query = pairs.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&")
        return URL(string: "http://\(settings.host):\(settings.port)\(path)?\(query)")
    }

    private func pushMetadata(_ title: String) {
        guard let url = Streamer.metadataURL(settings, title: title) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("\(C.appName)/\(C.appVersion)", forHTTPHeaderField: "User-Agent")
        if settings.server != C.streamServerShoutcast {
            let credentials = "\(settings.user):\(settings.password)"
            let auth = Data(credentials.utf8).base64EncodedString()
            request.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        }
        // Nothing is done with the answer beyond counting it. A station that
        // refuses a title update is still a station taking the audio, and
        // taking the show off air over a metadata refusal would be absurd.
        URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
            let ok = ((response as? HTTPURLResponse)?.statusCode ?? 0) / 100 == 2
            guard let self else { return }
            self.lock.lock()
            self.titlesSent += 1
            if ok { self.titlesAccepted += 1 }
            self.lock.unlock()
        }.resume()
    }

    /// Title updates sent this session, and how many the server said yes to.
    /// For `--check-titles`, and for anybody asking why a title did not show.
    private(set) var titlesSent = 0
    private(set) var titlesAccepted = 0

    /// The line Command Shift B reads out.
    func statusLine() -> String {
        lock.lock()
        let s = state, d = detail
        lock.unlock()
        guard s != .off else {
            return settings.host.isEmpty
                ? "Off air, and no server is set up yet"
                : "Off air. Option Shift B goes live to \(settings.host)"
        }
        var parts = [s.spoken]
        if s == .live {
            parts.append("for \(formatDuration(elapsed))")
            parts.append("\(settings.bitrate) kbps "
                         + (C.streamFormatLabels[settings.format]?
                             .components(separatedBy: ",").first ?? settings.format.uppercased()))
            // The one thing about a live stream you cannot hear for yourself,
            // because you are still monitoring your own voice either way.
            if !settings.sendMic {
                parts.append("WITHOUT your microphone: Send my microphone is off, "
                             + "on the Microphone page")
            }
            parts.append("to \(settings.host)")
            // **Whether anything has actually left the machine** (W384-17).
            // A duration, a bitrate and a host are all things a stream sending
            // nothing reports just as happily.
            lock.lock(); let sent = mediaBytes; lock.unlock()
            if let nothing = SilenceWatch.nothingYetNote(
                liveFor: liveSince.map { -$0.timeIntervalSinceNow } ?? 0, mediaBytes: sent) {
                parts.append(nothing)
            }
            if let bus, bus.dropped > 0 {
                parts.append("\(bus.dropped) blocks lost, so listeners have heard gaps")
            }
            if behindSeconds > 1.0 {
                parts.append(String(format: "running %.0f seconds behind, "
                                    + "so the connection is not keeping up", behindSeconds))
            }
            if reconnects > 0 { parts.append("reconnected \(reconnects) times") }
        } else if !d.isEmpty {
            parts.append(d)
        }
        return parts.joined(separator: ", ")
    }
}
