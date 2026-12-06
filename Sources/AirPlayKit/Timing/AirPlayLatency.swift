import Foundation

/// How a receiver is reached (for latency recommendations).
public enum AirPlayNetworkPath: String, Sendable, Hashable {
    case loopback, wired, wifi, other

    init(_ k: Net.PathKind) {
        switch k {
        case .loopback: self = .loopback
        case .wired: self = .wired
        case .wifi: self = .wifi
        case .other, .noRoute: self = .other
        }
    }
}

/// Floors and recommendations for `AirPlaySink.timingProfile.requiredDelay`.
///
/// What a value means on the wire: `presentationDelay` = max(requiredDelay) + the engine's
/// capture allowance (60 ms); packets leave `AirPlayTuning.sendSlack` (40 ms) after capture, so the
/// receiver holds `requiredDelay + 20 ms` of audio — its whole margin for network jitter, loss
/// recovery (resends) and its own output pipeline.
///
/// Floors (structural — below them the protocol arithmetic itself no longer holds):
///  * SyncCast Satellite 0.10 s: it plays from the sync anchor alone; measured loss-free and
///    aligned down to 0.10 s on loopback (e2e-probe delay-sweep).
///  * Everything else 0.25 s: AirPlay 2 receivers are told `latencyMin` = 11025 frames (250 ms,
///    the K of the sync model) and must be sent at least that far ahead; classic receivers use the
///    same K and some declare it as their `Audio-Latency`.
///
/// Recommendations: the floor plus margin for the path, and for third-party receivers whatever
/// the measurements below support (Apple receivers were only exercised with silence below 2 s).
public enum AirPlayLatency {
    public static let satelliteFloor = 0.10
    public static let receiverFloor = 0.25

    public static func floor(kind: AirPlayReceiverKind, airPlay2: Bool) -> Double {
        kind == .syncCastSatellite && !airPlay2 ? satelliteFloor : receiverFloor
    }

    /// Overrides by kind (tuning after measurements; nil entries fall back to the defaults).
    public static var recommendedOverrides: [AirPlayReceiverKind: Double] = [:]

    /// Measured basis (December 2026, one home network, wired and Wi-Fi):
    ///  * SyncCast Satellite: aligned and loss-free to 0.10 s on loopback; under the simulated
    ///    Wi-Fi impairment loss-free to 0.15 s (1 packet lost at 0.12 s, 11 at 0.10 s).
    ///  * shairport-sync 5.6.3: holds its schedule to 0.20 s, plays late at 0.15 s; asks for
    ///    resends only at ≥ 0.5 s (below that every lost packet is a gap).
    ///  * Apple TV HD (tvOS 18.3, Wi-Fi): stream accepted and lost packets re-requested in time at
    ///    2.0 / 1.0 / 0.5 / 0.3 s; it states arrivalToRenderLatencyMs 108. Rendering not observed.
    ///  * macOS 15 receiver (MacBook Air, wired): accepted with resends in time at 2.0 / 1.0 /
    ///    0.5 s; states arrivalToRenderLatencyMs 32. 0.3 s not completed (receiver stopped
    ///    answering SETUP after back-to-back sessions). Rendering not observed.
    public static func recommended(kind: AirPlayReceiverKind, airPlay2: Bool, path: AirPlayNetworkPath?) -> Double {
        if let o = recommendedOverrides[kind] { return max(o, floor(kind: kind, airPlay2: airPlay2)) }
        let wireless = path == .wifi || path == nil
        switch kind {
        case .syncCastSatellite where !airPlay2:
            return wireless ? 0.25 : 0.15
        case .shairportSync:
            return 0.5
        case .appleTV, .macReceiver:
            return 0.5
        case .homePod:
            return 1.0          // no HomePod measured
        default:
            return wireless ? 1.0 : 0.5
        }
    }
}
