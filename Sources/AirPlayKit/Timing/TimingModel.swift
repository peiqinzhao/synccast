import Foundation
import SyncCastCore

// =====================================================================================
// Classic AirPlay (RAOP) receiver timing model
// =====================================================================================
//
// A sync packet (control port, type 0xd4) carries three numbers:
//
//     rtlt  "RTP timestamp less latency"   (bytes 4…7)
//     T     NTP time on the SENDER's clock (bytes 8…15)
//     rt    "current" RTP timestamp        (bytes 16…19)
//
// and, in bytes 2…3, a 16-bit field that iTunes always sets to 7. The receiver maps T onto its
// own clock through the NTP-style timing exchange (it asks, we answer from HostClock) and then
// renders RTP frame F at
//
//     S(F) = T + (F − rtlt + K) / 44100                                       (1)
//
// becoming audible at S(F) + E. Between sync packets it extrapolates at exactly 44100 frames per
// sender-second, and every new sync packet re-anchors (1), so a source whose true rate differs
// from 44100 frames per host second is followed as long as each sync packet tells the truth.
//
//   K  render offset (frames). 11025 for every implementation studied, given field == 7:
//      * shairport-sync rtp.c (the reference receiver): latency = rt − rtlt, plus
//        fixedLatencyOffset = 11025 when the field is 7; anchor frame = rt − latency (= rtlt − K)
//        is rendered at T.
//      * owntone outputs/raop.c (sender): RAOP_AUDIO_LATENCY_MS = 250 — it puts into rtlt the
//        frame that should be audible 250 ms after T.
//      * libraop raop_client.c (sender, used against AirPort Express / Apple TV hardware):
//        "AirPlay devices seem to send everything with a latency of 11025 + the latency set in
//        the sync packet, no matter what."
//      * iTunes: rt − rtlt = 77175 and 77175 + 11025 = 88200 = the 2.0 s it really buffers —
//        so a sender that assumes "rtlt plays at T" is 250 ms late on every receiver.
//      * A receiver's RECORD reply `Audio-Latency` is its own estimate of this fixed part
//        (shairport-sync answers 11025); it is logged and folded into `requiredDelay`.
//   E  receiver output latency that the receiver does NOT compensate (seconds). 0 for
//      shairport-sync (it compensates its backend) and nominally for Apple hardware; unknown for
//      third-party Mac receivers until measured acoustically — tune per receiver kind.
//   rt − rtlt + K is what receivers call "latency": their buffer depth and resend window. We set
//      it to the real send-ahead (time between sending a packet and its render time), but never
//      below K + one packet, so rt − rtlt stays positive for receivers that subtract unsigned.
//      Timing does not depend on it: (1) uses rtlt and T only, so the anchor is exact at any
//      send-ahead. Below ≈ 0.26 s of send-ahead (only the SyncCast Satellite goes there) the
//      declared value overstates the buffer; ReceiverKit and shairport-sync time from the anchor.
//
// Sender inversion (exact, no rounding): pick an integer RTP frame G, let A(G) be the host time
// at which it must be audible; then  T = A(G) − E,  rtlt = G + K,  rt = G + latencyFrames.
// Substituting into (1) gives S(G) + E = A(G), and S(F) + E = A(G) + (F − G)/44100 nearby.

/// Kinds of RAOP receivers that may need different timing constants.
public enum AirPlayReceiverKind: String, Sendable, Hashable, CaseIterable {
    /// shairport-sync (open-source reference receiver).
    case shairportSync
    /// Third-party Mac receiver app advertising `rast=afs`.
    case afsReceiver
    /// SyncCast Satellite (this project's receiver).
    case syncCastSatellite
    case airportExpress
    case appleTV
    case homePod
    /// macOS 12+ built-in AirPlay Receiver.
    case macReceiver
    case unknown
}

