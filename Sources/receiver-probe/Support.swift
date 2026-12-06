import Darwin
import Foundation
import ReceiverKit
import SyncCastCore

// MARK: - Assertions

final class Checks {
    private(set) var failures: [String] = []
    private(set) var passed = 0

    func check(_ ok: Bool, _ what: String) {
        if ok { passed += 1; print("  ok    \(what)") } else { failures.append(what); print("  FAIL  \(what)") }
        fflush(stdout)
    }

    func note(_ s: String) { print("        \(s)"); fflush(stdout) }
}

// MARK: - Test signal

/// Interleaved stereo Int16 test programme, everything at or below −40 dBFS: quiet tones, short
/// silences, and single-sample "clicks" at known positions so placement can be checked to the
/// frame (the bit-exact comparison finds them regardless of level).
struct TestSignal {
    let samples: [Int16]
    let clicks: [Int]      // frame positions
    var frames: Int { samples.count / 2 }

    static func make(seconds: Double, seed: UInt64 = 1) -> TestSignal {
        let n = Int(seconds * 44_100)
        var s = [Int16](repeating: 0, count: n * 2)
        var rng = seed | 1
        func rnd() -> Int { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return Int(rng % 2001) - 1000 }
        let amp = 0.01 * 32_767.0
        for i in 0..<n {
            let t = Double(i) / 44_100
            let gate = (Int(t * 2) % 7 == 6) ? 0.0 : 1.0     // silences: 0.5 s every 3.5 s
            // A little noise makes the stream incompressible enough to exercise ALAC fully.
            s[2 * i] = Int16(clamping: Int(gate * amp * sin(2 * .pi * 440 * t)) + rnd() / 100)
            s[2 * i + 1] = Int16(clamping: Int(gate * amp * sin(2 * .pi * 660 * t)) + rnd() / 100)
        }
        var clicks: [Int] = []
        var p = 22_050
        while p < n - 22_050 {
            clicks.append(p)
            s[2 * p] = 320; s[2 * p + 1] = -320
            p += 44_100 + 4_410 * (clicks.count % 3)
        }
        return TestSignal(samples: s, clicks: clicks)
    }

    func writeWAV(to url: URL) throws {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let dataBytes = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(2); u32(44_100); u32(44_100 * 4); u16(4); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        samples.withUnsafeBytes { d.append(contentsOf: $0) }
        try d.write(to: url)
    }
}

// MARK: - Clocks

enum WallClock {
    /// NTP seconds (since 1900) of the realtime clock minus host seconds, sampled tightly.
    /// pyatv's timing replies and sync packets use the realtime clock in NTP form.
    static func ntpMinusHost() -> Double {
        var best = Double.infinity, result = 0.0
        for _ in 0..<5 {
            let h0 = HostClock.now()
            var ts = timespec()
            clock_gettime(CLOCK_REALTIME, &ts)
            let h1 = HostClock.now()
            if h1 - h0 < best {
                best = h1 - h0
                let wall = Double(ts.tv_sec) + 2_208_988_800 + Double(ts.tv_nsec) * 1e-9
                result = wall - (h0 + h1) / 2
            }
        }
        return result
    }
}

// MARK: - Statistics helpers

extension Array where Element == Double {
    var mean: Double { isEmpty ? .nan : reduce(0, +) / Double(count) }
    var maxAbs: Double { map { abs($0) }.max() ?? .nan }
    var rms: Double { isEmpty ? .nan : (map { $0 * $0 }.reduce(0, +) / Double(count)).squareRoot() }
    var std: Double {
        guard count > 1 else { return 0 }
        let m = mean
        return (map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(count - 1)).squareRoot()
    }
    func percentile(_ p: Double) -> Double {
        guard !isEmpty else { return .nan }
        let s = sorted()
        return s[Swift.min(s.count - 1, Swift.max(0, Int(Double(s.count - 1) * p)))]
    }
}

func us(_ s: Double) -> String { String(format: "%.1f µs", s * 1e6) }

/// Waits on the main run loop (so main-queue callbacks are delivered) until `done` or timeout.
@discardableResult
func spin(until deadline: Double, _ done: () -> Bool = { false }) -> Bool {
    while HostClock.now() < deadline {
        if done() { return true }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    return done()
}
