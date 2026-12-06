import AudioToolbox
import Foundation

/// ALACSpecificConfig — the 24-byte ALAC "magic cookie", built from the SDP fmtp line
/// `a=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100`
/// (payload type, frameLength, compatibleVersion, bitDepth, pb, mb, kb, numChannels, maxRun,
/// maxFrameBytes, avgBitRate, sampleRate).
public struct ALACConfig: Equatable, Sendable {
    public var frameLength: UInt32 = 352
    public var compatibleVersion: UInt8 = 0
    public var bitDepth: UInt8 = 16
    public var pb: UInt8 = 40
    public var mb: UInt8 = 10
    public var kb: UInt8 = 14
    public var numChannels: UInt8 = 2
    public var maxRun: UInt16 = 255
    public var maxFrameBytes: UInt32 = 0
    public var avgBitRate: UInt32 = 0
    public var sampleRate: UInt32 = 44_100

    public init() {}

    /// Parses the fmtp value (with or without the leading payload type).
    public init?(fmtp: String) {
        var nums = fmtp.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { UInt64($0) }
        if nums.count == 12 { nums.removeFirst() }      // leading payload type
        guard nums.count >= 11 else { return nil }
        frameLength = UInt32(clamping: nums[0])
        compatibleVersion = UInt8(clamping: nums[1])
        bitDepth = UInt8(clamping: nums[2])
        pb = UInt8(clamping: nums[3]); mb = UInt8(clamping: nums[4]); kb = UInt8(clamping: nums[5])
        numChannels = UInt8(clamping: nums[6])
        maxRun = UInt16(clamping: nums[7])
        maxFrameBytes = UInt32(clamping: nums[8])
        avgBitRate = UInt32(clamping: nums[9])
        sampleRate = UInt32(clamping: nums[10])
        guard frameLength > 0, frameLength <= 8192, bitDepth == 16, numChannels >= 1, numChannels <= 2 else { return nil }
    }

    /// Parses a cookie as produced by an AudioToolbox ALAC encoder (bare or wrapped in atoms).
    public init?(cookie: Data) {
        let b = [UInt8](cookie)
        var start = 0
        // Skip 'frma' / 'alac' atom headers if present.
        if b.count >= 48, b[4] == 0x66, b[5] == 0x72, b[6] == 0x6D, b[7] == 0x61 { start = 24 }
        else if b.count >= 36, b[4] == 0x61, b[5] == 0x6C, b[6] == 0x61, b[7] == 0x63 { start = 12 }
        guard b.count >= start + 24 else { return nil }
        func u32(_ o: Int) -> UInt32 { UInt32(b[start + o]) << 24 | UInt32(b[start + o + 1]) << 16 | UInt32(b[start + o + 2]) << 8 | UInt32(b[start + o + 3]) }
        frameLength = u32(0)
        compatibleVersion = b[start + 4]; bitDepth = b[start + 5]
        pb = b[start + 6]; mb = b[start + 7]; kb = b[start + 8]; numChannels = b[start + 9]
        maxRun = UInt16(b[start + 10]) << 8 | UInt16(b[start + 11])
        maxFrameBytes = u32(12); avgBitRate = u32(16); sampleRate = u32(20)
    }

    public var fmtp: String {
        "96 \(frameLength) \(compatibleVersion) \(bitDepth) \(pb) \(mb) \(kb) \(numChannels) \(maxRun) \(maxFrameBytes) \(avgBitRate) \(sampleRate)"
    }

