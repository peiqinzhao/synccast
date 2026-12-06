import Darwin
import Foundation
import os
import SyncCastCore

/// Feeds an `AudioTimeline` the way a capture source does: 512-frame chunks delivered on a
/// thread, each stamped with the host time of its first frame, from a "device clock" running at
/// a slightly off-nominal rate.
final class SyntheticSource {
    enum Signal {
        /// Self-describing frames for bit-exact / frame-identity checks through a silent receiver
        /// (full-scale values — NEVER send to a speaker).
        case pattern
        /// Quiet test tone: 440 Hz at `amplitude` (linear), 1.5 s on / 0.5 s off.
        case tone(amplitude: Float)
    }

    let timeline: AudioTimeline
    let signal: Signal
    /// True source rate in frames per host second.
    let trueRate: Double
    let chunk = 512

    private struct Control {
        var stop = false
        var stallUntil: Double = 0
        var silentUntil: Double = 0
        var resetRequested = false
    }
    private let control = OSAllocatedUnfairLock(initialState: Control())
    private let done = DispatchSemaphore(value: 0)
    private var running = false

    init(timeline: AudioTimeline, signal: Signal, ppm: Double) {
        self.timeline = timeline
        self.signal = signal
        trueRate = 44_100 * (1 + ppm * 1e-6)
    }

    func start() {
        guard !running else { return }
        running = true
        control.withLock { $0.stop = false }
        let t = Thread { [self] in run() }
        t.name = "synthetic-source"
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() {
        guard running else { return }
        control.withLock { $0.stop = true }
        done.wait()
        running = false
    }

    /// Delivers nothing for `seconds` (a capture stall): the timeline bridges the gap with silence
    /// and keeps its mapping (no new epoch) for stalls up to 5 s.
    func stall(_ seconds: Double) { control.withLock { $0.stallUntil = HostClock.now() + seconds } }

    /// Digital silence for `seconds` (mapping continues).
    func silence(_ seconds: Double) { control.withLock { $0.silentUntil = HostClock.now() + seconds } }

    static func patternFrame(_ f: Int64) -> (Int16, Int16) {
        (Int16(bitPattern: UInt16(truncatingIfNeeded: f)),
         Int16(bitPattern: 0x4000 | UInt16(truncatingIfNeeded: (f >> 16) & 0x3FFF)))
    }

    /// Inverse of `patternFrame`; nil for frames that are not valid pattern frames.
    static func decodePattern(_ l: Int16, _ r: Int16) -> Int64? {
        let ru = UInt16(bitPattern: r)
        guard ru & 0xC000 == 0x4000 else { return nil }
        return Int64(UInt16(bitPattern: l)) | (Int64(ru & 0x3FFF) << 16)
    }

    private func run() {
        defer { done.signal() }
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: chunk * 2)
        defer { buf.deallocate() }
        let t0 = HostClock.now() + 0.01
        var generated: Int64 = 0
        var rng = SystemRandomNumberGenerator()
        while true {
            let c = control.withLock { $0 }
            if c.stop { break }
            // The chunk is complete at the end of its last frame; deliver ~0.3–1.5 ms later (callback latency).
            let due = t0 + Double(generated + Int64(chunk)) / trueRate + Double.random(in: 0.0003...0.0015, using: &rng)
            mach_wait_until(HostClock.ticks(due))
            let firstFrameTime = t0 + Double(generated) / trueRate + Double.random(in: -10e-6...10e-6, using: &rng)
            generated += Int64(chunk)
            let now = HostClock.now()
            if now < c.stallUntil { continue }
            // Where this chunk will land: the head, or past a bridged stall.
            let head = timeline.appendPosition(forHostTime: firstFrameTime)
            let silent = now < c.silentUntil
            for i in 0..<chunk {
                let f = head + Int64(i)
                var l: Float = 0, r: Float = 0
                if !silent {
                    switch signal {
                    case .pattern:
                        let (a, b) = Self.patternFrame(f)
                        l = Float(a) / 32768; r = Float(b) / 32768
                    case .tone(let amp):
                        if (f / 22_050) % 4 != 3 {
                            let v = amp * Float(sin(2 * Double.pi * 440 * Double(f) / 44_100))
                            l = v; r = v
                        }
                    }
                }
                buf[i * 2] = l
                buf[i * 2 + 1] = r
            }
            timeline.append(buf, frameCount: chunk, hostTime: firstFrameTime)
        }
    }
}
