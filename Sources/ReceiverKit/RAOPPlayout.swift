import Foundation

/// The classic AirPlay 1 (RAOP) playout convention. This is the ONE place where its constants
/// live; the sender side (AirPlayKit) must produce sync packets that mean the same thing.
///
/// Sync packet (sender → receiver control port, about once per second, 20 bytes):
///
///     [0]      0x80, or 0x90 (RTP extension bit) on the first sync after RECORD / FLUSH
///     [1]      0xD4
///     [2..3]   the RTP sequence-number field. iTunes, pyatv and owntone put 0x0007 here;
///              shairport-sync treats it as a flag ("7 = add the fixed offset").
///     [4..7]   rtlt  RTP timestamp "now minus latency"
///     [8..15]  ntp   sender clock, NTP 32.32 (same clock as its timing-port replies)
///     [16..19] rt    RTP timestamp of the frame the sender is producing at `ntp`
///
/// Rule (shairport-sync master: rtp.c `rtp_control_receiver` ≈ L380–L520, `frame_to_ntp_local_time`
/// ≈ L1119; player.c "the_time_this_frame_should_be_played" ≈ L4480; rtsp.c `handle_record` L1003
/// and `handle_announce` L3683; shairport.c L595 `fixedLatencyOffset = 11025`):
///
///     la = (rt − rtlt)                                    (mod 2³²)
///     if seq == 7 || 0 < AirPlayVersion ≤ 353 || AirPlayVersion ≥ 371:  la += 11025
///     la = clamp(la, a=min-latency, a=max-latency)        (SDP attributes, only when present)
///     A  = rt − la                     ← the frame that reaches the DAC at sender time `ntp`
///     frame T is HEARD at sender time  ntp + (T − A) / 44100
///
/// `AirPlayVersion` is the number after "AirPlay/" in the ANNOUNCE User-Agent (0 if absent).
/// Worked example — iTunes / iOS: rt − rtlt = 77175, seq = 7 → la = 88200 → the frame the
/// sender stamps `rt` at time `ntp` is heard exactly 2.000 s later. pyatv: rt − rtlt = 66150,
/// seq = 7 → 1.750 s. shairport-sync's comment (rtsp.c L996): "AirPlay's latency figure of
/// 77175, when added to 11025 gives you exactly 88200". The receiver also answers RECORD with
/// `Audio-Latency: 11025`, as shairport-sync does, which tells the sender about that offset.
///
/// "Heard" = leaves the output device (shairport-sync subtracts the backend's buffered delay;
/// our Core Audio sink compensates its own device latency). The sender's clock is the clock of
/// its timing-port replies; the receiver maps it onto `HostClock` (see `ClockEstimator`).
public enum RAOPPlayout {
    public static let sampleRate: Double = 44_100
    public static let framesPerPacket = 352
    /// Frames added to the sync-packet latency when `appliesFixedOffset` (0.25 s at 44.1 kHz).
    public static let fixedLatencyOffset: Int64 = 11_025
    /// Sync-packet sequence field value that requests the fixed offset (iTunes, pyatv, owntone).
    public static let fixedOffsetSyncFlag: UInt16 = 7
    /// Value of the `Audio-Latency` header in our RECORD response.
    public static let audioLatencyHeaderFrames = 11_025
    /// Latencies outside this range are ignored (shairport-sync ignores > ~5.9 s; our ring is 12 s).
    public static let maximumLatencyFrames: Int64 = 8 * 44_100

    /// shairport-sync's condition for adding `fixedLatencyOffset`.
    public static func appliesFixedOffset(syncSequenceField: UInt16, airPlayVersion: Int) -> Bool {
        syncSequenceField == fixedOffsetSyncFlag
            || (airPlayVersion > 0 && airPlayVersion <= 353)
            || airPlayVersion >= 371
    }

    /// Total latency in frames between `rt` and the moment it is heard, or nil when out of range.
    public static func latency(rtpNow rt: UInt32, rtpNowMinusLatency rtlt: UInt32,
                               syncSequenceField: UInt16, airPlayVersion: Int,
                               minimumLatency: Int64? = nil, maximumLatency: Int64? = nil) -> Int64? {
        var la = Int64(rt &- rtlt)
        if appliesFixedOffset(syncSequenceField: syncSequenceField, airPlayVersion: airPlayVersion) {
            la += fixedLatencyOffset
        }
        if let maximumLatency, maximumLatency > 0, la > maximumLatency { la = maximumLatency }
        if let minimumLatency, minimumLatency > 0, la < minimumLatency { la = minimumLatency }
        guard la >= 0, la <= maximumLatencyFrames else { return nil }
        return la
    }

    /// Parses "AirPlay/<n>" out of a User-Agent (shairport-sync rtsp.c L3676). 0 when absent.
    public static func airPlayVersion(userAgent: String?) -> Int {
        guard let ua = userAgent, let r = ua.range(of: "AirPlay") else { return 0 }
        let rest = ua[r.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return 0 }
        let digits = rest[rest.index(after: slash)...].prefix { $0.isNumber }
        return Int(digits) ?? 0
    }
}

/// NTP 32.32 helpers.
public enum NTP {
    @inline(__always)
    public static func make(seconds: UInt32, fraction: UInt32) -> UInt64 { UInt64(seconds) << 32 | UInt64(fraction) }

    /// Encodes host seconds as an NTP-format timestamp (arbitrary epoch: only echoed back).
    @inline(__always)
    public static func fromHost(_ t: Double) -> UInt64 {
        let whole = floor(t)
        let frac = (t - whole) * 4_294_967_296.0
        return UInt64(UInt32(truncatingIfNeeded: Int64(whole))) << 32 | UInt64(min(frac, 4_294_967_295.0))
    }

    @inline(__always)
    public static func toHost(_ ntp: UInt64) -> Double {
        Double(ntp >> 32) + Double(ntp & 0xFFFF_FFFF) / 4_294_967_296.0
    }
}
