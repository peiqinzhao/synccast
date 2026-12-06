import Foundation

/// One RBJ peaking band for interleaved stereo, transposed direct form II in Double (32 Hz at
/// 44.1 kHz has poles within 0.5 % of z = 1 — Float state would add audible noise there).
struct PeakingBand {
    let sampleRate: Double
    let cosw0: Double
    /// α for the band's octave bandwidth (warp-compensated); independent of gain.
    let alpha: Double
    private(set) var gainDB: Double = 0
    private(set) var active = false
    private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    // Coefficients before the last `advance`; the next block interpolates from them per sample.
    // (Stable coefficient sets form a convex region, so every interpolated set is stable.)
    private var p0 = 1.0, p1 = 0.0, p2 = 0.0, q1 = 0.0, q2 = 0.0
    private var ramping = false
    private var l1 = 0.0, l2 = 0.0, r1 = 0.0, r2 = 0.0

    init(frequency: Double, sampleRate: Double, octaves: Double) {
        self.sampleRate = sampleRate
        let w0 = 2 * Double.pi * min(frequency, sampleRate * 0.49) / sampleRate
        cosw0 = cos(w0)
        let s = sin(w0)
        alpha = s * sinh(log(2) / 2 * octaves * w0 / s)
        setGain(0)
    }

    mutating func setGain(_ dB: Double) {
        gainDB = dB
        let A = pow(10, dB / 40)
        let a0 = 1 + alpha / A
        b0 = (1 + alpha * A) / a0
        b1 = (-2 * cosw0) / a0
        b2 = (1 - alpha * A) / a0
        a1 = (-2 * cosw0) / a0
        a2 = (1 - alpha / A) / a0
    }

    /// Moves the gain one smoothing step toward `target` (dB) and refreshes the coefficients.
    /// Deactivates the band once it sits exactly at 0 dB (identity) and its state has decayed.
    @inline(__always)
    mutating func advance(toward target: Double, smoothing: Double) {
        if gainDB == target {
            if active && target == 0 && abs(l1) + abs(l2) + abs(r1) + abs(r2) < 1e-10 {
                active = false
                l1 = 0; l2 = 0; r1 = 0; r2 = 0
            }
            return
        }
        var next = gainDB + (target - gainDB) * smoothing
        if abs(next - target) < 1e-4 { next = target }
        p0 = b0; p1 = b1; p2 = b2; q1 = a1; q2 = a2
        setGain(next)
        ramping = true        // a band waking from bypass ramps from identity (its state is zero)
        active = true
    }

    @inline(__always)
    mutating func process(_ p: UnsafeMutablePointer<Float>, frames: Int) {
        var l1 = self.l1, l2 = self.l2, r1 = self.r1, r2 = self.r2
        if ramping {
            ramping = false
            let inv = 1.0 / Double(frames)
            let d0 = (self.b0 - p0) * inv, d1 = (self.b1 - p1) * inv, d2 = (self.b2 - p2) * inv
            let e1 = (self.a1 - q1) * inv, e2 = (self.a2 - q2) * inv
            var b0 = p0, b1 = p1, b2 = p2, a1 = q1, a2 = q2
            for i in 0..<frames {
                b0 += d0; b1 += d1; b2 += d2; a1 += e1; a2 += e2
                let xl = Double(p[2 * i]), xr = Double(p[2 * i + 1])
                let yl = b0 * xl + l1
                l1 = b1 * xl - a1 * yl + l2
                l2 = b2 * xl - a2 * yl
                let yr = b0 * xr + r1
                r1 = b1 * xr - a1 * yr + r2
                r2 = b2 * xr - a2 * yr
                p[2 * i] = Float(yl)
                p[2 * i + 1] = Float(yr)
            }
            if !(l1.isFinite && l2.isFinite && r1.isFinite && r2.isFinite) { l1 = 0; l2 = 0; r1 = 0; r2 = 0 }
            self.l1 = l1; self.l2 = l2; self.r1 = r1; self.r2 = r2
            return
        }
        let b0 = self.b0, b1 = self.b1, b2 = self.b2, a1 = self.a1, a2 = self.a2
        for i in 0..<frames {
            let xl = Double(p[2 * i]), xr = Double(p[2 * i + 1])
            let yl = b0 * xl + l1
            l1 = b1 * xl - a1 * yl + l2
            l2 = b2 * xl - a2 * yl
            let yr = b0 * xr + r1
            r1 = b1 * xr - a1 * yr + r2
            r2 = b2 * xr - a2 * yr
            p[2 * i] = Float(yl)
            p[2 * i + 1] = Float(yr)
        }
        if !(l1.isFinite && l2.isFinite && r1.isFinite && r2.isFinite) { l1 = 0; l2 = 0; r1 = 0; r2 = 0 }
        self.l1 = l1; self.l2 = l2; self.r1 = r1; self.r2 = r2
    }

