import AudioToolbox
import Foundation

/// Encodes one RTP payload from interleaved stereo Int16 frames.
protocol AudioPacketEncoder: AnyObject {
    /// SDP `a=rtpmap:96 …` value.
    var rtpmap: String { get }
    /// SDP `a=fmtp:96 …` value, if any.
    var fmtp: String? { get }
    /// Upper bound of `encode`'s output.
    var maxPayloadBytes: Int { get }
    var name: String { get }
    /// Encodes `frames` frames (≤ the negotiated frames-per-packet). Returns bytes written, or -1.
    func encode(_ pcm: UnsafePointer<Int16>, frames: Int, into out: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int
}

enum RAOPFormat {
    static let sampleRate = 44_100
    static let framesPerPacket = 352
    /// ALAC "magic cookie" parameters as RAOP's SDP fmtp spells them:
    /// frameLength compatibleVersion bitDepth pb mb kb numChannels maxRun maxFrameBytes avgBitRate sampleRate
    static let alacFmtp = "352 0 16 40 10 14 2 255 0 0 44100"
}

/// Raw PCM: big-endian signed 16-bit interleaved (`L16/44100/2`, RAOP codec `cn=0`).
final class L16Encoder: AudioPacketEncoder {
    let rtpmap = "L16/44100/2"
    let fmtp: String? = nil
    let name = "L16 PCM"
    var maxPayloadBytes: Int { RAOPFormat.framesPerPacket * 4 }

    func encode(_ pcm: UnsafePointer<Int16>, frames: Int, into out: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        let n = frames * 2
        guard n * 2 <= capacity else { return -1 }
        for i in 0..<n {
            let v = UInt16(bitPattern: pcm[i])
            out[i * 2] = UInt8(v >> 8)
            out[i * 2 + 1] = UInt8(v & 0xff)
        }
        return n * 2
    }
}

/// ALAC frames using the format's "escape" (uncompressed) mode: a 23-bit element header, the
/// samples as raw 16-bit big-endian bit fields, then the END tag. Every ALAC decoder must handle
/// these frames (Apple's encoder emits them whenever compression does not pay off).
final class UncompressedALACEncoder: AudioPacketEncoder {
    let rtpmap = "AppleLossless"
    let fmtp: String? = RAOPFormat.alacFmtp
    let name = "ALAC (uncompressed frames)"
    var maxPayloadBytes: Int { RAOPFormat.framesPerPacket * 4 + 8 }

    func encode(_ pcm: UnsafePointer<Int16>, frames: Int, into out: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        let partial = frames != RAOPFormat.framesPerPacket
        let bits = 23 + (partial ? 32 : 0) + frames * 32 + 3
        let bytes = (bits + 7) / 8
        guard bytes <= capacity else { return -1 }
        memset(out, 0, bytes)
        var writer = BitWriter(out)
        writer.write(1, 3)              // element: ID_CPE (channel pair)
        writer.write(0, 4)              // element instance tag
        writer.write(0, 12)             // unused header bits
        writer.write(partial ? 1 : 0, 1) // "has size" (partial frame)
        writer.write(0, 2)              // bytes shifted
        writer.write(1, 1)              // escape flag = uncompressed samples follow
        if partial { writer.write(UInt32(frames), 32) }
        for i in 0..<(frames * 2) {
            writer.write(UInt32(UInt16(bitPattern: pcm[i])), 16)
        }
        writer.write(7, 3)              // ID_END
        return bytes
    }

    private struct BitWriter {
        let base: UnsafeMutablePointer<UInt8>
        var bitPos = 0
        init(_ base: UnsafeMutablePointer<UInt8>) { self.base = base }

