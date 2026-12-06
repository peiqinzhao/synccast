import Foundation

// MARK: - Statistics

struct Stat {
    var n = 0, mean = Double.nan, std = Double.nan, min = Double.nan, max = Double.nan, maxAbs = Double.nan, p99Abs = Double.nan
    init(_ xs: [Double]) {
        guard !xs.isEmpty else { return }
        n = xs.count
        mean = xs.reduce(0, +) / Double(n)
        let m = mean
        std = n > 1 ? (xs.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(n - 1)).squareRoot() : 0
        min = xs.min()!; max = xs.max()!
        let a = xs.map { abs($0) }.sorted()
        maxAbs = a.last!
        p99Abs = a[Swift.min(a.count - 1, Int(Double(a.count - 1) * 0.99))]
    }
    /// "mean ± std, [min … max]" in µs.
    var us: String {
        n == 0 ? "no samples" : String(format: "n=%d  mean %+.1f µs  std %.1f µs  min %+.1f  max %+.1f  p99|·| %.1f µs",
                                       n, mean * 1e6, std * 1e6, min * 1e6, max * 1e6, p99Abs * 1e6)
    }
}

extension Array where Element == Double {
    var rms: Double { isEmpty ? .nan : (reduce(0) { $0 + $1 * $1 } / Double(count)).squareRoot() }
    var maxAbs: Double { map { abs($0) }.max() ?? .nan }
}

/// Least-squares slope of y over x.
func slope(_ pts: [(Double, Double)]) -> Double {
    guard pts.count >= 3 else { return .nan }
    let mx = pts.reduce(0) { $0 + $1.0 } / Double(pts.count)
    let my = pts.reduce(0) { $0 + $1.1 } / Double(pts.count)
    var sxx = 0.0, sxy = 0.0
    for (x, y) in pts { sxx += (x - mx) * (x - mx); sxy += (x - mx) * (y - my) }
    return sxx > 0 ? sxy / sxx : .nan
}

// MARK: - Pairing

/// One marker heard by both sinks: `t` = when sink X made it audible, `d` = Y − X.
struct Pair { var id: Int; var t: Double; var d: Double }

/// Pairs every occurrence in `y` with the occurrence of the same marker in `x` nearest in time
/// (markers can legitimately be heard twice by one sink after a backwards re-lock).
func pairs(_ x: SinkResult, _ y: SinkResult, maxGap: Double = 5.0) -> [Pair] {
    var byID: [Int: [Double]] = [:]
    for h in x.hits { byID[h.id, default: []].append(h.t) }
    var out: [Pair] = []
    out.reserveCapacity(y.hits.count)
    for h in y.hits {
        guard let cands = byID[h.id] else { continue }
        var best = cands[0]
        for c in cands where abs(c - h.t) < abs(best - h.t) { best = c }
        if abs(h.t - best) < maxGap { out.append(Pair(id: h.id, t: best, d: h.t - best)) }
    }
    return out.sorted { $0.t < $1.t }
}

/// Errors of a sink against the truth: audible − (capture time + delay(t) + offset(t)).
func truthErrors(_ r: SinkResult, source: SyntheticCaptureSource, target: (Double) -> Double?) -> [Pair] {
    r.hits.compactMap { h in
        guard let extra = target(h.t) else { return nil }
        return Pair(id: h.id, t: h.t, d: h.t - (source.captureTime(marker: h.id) + extra))
    }
}

// MARK: - Settling after an event

struct Settle {
    var event: String
    var at: Double
    var expected: Double
    /// Seconds from the event until the difference stays within 1 ms / 100 µs of the expectation
    /// for the rest of the window (nil: never, or no paired markers).
    var settle1ms: Double?
    var settle100us: Double?
    /// Longest stretch without paired markers after the event (s).
    var gap: Double
    /// Deviation from the expectation over the second half of the window.
    var residual: Stat
    var n: Int
}

func settle(_ p: [Pair], event: String, at t0: Double, until t1: Double, expected: Double) -> Settle {
    let win = p.filter { $0.t >= t0 && $0.t < t1 }
    func settledAt(_ tol: Double) -> Double? {
        guard !win.isEmpty else { return nil }
        if let lastBad = win.lastIndex(where: { abs($0.d - expected) >= tol }) {
            return lastBad + 1 < win.count ? win[lastBad + 1].t - t0 : nil
        }
        return win[0].t - t0
    }
    var gap = 0.0, last = t0
    for q in win { gap = max(gap, q.t - last); last = q.t }
    gap = max(gap, t1 - last)
    let mid = t0 + (t1 - t0) / 2
    let tail = win.filter { $0.t >= mid }.map { $0.d - expected }
    return Settle(event: event, at: t0, expected: expected, settle1ms: settledAt(0.001), settle100us: settledAt(100e-6),
                  gap: gap, residual: Stat(tail), n: win.count)
}

