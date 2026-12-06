import Foundation
import ReceiverKit

/// `receiver-probe clocktrace`: offline, deterministic error statistics of the clock estimator
/// over many seeds, under the impaired-test network (2 ms + Exp(3 ms) each way, 3 % 20–60 ms
/// spikes, 3 % +25 ms reorder holds, 3 % loss) and a sender clock drifting by `drift`.
func clockTrace() -> Int32 {
    let phases: [(String, Double, Double)] = [("0–0.5 s", 0, 0.5), ("0.5–1.5 s", 0.5, 1.5), ("1.5–2 s", 1.5, 2), ("2–10 s", 2, 10), ("10–30 s", 10, 30), ("30–60 s", 30, 60), ("60–300 s", 60, 300)]
    for drift in [0.0, 72e-6, 150e-6] {
        var worst = [Double](repeating: 0, count: phases.count)
        var rmsAcc = [Double](repeating: 0, count: phases.count), rmsN = [Int](repeating: 0, count: phases.count)
        var driftErr = 0.0
        for seed: UInt64 in 1...20 {
            let est = ClockEstimator()
            var rng: UInt64 = 0x9E37_79B9 &* seed | 1
            func u() -> Double { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return Double(rng >> 11) / Double(1 << 53) }
            func transit() -> Double? {
                if u() < 0.03 { return nil }
                var d = 0.002 - 0.003 * log(max(1e-12, 1 - u()))
                if u() < 0.03 { d += 0.040 * (0.5 + u()) }
                if u() < 0.03 { d += 0.025 }
                return d
            }
            func sender(_ h: Double) -> Double { h + 777 + drift * (h - 1000) }
            var h = 1000.0, i = 0
            while h < 1300 {
                if let a = transit(), let b = transit() {
                    let t2 = sender(h + a)
                    est.add(ClockSample(t1: h, t2: t2, t3: t2, t4: h + a + b))
                }
                if let m = est.model {
                    let e = m.senderTime(atHost: h) - sender(h)
                    for (k, p) in phases.enumerated() where h - 1000 >= p.1 && h - 1000 < p.2 {
                        worst[k] = max(worst[k], abs(e)); rmsAcc[k] += e * e; rmsN[k] += 1
                    }
                    if h - 1000 > 290 { driftErr = max(driftErr, abs(m.drift - drift)) }
                }
                i += 1
                h += ClockEstimator.requestInterval(sent: i, elapsed: h - 1000)
            }
        }
        var line = String(format: "drift %3.0f ppm, 20 seeds:", drift * 1e6)
        for (k, p) in phases.enumerated() {
            line += String(format: "  %@ max %4.0f rms %3.0f µs", p.0, worst[k] * 1e6, (rmsAcc[k] / Double(max(rmsN[k], 1))).squareRoot() * 1e6)
        }
        print(line + String(format: "  | drift err at 300 s ≤ %.2f ppm", driftErr * 1e6))
    }
    return 0
}
