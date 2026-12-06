import Foundation

/// Tracks the sender's "frame A is heard at sender time S" relation from its sync packets
/// (A already includes the RAOP latency rule, see `RAOPPlayout`).
///
/// Sync packets carry sender-generated timestamps, so network jitter does not affect them; what
/// varies is the sender's own consistency. A least-squares line over the last 64 points gives
/// the intercept and the sender's frames-per-sender-second; a deviation above 20 ms, or three
/// consecutive same-sign deviations above max(0.2 ms, 5σ), is a deliberate re-anchor and
/// restarts the fit (a sender adjusting its delay without FLUSH is followed within ~3 s).
public final class SyncTracker {
    struct Point { var frame: Int64; var senderTime: Double }

    let nominalRate: Double
    public private(set) var rate: Double
    public private(set) var isValid = false
    public private(set) var reanchors = 0
    public private(set) var residualRMS: Double = 0
    public private(set) var pointCount = 0

    private var points: [Point] = []
    private var pending: [Point] = []
    private var refFrame: Int64 = 0        // fit line: s = refTime + (f − refFrame) / rate
    private var refTime: Double = 0
    private let maxPoints = 64

    /// Fit the sender's rate early (≥ 4 points over ≥ 3 s) when its points are collinear within
    /// 20 µs. Meant for senders known to derive sync packets from a smoothed clock (SyncCast).
    public let earlyRateFit: Bool

    public init(nominalRate: Double = RAOPPlayout.sampleRate, earlyRateFit: Bool = false) {
        self.nominalRate = nominalRate
        self.earlyRateFit = earlyRateFit
        rate = nominalRate
        points.reserveCapacity(maxPoints + 1)
        pending.reserveCapacity(4)
    }

    public func reset() {
        points.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        isValid = false
        rate = nominalRate
        residualRMS = 0
        pointCount = 0
    }

    @inline(__always) public func senderTime(atFrame f: Double) -> Double {
        refTime + (f - Double(refFrame)) / rate
    }

    @inline(__always) public func frame(atSenderTime s: Double) -> Double {
        Double(refFrame) + (s - refTime) * rate
    }

    /// Returns true when the relation was (re)established discontinuously.
    @discardableResult
    public func add(frame: Int64, senderTime: Double) -> Bool {
        let p = Point(frame: frame, senderTime: senderTime)
        guard isValid else {
            restart(with: [p])
            return true
        }
        let deviation = senderTime - self.senderTime(atFrame: Double(frame))
        if abs(deviation) > 0.020 {
            reanchors += 1
            restart(with: [p])
            return true
        }
        let small = max(0.0002, 5 * residualRMS)
        if abs(deviation) > small {
            if let last = pending.last, (last.senderTime - self.senderTime(atFrame: Double(last.frame))).sign != deviation.sign {
                pending.removeAll(keepingCapacity: true)
            }
            pending.append(p)
            if pending.count >= 3 {
                reanchors += 1
                let pts = pending
                restart(with: pts)
                return true
            }
            return false
        }
        pending.removeAll(keepingCapacity: true)
        points.append(p)
        if points.count > maxPoints { points.removeFirst() }
        refit()
        return false
    }

    private func restart(with pts: [Point]) {
        points.removeAll(keepingCapacity: true)
        points.append(contentsOf: pts)
        pending.removeAll(keepingCapacity: true)
        rate = nominalRate
        isValid = true
        refit()
    }

    private func refit() {
        let n = points.count
        pointCount = n
        guard n > 0 else { return }
        let f0 = points[n - 1].frame
        // Work in frames relative to the newest point to keep the doubles small.
        var mf = 0.0, ms = 0.0
        for p in points { mf += Double(p.frame - f0); ms += p.senderTime }
        mf /= Double(n); ms /= Double(n)
        let span = Double(points[n - 1].frame - points[0].frame) / nominalRate
        var r = nominalRate
        // With the nominal rate the line goes through the points' centroid, so an unknown rate
        // offset ε costs ε·(n−1)/2 seconds at the newest point (130 µs for 37 ppm at n = 8,
        // measured end to end with our sender). With `earlyRateFit` (SyncCast senders, whose sync
        // points lie on a line within µs) the fitted rate is used after ≈3 s if it differs from
        // nominal by > 3 standard errors and the points scatter < 20 µs. Other senders keep the
        // original rule (8 points over 8 s): pyatv's points are clean too (≈4 µs), but an A/B
        // over 18 impaired runs could not rule out a ~50 µs shift, and they gain nothing from it.
        if n >= 4, span >= 3 {
            var sxx = 0.0, sxy = 0.0
            for p in points {
                let x = Double(p.frame - f0) - mf
                sxx += x * x
                sxy += x * (p.senderTime - ms)
            }
            if sxx > 0, sxy > 0 {
                let fitted = sxx / sxy
                var significant = n >= 8 && span >= 8
                if !significant && earlyRateFit {
                    let b = sxy / sxx   // sender seconds per frame
                    var ssr = 0.0
                    for p in points {
                        let e = p.senderTime - (ms + b * (Double(p.frame - f0) - mf))
                        ssr += e * e
                    }
                    let scatter = (ssr / Double(n - 2)).squareRoot()
                    significant = scatter < 20e-6 && abs(b - 1 / nominalRate) > 3 * max(scatter, 5e-6) / sxx.squareRoot()
                }
                if significant, abs(fitted / nominalRate - 1) < 300e-6 { r = fitted }
            }
        }
        rate = r
        refFrame = f0
        refTime = ms + (0 - mf) / r
        var ss = 0.0
        for p in points {
            let e = p.senderTime - senderTime(atFrame: Double(p.frame))
            ss += e * e
        }
        residualRMS = (ss / Double(n)).squareRoot()
    }
}
