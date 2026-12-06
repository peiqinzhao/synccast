import Foundation

/// One RAOP timing exchange. Host times are `HostClock` seconds; sender times are seconds of the
/// sender's NTP clock relative to a per-session base (see `RTPStream.senderSeconds`).
public struct ClockSample {
    public var t1: Double   // host: request left
    public var t2: Double   // sender: request arrived
    public var t3: Double   // sender: reply left
    public var t4: Double   // host: reply arrived (kernel receive timestamp)

    public init(t1: Double, t2: Double, t3: Double, t4: Double) { self.t1 = t1; self.t2 = t2; self.t3 = t3; self.t4 = t4 }

    /// Network round trip without the sender's turnaround.
    public var rtt: Double { (t4 - t1) - (t3 - t2) }
    /// sender − host, exact if both directions take the same time; error ≤ rtt / 2.
    public var offset: Double { ((t2 - t1) + (t3 - t4)) / 2 }
    public var mid: Double { (t1 + t4) / 2 }
    /// One-way "delays" as measured across the two clocks: forward = θ(t1) + d_out,
    /// backward = d_in − θ(t4), where θ = sender − host.
    var forward: Double { t2 - t1 }
    var backward: Double { t4 - t3 }
}

/// Estimates `sender = host + offset + drift · (host − hostRef)` from RAOP timing exchanges.
///
/// Network queueing only ever ADDS delay, and on Wi-Fi it is large, heavy-tailed and different
/// in each direction. Instead of trusting samples whose round trip happened to be short in both
/// directions (rare), the two one-way series are treated separately:
///  * drift: the lower convex hull of each one-way series over the window (Moon/Skelly/Towsley's
///    LP skew estimator — the line under all points, tightest at the window's centre); the two
///    slopes (+drift and −drift) are averaged;
///  * offset: each one-way series is detrended with that drift and its minimum over the last
///    60 s taken; offset = (min forward − min backward) / 2. Each minimum only needs ONE packet
///    that crossed its direction without queueing.
/// Only symmetric *minimum* path delays are assumed (unavoidable without hardware timestamps).
/// The published model then follows the estimate with a first-order loop (running average
/// during start-up, then a 4 s time constant, 15 s after the first minute) so sinks see smooth
/// refinements; errors above `stepThreshold` are stepped.
public final class ClockEstimator {
    public struct Model {
        public var hostRef: Double
        public var offset: Double
        public var drift: Double

        @inline(__always) public func senderTime(atHost h: Double) -> Double { h + offset + drift * (h - hostRef) }
        @inline(__always) public func hostTime(atSender s: Double) -> Double {
            // s = h + offset + drift·(h − hostRef)  ⇒  h = (s − offset + drift·hostRef) / (1 + drift)
            (s - offset + drift * hostRef) / (1 + drift)
        }
    }

    public private(set) var model: Model?
    public private(set) var minRTT: Double = .nan
    /// RMS deviation of the best-RTT quarter of samples from the model (a quality indicator).
    public private(set) var residualRMS: Double = .nan
    public private(set) var accepted = 0
    public private(set) var rejected = 0
    public private(set) var steps = 0
    public private(set) var firstOffset: Double = .nan
    public private(set) var estimatedDrift = 0.0

    public var windowSeconds = 240.0
    public var offsetWindowSeconds = 60.0
    public var maxSamples = 600
    /// Time constant of the published model's tracking loop (s): short while converging, long
    /// once a minute of data exists (the minimum-based estimate jumps by up to a few hundred µs
    /// on bad Wi-Fi when its best sample leaves the window; sinks should not follow that).
    public var trackingTimeConstant = 4.0
    public var steadyTimeConstant = 15.0
    public var stepThreshold = 0.010
    public var maxDrift = 500e-6

    private var samples: [ClockSample] = []
    private var driftKnownSince: Int?     // `accepted` when a drift estimate first became usable
    private var lastUpdate: Double?

    public init() {
        samples.reserveCapacity(maxSamples + 1)
    }

    public var isReady: Bool { model != nil }
    public var sampleCount: Int { samples.count }

    public func reset() {
        samples.removeAll(keepingCapacity: true)
        model = nil
        accepted = 0
        minRTT = .nan
        residualRMS = .nan
        firstOffset = .nan
        estimatedDrift = 0
        driftKnownSince = nil
        lastUpdate = nil
    }

    /// Recommended interval before the next timing request, given how long we have been at it:
    /// dense at first (the first frames play ≈2 s after RECORD), then twice a second (32-byte
    /// packets; more samples = better one-way minima on a jittery network).
    public static func requestInterval(sent: Int, elapsed: Double) -> Double {
        if sent < 20 { return 0.1 }
        if elapsed < 30 { return 0.25 }
        return 0.5
    }