        @inline(__always)
        mutating func write(_ value: UInt32, _ count: Int) {
            var remaining = count
            while remaining > 0 {
                let byteIndex = bitPos >> 3
                let bitInByte = bitPos & 7
                let room = 8 - bitInByte
                let take = min(room, remaining)
                let shift = remaining - take
                let chunk = UInt8((value >> UInt32(shift)) & ((1 << UInt32(take)) - 1))
                base[byteIndex] |= chunk << UInt8(room - take)
                bitPos += take
                remaining -= take
            }
        }
    }
}

/// Real (compressed) ALAC through AudioToolbox's encoder, configured for RAOP's 352-frame packets
/// and the exact magic-cookie parameters announced in the SDP. Each call encodes one packet; ALAC
/// packets are independent, so no encoder state carries over between packets.
final class AppleALACEncoder: AudioPacketEncoder {
    let rtpmap = "AppleLossless"
    let fmtp: String? = RAOPFormat.alacFmtp
    let name = "ALAC (AudioToolbox)"
    let maxPayloadBytes: Int

    private var converter: AudioConverterRef?
    fileprivate var inputPointer: UnsafePointer<Int16>?
    fileprivate var inputFrames: UInt32 = 0
    private var packetDescription = AudioStreamPacketDescription()
    /// Magic cookie produced by the encoder (for decoding in self-tests).
    private(set) var magicCookie: [UInt8] = []

    init?() {
        var input = AudioStreamBasicDescription(
            mSampleRate: Double(RAOPFormat.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
            mBitsPerChannel: 16, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: Double(RAOPFormat.sampleRate), mFormatID: kAudioFormatAppleLossless,
            mFormatFlags: kAppleLosslessFormatFlag_16BitSourceData, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(RAOPFormat.framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
        var maxOut: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioConverterGetProperty(converter, kAudioConverterPropertyMaximumOutputPacketSize, &size, &maxOut)
        maxPayloadBytes = Int(max(maxOut, 1500))
        var cookieSize: UInt32 = 0
        if AudioConverterGetPropertyInfo(converter, kAudioConverterCompressionMagicCookie, &cookieSize, nil) == noErr, cookieSize > 0 {
            var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
            if AudioConverterGetProperty(converter, kAudioConverterCompressionMagicCookie, &cookieSize, &cookie) == noErr {
                magicCookie = Array(cookie[0..<Int(cookieSize)])
            }
        }
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    func encode(_ pcm: UnsafePointer<Int16>, frames: Int, into out: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        guard let converter, frames == RAOPFormat.framesPerPacket else { return -1 }
        inputPointer = pcm
        inputFrames = UInt32(frames)
        var list = AudioBufferList(mNumberBuffers: 1,
                                   mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(capacity),
                                                         mData: UnsafeMutableRawPointer(out)))
        var packets: UInt32 = 1
        let status = AudioConverterFillComplexBuffer(converter, alacInputProc,
                                                     Unmanaged.passUnretained(self).toOpaque(),
                                                     &packets, &list, &packetDescription)
        inputPointer = nil
        guard packets == 1, status == noErr || status == alacInputExhausted else {
            AudioConverterReset(converter)
            return -1
        }
        return Int(list.mBuffers.mDataByteSize)
    }
}

private let alacInputExhausted: OSStatus = 0x6E6F_6D72 // 'nomr'

private func alacInputProc(_ converter: AudioConverterRef,
                           _ ioPackets: UnsafeMutablePointer<UInt32>,
                           _ ioData: UnsafeMutablePointer<AudioBufferList>,
                           _ outDesc: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
                           _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    let encoder = Unmanaged<AppleALACEncoder>.fromOpaque(userData!).takeUnretainedValue()
    guard let p = encoder.inputPointer, encoder.inputFrames > 0 else {
        ioPackets.pointee = 0
        return alacInputExhausted
    }
    let frames = min(ioPackets.pointee, encoder.inputFrames)
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = 2
    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: p)
    ioData.pointee.mBuffers.mDataByteSize = frames * 4
    ioPackets.pointee = frames
    encoder.inputPointer = p + Int(frames) * 2
    encoder.inputFrames -= frames
    return noErr
}
