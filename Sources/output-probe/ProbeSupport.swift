import Foundation
import SyncCastCore

/// Assertion bookkeeping shared by all probe sections.
enum Probe {
    nonisolated(unsafe) static var failures: [String] = []
    nonisolated(unsafe) static var passes = 0

    static func check(_ condition: Bool, _ what: String) {
        if condition {
            passes += 1
            print("  ok    \(what)")
        } else {
            failures.append(what)
            print("  FAIL  \(what)")
        }
    }

    static func section(_ title: String) {
        print("\n== \(title) ==")
    }

    static func note(_ s: String) { print("        \(s)") }
}

func dB(_ ratio: Double) -> Double { 20 * log10(max(ratio, 1e-300)) }
func powerDB(_ ratio: Double) -> Double { 10 * log10(max(ratio, 1e-300)) }

func fmtTime(_ s: Double) -> String {
    let a = abs(s)
    if a < 1e-3 { return String(format: "%+.1f µs", s * 1e6) }
    return String(format: "%+.3f ms", s * 1e3)
}

struct Stats {
    var values: [Double]
    init(_ v: [Double]) { values = v }
    var count: Int { values.count }
    var mean: Double { values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count) }
    var rms: Double { values.isEmpty ? 0 : (values.reduce(0) { $0 + $1 * $1 } / Double(values.count)).squareRoot() }
    var maxAbs: Double { values.map { abs($0) }.max() ?? 0 }
    var std: Double {
        guard values.count > 1 else { return 0 }
        let m = mean
        return (values.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(values.count - 1)).squareRoot()
    }
    func percentileAbs(_ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.map { abs($0) }.sorted()
        return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
    }
}

/// Hann-shaped positive pulse used as a timing marker; symmetric, so its centroid is its centre.
enum Pulse {
    static let halfWidth = 32
    /// Markers sit on timeline frames `offset + k·spacing` (every 100 ms at 44.1 kHz).
    static let spacing: Int64 = 4_410
    static let offset: Int64 = 2_205

    /// Value at timeline frame `n` of a pulse centred on frame `center`.
    @inline(__always)
    static func value(_ n: Int64, center: Int64, amplitude: Float) -> Float {
        let d = n - center
        if d <= -Int64(halfWidth) || d >= Int64(halfWidth) { return 0 }
        return amplitude * Float(0.5 + 0.5 * cos(Double.pi * Double(d) / Double(halfWidth)))
    }

    /// Finds pulse centroids (in sample-index units) in a recorded signal.
    static func detect(_ x: [Float], threshold: Float, minSpacing: Int) -> [Double] {
        var out: [Double] = []
        var i = 0
        while i < x.count {
            if x[i] > threshold {
                // Local window around the maximum.
                var peak = i
                var j = i
                while j < min(x.count, i + minSpacing / 2) { if x[j] > x[peak] { peak = j }; j += 1 }
                let w = Int(Double(halfWidth) * 2.5)
                let lo = max(0, peak - w), hi = min(x.count - 1, peak + w)
                var s = 0.0, sw = 0.0
                let floor = Double(x[peak]) * 0.02
                for k in lo...hi where Double(x[k]) > floor {
                    let v = Double(x[k]) - floor
                    s += v * Double(k)
                    sw += v
                }
                if sw > 0 && peak - w >= 0 && peak + w < x.count { out.append(s / sw) }
                i = peak + minSpacing / 2
            } else {
                i += 1
            }
        }
        return out
    }
}