    /// Adds a sample. Returns true when the published model stepped (or was first established).
    @discardableResult
    public func add(_ s: ClockSample) -> Bool {
        let rtt = s.rtt
        guard s.t4 >= s.t1, rtt > -0.0005, rtt < 0.5, s.t3 >= s.t2 - 0.001 else {
            rejected += 1
            return false
        }
        samples.append(s)
        let now = s.t4
        while samples.count > maxSamples || (samples.count > 8 && samples[0].t4 < now - windowSeconds) {
            samples.removeFirst()
        }
        accepted += 1
        let (offset, drift) = estimate(now: now)

        defer { updateResidual() }
        guard let m = model else {
            model = Model(hostRef: now, offset: offset, drift: drift)
            firstOffset = offset
            lastUpdate = now
            return true
        }
        let current = m.senderTime(atHost: now) - now
        let error = offset - current
        if abs(error) > stepThreshold {
            steps += 1
            model = Model(hostRef: now, offset: offset, drift: drift)
            return true
        }
        // Follow the raw estimate until the drift is known (its window is short then), then
        // average from that point on, settling at `trackingGain`.
        let dt = min(max(now - (lastUpdate ?? now), 0.05), 5)
        lastUpdate = now
        let span = samples[samples.count - 1].t4 - samples[0].t1
        let loopGain = 1 - exp(-dt / (span >= 60 ? steadyTimeConstant : trackingTimeConstant))
        let gain = driftKnownSince.map { max(loopGain, 1.0 / Double(accepted - $0 + 1)) } ?? max(loopGain, 1.0 / Double(accepted))
        model = Model(hostRef: now, offset: current + gain * error, drift: drift)
        return false
    }

    // MARK: - Estimation

    private func estimate(now: Double) -> (offset: Double, drift: Double) {
        var dmin = Double.infinity
        for s in samples { dmin = min(dmin, s.rtt) }
        minRTT = dmin
        let span = samples[samples.count - 1].t4 - samples[0].t1

        // Drift from the two lower hulls, once the window spans ≥ 10 s. (An earlier "both hulls
        // agree" shortcut was unsafe: their errors can cancel in the agreement test while adding
        // in the estimate.)
        var drift = estimatedDrift
        let driftKnown = span >= 10
        if driftKnown, samples.count >= 10,
           let sf = hullSlope(samples.map { ($0.t1, $0.forward) }),
           let sb = hullSlope(samples.map { ($0.t4, $0.backward) }) {
            let d = (sf - sb) / 2
            if abs(d) <= maxDrift { drift = d }
            estimatedDrift = drift
        }
        if driftKnown, driftKnownSince == nil { driftKnownSince = accepted }

        // Offset from detrended one-way minima. The window grows with confidence in the drift:
        // 6 s before it is known (an unknown 50 ppm costs ≤ 0.15 ms), 15 s during the first
        // minute (a ±15 ppm early drift error costs ≤ 0.2 ms), then 60 s.
        let window = !driftKnown ? 6.0 : (span < 60 ? 15.0 : offsetWindowSeconds)
        var minF = Double.infinity, minB = Double.infinity
        var minF2 = Double.infinity, minB2 = Double.infinity
        var n = 0
        for s in samples where s.t4 >= now - window {
            let f = s.forward - drift * (s.t1 - now)
            let b = s.backward + drift * (s.t4 - now)
            if f < minF { minF2 = minF; minF = f } else if f < minF2 { minF2 = f }
            if b < minB { minB2 = minB; minB = b } else if b < minB2 { minB2 = b }
            n += 1
        }
        // A minimum far below the runner-up is not physical (a bogus or mismatched timestamp):
        // fall back to the second-smallest then.
        if n >= 10, minF2 - minF > 0.0005 { minF = minF2 }
        if n >= 10, minB2 - minB > 0.0005 { minB = minB2 }
        return ((minF - minB) / 2, drift)
    }

    /// Slope of the lower convex hull edge spanning the mean x (the LP solution of "the line
    /// below all points that is closest to them on average").
    private func hullSlope(_ pts: [(Double, Double)]) -> Double? {
        guard pts.count >= 3 else { return nil }
        let x0 = pts[0].0
        let p = pts.map { ($0.0 - x0, $0.1) }.sorted { $0.0 < $1.0 }
        var hull: [(Double, Double)] = []
        hull.reserveCapacity(p.count)
        for q in p {
            while hull.count >= 2 {
                let a = hull[hull.count - 2], b = hull[hull.count - 1]
                // Remove b if it lies on or above segment a→q (lower hull keeps convex-down turns).
                let cross = (b.0 - a.0) * (q.1 - a.1) - (b.1 - a.1) * (q.0 - a.0)
                if cross <= 0 { hull.removeLast() } else { break }
            }
            hull.append(q)
        }
        guard hull.count >= 2 else { return nil }
        let xbar = p.reduce(0) { $0 + $1.0 } / Double(p.count)
        for i in 0..<(hull.count - 1) where hull[i].0 <= xbar && hull[i + 1].0 >= xbar {
            let dx = hull[i + 1].0 - hull[i].0
            return dx > 0 ? (hull[i + 1].1 - hull[i].1) / dx : nil
        }
        return nil
    }

    private func updateResidual() {
        guard let m = model, samples.count >= 4 else { return }
        let sorted = samples.sorted { $0.rtt < $1.rtt }
        let best = sorted.prefix(max(2, sorted.count / 4))
        var ss = 0.0
        for s in best {
            let e = s.offset - (m.senderTime(atHost: s.mid) - s.mid)
            ss += e * e
        }
        residualRMS = (ss / Double(best.count)).squareRoot()
    }
}
