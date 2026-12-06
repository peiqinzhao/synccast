import Darwin

/// The single time base used across SyncCast: the Mach host clock (`mach_absolute_time`),
/// expressed as `Double` seconds ("host seconds"). Core Audio's `AudioTimeStamp.mHostTime`
/// uses the same clock, so `HostClock.seconds(ts.mHostTime)` converts directly.
///
/// Everything that talks about "when" in this code base — timeline mappings, sync packets,
/// NTP replies sent to network receivers — is derived from this clock, never from wall time.
public enum HostClock {
    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000.0
    }()

    /// Current host time in ticks (`mach_absolute_time`).
    @inline(__always)
    public static func nowTicks() -> UInt64 { mach_absolute_time() }

    /// Current host time in seconds. Real-time safe.
    @inline(__always)
    public static func now() -> Double { Double(mach_absolute_time()) * secondsPerTick }

    /// Convert host ticks (e.g. `AudioTimeStamp.mHostTime`) to host seconds.
    @inline(__always)
    public static func seconds(_ ticks: UInt64) -> Double { Double(ticks) * secondsPerTick }

    /// Convert host seconds to host ticks.
    @inline(__always)
    public static func ticks(_ seconds: Double) -> UInt64 {
        seconds <= 0 ? 0 : UInt64(seconds / secondsPerTick)
    }
}