    public var cookie: Data {
        var d = Data()
        func put32(_ v: UInt32) { d.append(contentsOf: [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
        put32(frameLength)
        d.append(contentsOf: [compatibleVersion, bitDepth, pb, mb, kb, numChannels])
        d.append(contentsOf: [UInt8(maxRun >> 8), UInt8(maxRun & 0xFF)])
        put32(maxFrameBytes); put32(avgBitRate); put32(sampleRate)
        return d
    }
}

public enum RAOPCodec: Equatable, Sendable {
    /// `a=rtpmap:96 L16/44100/2`: big-endian signed 16-bit PCM (pyatv / Home Assistant).
    case pcm16BigEndian(channels: Int)
    /// `a=rtpmap:96 AppleLossless` with fmtp.
    case alac(ALACConfig)

    var channels: Int {
        switch self {
        case .pcm16BigEndian(let c): return c
        case .alac(let c): return Int(c.numChannels)
        }
    }

    var framesPerPacket: Int {
        switch self {
        case .pcm16BigEndian: return RAOPPlayout.framesPerPacket
        case .alac(let c): return Int(c.frameLength)
        }
    }
}

public enum DecoderError: Error { case converter(OSStatus) }

/// Decodes one RAOP packet payload into interleaved Int16. Not thread-safe; owned by the stream
/// thread. ALAC "escape" (uncompressed) frames — what owntone / libraop-style senders emit — are
/// unpacked directly (bit-exact, and immune to missing END tags); compressed frames go through an
/// AudioToolbox AudioConverter configured from the fmtp-derived cookie.
public final class RAOPAudioDecoder {
    public let codec: RAOPCodec
    /// Test hook: decode ALAC escape frames with AudioToolbox instead of the direct unpacker.
    public var alwaysUseConverter = false
    private var converter: AudioConverterRef?
    private let feed: UnsafeMutablePointer<PacketFeed>
    public private(set) var compressedPackets = 0
    public private(set) var uncompressedPackets = 0
    public private(set) var errors = 0

    public init(codec: RAOPCodec) throws {
        self.codec = codec
        feed = .allocate(capacity: 1)
        feed.initialize(to: PacketFeed(desc: .allocate(capacity: 1)))
        guard case .alac(let cfg) = codec else { return }
        var input = AudioStreamBasicDescription(
            mSampleRate: Double(cfg.sampleRate), mFormatID: kAudioFormatAppleLossless,
            mFormatFlags: kAppleLosslessFormatFlag_16BitSourceData, mBytesPerPacket: 0,
            mFramesPerPacket: cfg.frameLength, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(cfg.numChannels), mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: Double(cfg.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2 * UInt32(cfg.numChannels), mFramesPerPacket: 1,
            mBytesPerFrame: 2 * UInt32(cfg.numChannels), mChannelsPerFrame: UInt32(cfg.numChannels),
            mBitsPerChannel: 16, mReserved: 0)
        var status = AudioConverterNew(&input, &output, &converter)
        guard status == noErr, let converter else { throw DecoderError.converter(status) }
        let cookie = [UInt8](cfg.cookie)
        status = cookie.withUnsafeBytes {
            AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32($0.count), $0.baseAddress!)
        }
        guard status == noErr else { throw DecoderError.converter(status) }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        feed.pointee.desc.deallocate()
        feed.deinitialize(count: 1)
        feed.deallocate()
    }

    /// Returns the number of frames written to `out` (interleaved, `channels` per frame), or nil.
    public func decode(_ payload: UnsafePointer<UInt8>, count: Int, into out: UnsafeMutablePointer<Int16>, maxFrames: Int) -> Int? {
        switch codec {
        case .pcm16BigEndian(let ch):
            let frames = min(count / (2 * ch), maxFrames)
            for i in 0..<(frames * ch) {
                out[i] = Int16(bitPattern: UInt16(payload[2 * i]) << 8 | UInt16(payload[2 * i + 1]))
            }
            return frames
        case .alac(let cfg):
            if !alwaysUseConverter, let n = decodeEscapeFrame(payload, count: count, cfg: cfg, into: out, maxFrames: maxFrames) {
                uncompressedPackets += 1
                return n
            }
            guard let n = decodeWithConverter(payload, count: count, cfg: cfg, into: out, maxFrames: maxFrames) else {
                errors += 1
                return nil
            }
            compressedPackets += 1
            return n
        }
    }

    // MARK: - Uncompressed ALAC

    private func decodeEscapeFrame(_ p: UnsafePointer<UInt8>, count: Int, cfg: ALACConfig,
                                   into out: UnsafeMutablePointer<Int16>, maxFrames: Int) -> Int? {
        var r = BitReader(p, count: count)
        guard let tag = r.read(3) else { return nil }
        let channels: Int
        switch tag {
        case 0: channels = 1         // ID_SCE
        case 1: channels = 2         // ID_CPE
        default: return nil
        }
        guard channels == Int(cfg.numChannels),
              r.read(4) != nil,                  // element instance tag
              let unused = r.read(12), unused == 0,
              let header = r.read(4) else { return nil }
        let partial = header >> 3, shift = (header >> 1) & 3, escape = header & 1
        guard escape == 1, shift == 0 else { return nil }
        var frames = Int(cfg.frameLength)
        if partial != 0 {
            guard let hi = r.read(16), let lo = r.read(16) else { return nil }
            frames = Int(hi << 16 | lo)
        }
        guard frames > 0, frames <= maxFrames, r.remainingBits >= frames * channels * 16 else { return nil }
        for i in 0..<(frames * channels) {
            out[i] = Int16(bitPattern: UInt16(truncatingIfNeeded: r.read16Unchecked()))
        }
        return frames
    }

    // MARK: - Compressed ALAC via AudioToolbox

    struct PacketFeed {
        var desc: UnsafeMutablePointer<AudioStreamPacketDescription>
        var data: UnsafeRawPointer?
        var size: UInt32 = 0
        var consumed = false
    }

    private static let inputProc: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, outDesc, userData in
        let feed = userData!.assumingMemoryBound(to: PacketFeed.self)
        if feed.pointee.consumed || feed.pointee.data == nil {
            ioPackets.pointee = 0
            return 1 // "no more data" for this call
        }
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: feed.pointee.data)
        ioData.pointee.mBuffers.mDataByteSize = feed.pointee.size
        ioPackets.pointee = 1
        feed.pointee.desc.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: feed.pointee.size)
        outDesc?.pointee = feed.pointee.desc
        feed.pointee.consumed = true
        return noErr
    }