/// Per-receiver-kind timing constants. All the knobs the end-to-end alignment measurement may
/// need to turn live here.
public struct AirPlayTimingProfile: Sendable, Hashable {
    /// K in (1): frames the receiver adds to the sync packet's rtlt.
    public var renderOffsetFrames: Int
    /// E: output latency the receiver does not compensate, seconds (positive = it plays late,
    /// so we send earlier).
    public var outputLatency: Double
    /// The smallest presentation delay this kind is known to cope with (`AudioSink.requiredDelay`).
    public var requiredDelay: Double
    /// Lead (render time − now) of the first packet after RECORD / FLUSH.
    public var restartLead: Double
    /// Upper bound of the send-ahead (receiver buffer depth we ask for).
    public var maxSendAhead: Double

    public init(renderOffsetFrames: Int = 11_025, outputLatency: Double = 0, requiredDelay: Double = 2.0,
                restartLead: Double = 0.5, maxSendAhead: Double = 2.0) {
        self.renderOffsetFrames = renderOffsetFrames
        self.outputLatency = outputLatency
        self.requiredDelay = requiredDelay
        self.restartLead = restartLead
        self.maxSendAhead = maxSendAhead
    }

    /// Classic default: iTunes-compatible 2 s buffering, K = 11025.
    public static let classicDefault = AirPlayTimingProfile()

    /// SyncCast Satellite: same timing rule, 0.5 s of buffering. Measured end to end (e2e-probe
    /// delay-sweep): loss-free and aligned under a harsh simulated Wi-Fi model (2 ms + Exp(3 ms)
    /// each way, 3 % spikes, 3 % loss, 3 % reordering); the engine still takes the max over all
    /// active speakers, so one third-party speaker pulls everyone back to 2 s.
    public static let syncCastSatelliteDefault = AirPlayTimingProfile(requiredDelay: 0.5)

    /// Overrides by receiver kind; edit at startup to tune (e.g. after acoustic measurement).
    public static var overrides: [AirPlayReceiverKind: AirPlayTimingProfile] = [:]

    public static func profile(for kind: AirPlayReceiverKind) -> AirPlayTimingProfile {
        if let o = overrides[kind] { return o }
        return kind == .syncCastSatellite ? syncCastSatelliteDefault : classicDefault
    }
}

/// Fixed sender tuning (not receiver-specific).
public enum AirPlayTuning {
    /// Sync packet period. iTunes sends one per second.
    public static var syncInterval: Double = 1.0
    /// A packet is sent `presentationDelay + syncOffset − sendSlack` before its render time,
    /// leaving this much time after capture for the frames to reach the timeline.
    public static var sendSlack: Double = 0.040
    /// Never send ahead by less than this (keeps the sync arithmetic sane at tiny delays).
    public static var minSendAhead: Double = 0.050
    /// If a packet's frames are still not captured this close to its render time (capped at half
    /// the send-ahead), send what exists (silence for the rest) so the receiver never starves.
    public static var lateFillLead: Double = 0.5
    /// Delay/offset changes smaller than this are absorbed by the receiver's sync correction;
    /// larger ones FLUSH and re-anchor.
    public static var reanchorThreshold: Double = 0.002
    /// Wait for the delay/offset value to settle this long before re-anchoring (slider drags).
    public static var reanchorSettle: Double = 0.25
    /// A single change at least this large (the engine's delay when a speaker joins or leaves)
    /// re-anchors without waiting for it to settle.
    public static var immediateReanchorStep: Double = 0.25
    /// Minimum spacing of re-anchors (pathological sources).
    public static var minReanchorInterval: Double = 0.25
    /// Lead (render time − now) of the first packet after a FLUSH + re-anchor (delay / offset /
    /// timeline changes); the stream start uses the profile's `restartLead`.
    public static var reanchorLead: Double = 0.1
    /// Interval between packets while catching up (after start / re-anchor), seconds.
    public static var catchUpInterval: Double = 0.0005
    /// Retransmissions of any one packet. Some receivers (the `rast=afs` Mac app) re-request
    /// every non-silent packet 3–4 times no matter what arrives — pyatv sees the same — so
    /// answering each request would multiply that speaker's traffic.
    public static var maxResendsPerPacket = 2
    /// A resend is skipped (counted as too late) when the packet's frames are due before now
    /// plus this transit allowance (half a LAN / Wi-Fi round trip, generously).
    public static var resendTransitAllowance: Double = 0.005
    /// RTSP keep-alive period.
    public static var keepAliveInterval: Double = 25
    /// How long one connect attempt keeps retrying while every address is refused at once with
    /// "No route to host" (local network privacy catching up with a new executable: measured
    /// 2–6 s on this Mac). See `Net.connectFirstRidingOutPolicy`.
    public static var localNetworkPolicyGrace: Double = 8
    /// IPv4 addresses of the best path are tried alone for this long before IPv6 joins in.
    public static var ipv4HeadStart: Double = 1.5
    /// AirPlay 2: SETUP (session / stream) timeout. A macOS receiver often answers the session
    /// SETUP only after 9–10 s (measured 9.4 s; a 10 s timeout gave up just before the answer).
    public static var airPlay2SetupTimeout: Double = 25
    /// AirPlay 2: RECORD timeout.
    public static var airPlay2RecordTimeout: Double = 10
    /// AirPlay 2 teardown: how long the TEARDOWNs may take in the background (longer when a
    /// timed-out request is still being processed by the receiver: then up to the SETUP timeout),
    /// and how long `stop()` waits for them before returning.
    public static var teardownTimeout: Double = 6
    public static var teardownWait: Double = 1.5
    /// AirPlay 2: how long `/pair-pin-start` may take (the receiver answers once its code is on screen).
    public static var pinStartTimeout: Double = 30
    /// AirPlay 2: POST /feedback period while streaming (what iOS / pyatv send).
    public static var feedbackInterval: Double = 2
    /// Minimum spacing of SET_PARAMETER volume while a slider moves.
    public static var volumeUpdateInterval: Double = 0.15
}