    func magnitudeDB(at frequency: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2)
        let dr = 1 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2)
        return 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
    }
}

/// Look-ahead brick-wall peak limiter (stereo-linked).
///
/// Required gain per frame = ceiling / peak; a sliding minimum over `lookahead + 1` frames
/// followed by a `lookahead`-frame moving average gives a smooth gain curve that is guaranteed
/// to be ≤ the required gain at every delayed sample — so the output never exceeds the ceiling,
/// with no hard clipping and no overshoot. Release is a one-pole return to unity. While no
/// frame in the window exceeds the ceiling the gain is exactly 1.0 and samples pass unchanged
/// (only delayed).
final class Limiter {
    static let lookahead = 64

    let ceiling: Float
    private let release: Double
    private let w = Limiter.lookahead
    private let delay: UnsafeMutablePointer<Float>
    private var delayPos = 0
    private let dqCap = 128
    private let dqVal: UnsafeMutablePointer<Double>
    private let dqIdx: UnsafeMutablePointer<Int>
    private var dqHead = 0, dqTail = 0
    private var index = 0
    private let box: UnsafeMutablePointer<Double>
    private var boxPos = 0
    private var boxSum: Double
    private var nonUnity = 0
    private var env = 1.0
    var minGainSinceReset: Float = 1

    init(sampleRate: Double, ceiling: Float, releaseSeconds: Double = 0.15) {
        self.ceiling = ceiling
        release = 1 - exp(-1 / (releaseSeconds * sampleRate))
        delay = .allocate(capacity: 2 * Limiter.lookahead)
        delay.initialize(repeating: 0, count: 2 * Limiter.lookahead)
        dqVal = .allocate(capacity: 128)
        dqIdx = .allocate(capacity: 128)
        dqVal.initialize(repeating: 1, count: 128)
        dqIdx.initialize(repeating: 0, count: 128)
        box = .allocate(capacity: Limiter.lookahead)
        box.initialize(repeating: 1, count: Limiter.lookahead)
        boxSum = Double(Limiter.lookahead)
    }

    deinit {
        delay.deallocate(); dqVal.deallocate(); dqIdx.deallocate(); box.deallocate()
    }

    func process(_ p: UnsafeMutablePointer<Float>, frames: Int) {
        let mask = dqCap - 1
        let ceil = Double(ceiling)
        var minGain = minGainSinceReset
        for i in 0..<frames {
            let xl = p[2 * i], xr = p[2 * i + 1]
            let peak = Double(max(abs(xl), abs(xr)))
            let req = peak > ceil ? ceil / peak : 1.0

            // Sliding minimum of req over the last w + 1 frames (monotonic deque).
            while dqTail != dqHead && dqVal[(dqTail - 1) & mask] >= req { dqTail -= 1 }
            dqVal[dqTail & mask] = req
            dqIdx[dqTail & mask] = index
            dqTail += 1
            while dqIdx[dqHead & mask] <= index - (w + 1) { dqHead += 1 }
            let held = dqVal[dqHead & mask]
            index += 1
            if dqHead > 1 << 30 { dqHead -= 1 << 30; dqTail -= 1 << 30 }   // keep counters small (mask-compatible)

            if held < env {
                env = held
            } else if env < held {
                env += (held - env) * release
                if held - env < 1e-7 { env = held }
            }

            let old = box[boxPos]
            box[boxPos] = env
            boxPos += 1
            if boxPos == w { boxPos = 0 }
            if old != 1 { nonUnity -= 1 }
            if env != 1 { nonUnity += 1 }
            boxSum += env - old
            var g = 1.0
            if nonUnity == 0 { boxSum = Double(w) } else { g = boxSum / Double(w) }

            let dl = delay[2 * delayPos], dr = delay[2 * delayPos + 1]
            delay[2 * delayPos] = xl
            delay[2 * delayPos + 1] = xr
            delayPos += 1
            if delayPos == w { delayPos = 0 }

            if g == 1 {
                p[2 * i] = dl
                p[2 * i + 1] = dr
            } else {
                // The clamp only absorbs Float rounding of x·g (≤ 1 ulp); g already guarantees the ceiling.
                p[2 * i] = Float(min(max(Double(dl) * g, -ceil), ceil))
                p[2 * i + 1] = Float(min(max(Double(dr) * g, -ceil), ceil))
                if Float(g) < minGain { minGain = Float(g) }
            }
        }
        // Index bookkeeping: the deque compares absolute indexes, rebase occasionally.
        if index > 1 << 40 {
            let shift = index - 4 * w
            var k = dqHead
            while k != dqTail { dqIdx[k & mask] -= shift; k += 1 }
            index -= shift
        }
        minGainSinceReset = minGain
    }
}