    private func decodeWithConverter(_ p: UnsafePointer<UInt8>, count: Int, cfg: ALACConfig,
                                     into out: UnsafeMutablePointer<Int16>, maxFrames: Int) -> Int? {
        guard let converter else { return nil }
        let channels = Int(cfg.numChannels)
        feed.pointee.data = UnsafeRawPointer(p)
        feed.pointee.size = UInt32(count)
        feed.pointee.consumed = false
        var outFrames = UInt32(min(maxFrames, Int(cfg.frameLength)))
        var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: UInt32(channels), mDataByteSize: outFrames * UInt32(2 * channels), mData: UnsafeMutableRawPointer(out)))
        let status = AudioConverterFillComplexBuffer(converter, Self.inputProc, feed, &outFrames, &abl, nil)
        feed.pointee.data = nil
        // Status 1 is our own "no more input" marker after a full packet was consumed.
        guard status == noErr || status == 1, outFrames > 0 else {
            AudioConverterReset(converter)
            return nil
        }
        return Int(outFrames)
    }
}

/// MSB-first bit reader.
struct BitReader {
    private let p: UnsafePointer<UInt8>
    private let count: Int
    private var bitPos = 0

    init(_ p: UnsafePointer<UInt8>, count: Int) { self.p = p; self.count = count }

    var remainingBits: Int { count * 8 - bitPos }

    mutating func read(_ n: Int) -> UInt32? {
        guard n <= 32, remainingBits >= n else { return nil }
        var v: UInt32 = 0
        for _ in 0..<n {
            let byte = p[bitPos >> 3]
            let bit = (byte >> (7 - UInt8(bitPos & 7))) & 1
            v = v << 1 | UInt32(bit)
            bitPos += 1
        }
        return v
    }

    /// Reads 16 bits; caller guarantees availability.
    mutating func read16Unchecked() -> UInt32 {
        let byteIndex = bitPos >> 3
        let shift = bitPos & 7
        // Gather 24 bits starting at byteIndex (the third byte may be past the end when aligned).
        var w = UInt32(p[byteIndex]) << 16 | UInt32(p[byteIndex + 1]) << 8
        if shift != 0 { w |= UInt32(p[byteIndex + 2]) }
        bitPos += 16
        return (w >> (8 - UInt32(shift))) & 0xFFFF
    }
}