/// The three numbers of a sync packet.
struct SyncFields: Equatable {
    var rtpLessLatency: UInt32
    var ntp: UInt64
    var rtpNow: UInt32
}

enum TimingModel {
    static let rate = 44_100.0

    /// Builds sync fields so that RTP frame `anchorRTP` is audible at host time `audibleAt`.
    static func syncFields(anchorRTP: Int64, audibleAt: Double, latencyFrames: Int,
                           profile: AirPlayTimingProfile) -> SyncFields {
        let t = audibleAt - profile.outputLatency
        return SyncFields(rtpLessLatency: UInt32(truncatingIfNeeded: anchorRTP + Int64(profile.renderOffsetFrames)),
                          ntp: NTPClock.ntp(hostSeconds: t),
                          rtpNow: UInt32(truncatingIfNeeded: anchorRTP + Int64(latencyFrames)))
    }

    /// The receiver side of (1): host time at which a receiver that follows the model makes RTP
    /// frame `rtp` audible, given the last sync packet. Used by self-tests and the probe.
    static func receiverAudibleTime(rtp: UInt32, sync: SyncFields, profile: AirPlayTimingProfile) -> Double {
        let delta = Int32(bitPattern: rtp &- sync.rtpLessLatency)
        return NTPClock.hostSeconds(ntp: sync.ntp) + (Double(delta) + Double(profile.renderOffsetFrames)) / rate
            + profile.outputLatency
    }
}

/// NTP-format (seconds since 1900 . 2^-32) timestamps derived from HostClock — never wall time.
/// The constant offset only makes values look like ordinary NTP; receivers use differences and
/// their own clock-offset estimate from the timing exchange.
public enum NTPClock {
    static let epochOffset: UInt64 = 2_208_988_800

    @inline(__always)
    public static func ntp(hostSeconds t: Double) -> UInt64 {
        let whole = t.rounded(.down)
        var frac = ((t - whole) * 4_294_967_296.0).rounded()
        var secs = UInt64(max(0, whole)) + epochOffset
        if frac >= 4_294_967_296.0 { frac -= 4_294_967_296.0; secs += 1 }
        return (secs << 32) | UInt64(frac)
    }

    @inline(__always)
    public static func hostSeconds(ntp: UInt64) -> Double {
        Double(Int64(ntp >> 32) - Int64(epochOffset)) + Double(ntp & 0xffff_ffff) / 4_294_967_296.0
    }

    @inline(__always)
    public static func now() -> UInt64 { ntp(hostSeconds: HostClock.now()) }
}