func printSettles(_ rows: [Settle], origin: Double, title: String) {
    line(title)
    line("    t (s)  event                                              expect      settle≤1ms  settle≤100µs  max gap   residual mean / std / max|·| (2nd half)")
    for r in rows {
        let s1 = r.settle1ms.map { String(format: "%7.2f s", $0) } ?? "      -  "
        let s2 = r.settle100us.map { String(format: "%7.2f s", $0) } ?? "      -  "
        let res = r.residual.n == 0 ? "no markers" : String(format: "%+7.1f / %5.1f / %6.1f µs (n=%d)", r.residual.mean * 1e6,
                                                           r.residual.std * 1e6, r.residual.maxAbs * 1e6, r.residual.n)
        line(String(format: "  %7.1f  %-50@ %+8.2f ms  %@   %@   %6.2f s  %@", r.at - origin, r.event as NSString, r.expected * 1e3,
                    s1, s2, r.gap, res))
    }
}

// MARK: - Printing

func header(_ s: String) { print("\n=== \(s) ===") }
func line(_ s: String) { print("  \(s)") }

func fmtUS(_ x: Double) -> String { x.isNaN ? "    -  " : String(format: "%+8.1f", x * 1e6) }

/// Table of a pair series in time bins (relative to `origin`).
func binTable(_ p: [Pair], origin: Double, edges: [Double], title: String) {
    line(title)
    line("     window (s)        n     mean µs    std µs     min µs     max µs")
    for i in 0..<(edges.count - 1) {
        let lo = edges[i], hi = edges[i + 1]
        let s = Stat(p.filter { $0.t - origin >= lo && $0.t - origin < hi }.map(\.d))
        guard s.n > 0 else { continue }
        line(String(format: "  %6.1f … %-6.1f  %6d   %@   %7.1f   %@   %@", lo, hi, s.n, fmtUS(s.mean), s.std * 1e6,
                    fmtUS(s.min), fmtUS(s.max)))
    }
}

func defaultEdges(duration: Double) -> [Double] {
    var e: [Double] = [0, 1, 2, 3, 4, 5, 7.5, 10, 15, 20, 30]
    var t = 60.0
    while t < duration + 30 { e.append(t); t += 30 }
    return e
}

func describe(_ r: SinkResult) -> String {
    String(format: "%@ on %@: %d markers (%d undecodable), underruns %d, relocks %d, lock err rms %.1f µs max %.1f µs, latency %.2f ms, io lead %.2f ms, %.0f Hz%@%@",
           r.label, r.device, r.hits.count, r.rejected, r.underruns, r.relocks, r.lockErrorRMS * 1e6, r.lockErrorMax * 1e6,
           r.latencyMs, r.ioLeadMs, r.deviceRate, r.tapFull ? " (TAP FULL — recording truncated)" : "",
           r.failureTimes.isEmpty ? "" : ", device failures \(r.failureTimes.count) (restarted \(r.restarts)×)")
}

/// Expected markers in [t0, t1) that a sink did not render (ignores suppressed ones).
func missingMarkers(_ r: SinkResult, reference: SinkResult, from t0: Double, to t1: Double) -> [Int] {
    let have = Set(r.hits.map(\.id))
    return reference.hits.filter { $0.t >= t0 && $0.t < t1 && !have.contains($0.id) }.map(\.id)
}

// MARK: - Assertions

final class Checks {
    private(set) var failures: [String] = []
    private(set) var passed = 0
    func check(_ ok: Bool, _ what: String) {
        if ok { passed += 1; print("  ok    \(what)") } else { failures.append(what); print("  FAIL  \(what)") }
    }
}

/// Places where a sink played programme again: a marker heard after a marker with an equal or
/// higher id (ids grow with programme time, so in time order they must strictly increase —
/// across epochs too, since a new epoch only ever continues with newer audio).
func replays(_ r: SinkResult) -> [(t: Double, from: Int, to: Int)] {
    var out: [(Double, Int, Int)] = []
    let h = r.hits.sorted { $0.t < $1.t }
    for i in 1..<max(1, h.count) where h[i].id <= h[i - 1].id { out.append((h[i].t, h[i - 1].id, h[i].id)) }
    return out
}
