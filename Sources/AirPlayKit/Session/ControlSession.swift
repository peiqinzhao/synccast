import Foundation

// =====================================================================================
// Protocol seam
// =====================================================================================
//
// `AirPlaySink` drives a receiver through two collaborators:
//
//   * an `AirPlayControlSession` — the control-plane dialect (handshake, FLUSH, volume,
//     keep-alive, teardown). Classic RAOP is `RAOPControlSession` (plain RTSP + SDP, optional
//     RSA/AES); AirPlay 2 is `AirPlay2ControlSession` (HomeKit-style pairing, HAP-encrypted
//     RTSP, binary-plist SETUP with `timingProtocol: NTP`, type-96 realtime stream). Both
//     return a `NegotiatedStream`.
//   * the shared media engine `RTPStreamer` — packet pacing against the timeline, sync packets
//     per the timing model, NTP timing replies, resend history. It is parameterised by what the
//     session negotiated: the encoder and the `AudioPayloadCipher` (AES-CBC for RAOP,
//     ChaCha20-Poly1305 for AirPlay 2), receiver ports, and the timing profile.
//
// The streamer never talks RTSP itself; it calls back into the session for FLUSH.

/// What a control session negotiated with the receiver; everything the media engine needs.
struct NegotiatedStream {
    var receiverAddress: SocketAddress
    var audioPort: UInt16
    var controlPort: UInt16
    var timingPort: UInt16
    var encoder: AudioPacketEncoder
    var cipher: AudioPayloadCipher?
    var firstSequence: UInt16
    var firstRTPTime: UInt32
    var ssrc: UInt32
    /// RECORD reply `Audio-Latency` (frames), if given.
    var audioLatencyFrames: Int?
    var encrypted: Bool
    /// Free-form facts for logs / statistics ("Server: AirTunes/366.0", challenge verified, …).
    var notes: [String]
    /// Shown in statistics when `encrypted`.
    var cipherName: String = "AES"
}

protocol AirPlayControlSession: AnyObject {
    /// Performs the whole handshake up to and including RECORD on an already connected stream
    /// (see `Net.connectFirst`). `localControlPort` / `localTimingPort` are already bound and
    /// being served.
    func connect(stream: TCPByteStream, localControlPort: UInt16, localTimingPort: UInt16,
                 firstSequence: UInt16, firstRTPTime: UInt32) throws -> NegotiatedStream
    /// True once `abort()` was called (lets a connect attempt in progress give up).
    var isAborted: Bool { get }
    /// Drops everything buffered before `nextRTPTime` (exclusive) at the receiver.
    func flush(nextSequence: UInt16, nextRTPTime: UInt32) throws
    /// Receiver volume in AirPlay dB: −30…0, −144 = mute.
    func setVolume(_ airplayDB: Double) throws
    /// Keep-alive round trip; returns the RTT in seconds.
    func keepAlive() throws -> Double
    /// Polite teardown (bounded wait), then closes the connection. Safe to call repeatedly.
    func teardown()
    /// Aborts any blocking call from another thread (used by `stop()` during connect).
    func abort()
    /// False once the receiver closed the control connection.
    var isAlive: Bool { get }
    /// Last control round-trip time, seconds.
    var lastRTT: Double { get }
    /// e.g. "RAOP" — shown in statistics.
    var protocolName: String { get }
    /// Period of `keepAlive()` while streaming.
    var keepAliveInterval: Double { get }
}

extension AirPlayControlSession {
    var keepAliveInterval: Double { AirPlayTuning.keepAliveInterval }
}

/// Picks the control-plane dialect for a device: classic RAOP whenever the receiver accepts it
/// (unchanged behaviour for every receiver that worked before AirPlay 2 support), AirPlay 2 for
/// receivers that only speak AirPlay 2.
enum AirPlayProtocolSelector {
    enum Dialect: Equatable { case classic, airPlay2 }

    static func dialect(for device: AirPlayDevice, options: AirPlaySinkOptions) throws -> Dialect {
        switch options.protocolPreference {
        case .classicOnly:
            guard device.supportsClassicRAOP else {
                throw AirPlayError.unsupportedDevice("\(device.name) needs AirPlay 2 (\(device.classification))")
            }
            return .classic
        case .airPlay2Only:
            guard device.supportsAirPlay2Audio else {
                throw AirPlayError.unsupportedDevice("\(device.name) does not offer AirPlay 2 audio (\(device.classification))")
            }
            return .airPlay2
        case .automatic:
            if device.supportsClassicRAOP { return .classic }
            if device.supportsAirPlay2Audio { return .airPlay2 }
            throw AirPlayError.unsupportedDevice("\(device.name): \(device.classification)")
        }
    }

    static func makeClassicSession(for device: AirPlayDevice, password: String?,
                                   options: AirPlaySinkOptions) -> AirPlayControlSession {
        RAOPControlSession(device: device, password: password, options: options)
    }
}

/// Maps the UI's 0…1 slider position to AirPlay volume (dB). Linear in dB over the protocol's
/// −30…0 range (what iTunes does); 0 is mute (−144).
public enum AirPlayVolume {
    public static func airplayDB(fromSlider v: Float) -> Double {
        if !(v > 0) { return -144 }
        return -30 * (1 - Double(min(v, 1)))
    }
}
