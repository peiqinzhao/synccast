import Darwin
import Foundation
import os
import SyncCastCore

/// A capture-like `AudioSource`: a "device clock" running `ppm` off the host clock produces
/// 512-frame chunks of `Markers` programme; each chunk is delivered on a real-time-ish thread
/// 30–45 ms (occasionally 60 ms) after the host time of its first frame, stamped with that host
/// time ± 15 µs. Frame `n` of the device clock is always captured at `t0 + n / rate`, so the
/// truth is known exactly: a stall loses the frames captured meanwhile (the next chunk carries
/// a later host time → timeline discontinuity), silence delivers zeros on the same clock.
/// Restartable; numbering continues across restarts.
final class SyntheticCaptureSource: AudioSource, @unchecked Sendable {
    let displayName = "e2e synthetic capture"
    var onFailure: ((Error) -> Void)?
    let t0: Double
    let rate: Double
    let ppm: Double
    let chunk = 512

    struct Window { var from: Double; var to: Double }
    private struct Control {
        var stop = false
        var stalls: [Window] = []
        var silences: [Window] = []
    }
    private let control = OSAllocatedUnfairLock(initialState: Control())
    private let doneSem = DispatchSemaphore(value: 0)
    private var running = false

    struct Stats { var chunks = 0; var dropped = 0; var latencySum = 0.0; var latencyMax = 0.0 }
    private let statsLock = OSAllocatedUnfairLock(initialState: Stats())
    var stats: Stats { statsLock.withLock { $0 } }

    init(ppm: Double) {
        self.ppm = ppm
        rate = 44_100 * (1 + ppm * 1e-6)
        t0 = HostClock.now()
    }

    /// Host time at which source frame `n` was captured.
    func captureTime(_ n: Int64) -> Double { t0 + Double(n) / rate }
    func captureTime(marker k: Int) -> Double { captureTime(Markers.frame(ofMarker: k)) }

    /// Frames captured during the next `seconds` are lost (a capture stall).
    func stall(_ seconds: Double) {
        let now = HostClock.now()
        control.withLock { $0.stalls.append(Window(from: now, to: now + seconds)) }
    }

    /// Frames captured during the next `seconds` are digital silence.
    func silence(_ seconds: Double) {
        let now = HostClock.now()
        control.withLock { $0.silences.append(Window(from: now, to: now + seconds)) }
    }

    /// Whether marker k fell into a stall or silence window (not deliverable).
    func markerSuppressed(_ k: Int) -> Bool {
        let t = captureTime(marker: k)
        let c = control.withLock { $0 }
        let inside: (Window) -> Bool = { t >= $0.from - 0.08 && t < $0.to + 0.08 }
        return c.stalls.contains(where: inside) || c.silences.contains(where: inside)
    }

    func start(deliver: @escaping AudioDeliveryHandler) throws {
        guard !running else { return }
        running = true
        control.withLock { $0.stop = false }
        let t = Thread { [self] in run(deliver) }
        t.name = "e2e.capture"
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() {
        guard running else { return }
        control.withLock { $0.stop = true }
        doneSem.wait()
        running = false
    }

    /// Capture IO threads are real-time; so is this one (otherwise its own scheduling delays
    /// would be mistaken for the engine's latency budget being too small).
    private func promote() {
        let period = HostClock.ticks(Double(chunk) / 44_100)
        var policy = thread_time_constraint_policy_data_t(
            period: UInt32(truncatingIfNeeded: period),
            computation: UInt32(truncatingIfNeeded: HostClock.ticks(0.001)),
            constraint: UInt32(truncatingIfNeeded: HostClock.ticks(0.003)), preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &policy) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
    }

    private func run(_ deliver: AudioDeliveryHandler) {
        defer { doneSem.signal() }
        promote()
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: chunk * 2)
        defer { buf.deallocate() }
        var rng: UInt64 = 0x2545_F491_4F6C_DD1D ^ UInt64(truncatingIfNeeded: Int64(t0 * 1e6))
        func u() -> Double { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return Double(rng >> 11) / Double(1 << 53) }
        // Start with the chunk being captured now.
        var c = max(0, Int64(((HostClock.now() - t0) * rate / Double(chunk)).rounded(.up)))
        var lastDelivery = 0.0
        while true {
            let ctl = control.withLock { $0 }
            if ctl.stop { break }
            let n0 = c * Int64(chunk)
            let first = captureTime(n0)
            var latency = 0.030 + 0.015 * u()
            if u() < 0.01 { latency = 0.060 }
            let due = max(first + latency, lastDelivery)
            mach_wait_until(HostClock.ticks(due))
            lastDelivery = due
            c += 1
            if ctl.stalls.contains(where: { first >= $0.from && first < $0.to }) {
                statsLock.withLock { $0.dropped += 1 }
                continue
            }
            if ctl.silences.contains(where: { first + Double(chunk) / rate > $0.from && first < $0.to }) {
                memset(buf, 0, chunk * 2 * MemoryLayout<Float>.size)
            } else {
                Markers.fill(buf, from: n0, count: chunk)
            }
            let jitter = (u() * 2 - 1) * 15e-6
            deliver(buf, chunk, first + jitter)
            let lat = HostClock.now() - first
            statsLock.withLock { s in
                s.chunks += 1
                s.latencySum += lat
                s.latencyMax = max(s.latencyMax, lat)
            }
        }
    }
}
