import Accelerate
import Foundation

/// Fixed-ratio, linear-phase polyphase FIR sample-rate converter for stereo audio.
///
/// The ratio is the exact rational `outputRate / inputRate = L / M` (e.g. 48 kHz → 44.1 kHz is
/// 147/160), so it is locked to the input clock: no drift estimation, no asynchronous resampling.
/// Output frame `k` (counted from `reset()`) represents the input signal at input-sample position
///
///     τ(k) = k · M / L − delayInputFrames
///
/// which is what the caller uses to time-stamp output (see `inputPosition(ofOutputFrame:)`).
///
/// Prototype filter: Kaiser-windowed sinc, passband to 0.907 × the lower Nyquist (20 kHz for a
/// 44.1 kHz output), stopband from the lower Nyquist at ~100 dB, so nothing folds back into the
/// output band. `process` is real-time safe (no allocation, no locks).
final class PolyphaseResampler {
    let inputRate: Int
    let outputRate: Int
    /// Upsampling factor L and decimation factor M (reduced).
    let up: Int
    let down: Int
    /// Taps per polyphase branch (input-rate taps).
    let tapsPerPhase: Int
    /// Group delay of the filter in input frames (exact, fractional).
    let delayInputFrames: Double
    let isPassthrough: Bool
    /// Upper bound on frames passed to one `process` call.
    let maxInputFrames: Int

    private let coefficients: UnsafeMutablePointer<Float>   // up × tapsPerPhase, each branch time-reversed
    private let historyL: UnsafeMutablePointer<Float>
    private let historyR: UnsafeMutablePointer<Float>
    private let historyCapacity: Int

    // Polyphase position of the next output frame: it needs input up to absolute index `nextInputIndex`,
    // with branch `phase` (0 ..< up).
    private var phase = 0
    private var nextInputIndex: Int64 = 0
    /// Absolute index of the first sample stored in history.
    private var historyBase: Int64 = 0
    private(set) var outputFramesProduced: Int64 = 0
    private(set) var inputFramesConsumed: Int64 = 0

    init(inputRate: Int, outputRate: Int = Int(44_100), maxInputFrames: Int = 16_384) {
        self.inputRate = inputRate
        self.outputRate = outputRate
        self.maxInputFrames = maxInputFrames
        let (l, m) = Self.ratio(input: inputRate, output: outputRate)
        up = l
        down = m
        isPassthrough = (l == 1 && m == 1)

        if isPassthrough {
            tapsPerPhase = 1
            delayInputFrames = 0
        } else {
            // Transition band: [0.907·nyq, nyq] of the lower Nyquist; Kaiser length formula for
            // ~100 dB attenuation, expressed in input-rate taps.
            let nyquist = Double(min(inputRate, outputRate)) / 2
            let transition = nyquist * (1 - 0.907)
            let attenuation = 100.0
            let deltaOmega = 2 * Double.pi * transition / Double(inputRate)
            let length = (attenuation - 7.95) / (2.285 * deltaOmega)
            tapsPerPhase = max(16, Int((length / 8).rounded(.up)) * 8)
            delayInputFrames = (Double(l * tapsPerPhase) - 1) / (2 * Double(l))
        }

        coefficients = .allocate(capacity: up * tapsPerPhase)
        historyCapacity = tapsPerPhase - 1 + maxInputFrames
        historyL = .allocate(capacity: historyCapacity)
        historyR = .allocate(capacity: historyCapacity)
        designFilter()
        reset()
    }

    deinit {
        coefficients.deallocate()
        historyL.deallocate()
        historyR.deallocate()
    }

    /// Reduced L/M. Rates with an unreasonably large L (non-standard, fractional) are approximated
    /// by the best fraction with L ≤ 2048; the caller still time-stamps with the actual `up/down`.
    static func ratio(input: Int, output: Int) -> (Int, Int) {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let g = gcd(output, input)
        var l = output / g, m = input / g
        if l > 2048 {
            // Continued-fraction approximation of output/input with bounded numerator.
            let x = Double(output) / Double(input)
            var best = (Int((x).rounded()), 1)
            var h0 = 0, h1 = 1, k0 = 1, k1 = 0
            var v = x
            for _ in 0..<32 {
                let a = Int(v.rounded(.down))
                let h2 = a * h1 + h0, k2 = a * k1 + k0
                if h2 > 2048 { break }
                best = (h2, k2)
                h0 = h1; h1 = h2; k0 = k1; k1 = k2
                let frac = v - Double(a)
                if frac < 1e-12 { break }
                v = 1 / frac
            }
            l = best.0; m = best.1
        }
        return (l, m)
    }

    private func designFilter() {
        if isPassthrough { coefficients[0] = 1; return }
        let n = up * tapsPerPhase
        let nyquist = Double(min(inputRate, outputRate)) / 2
        let cutoffHz = nyquist * (1 + 0.907) / 2          // centre of the transition band
        let protoRate = Double(inputRate) * Double(up)
        let fc = cutoffHz / protoRate                     // cycles per prototype sample
        let beta = 0.1102 * (100.0 - 8.7)
        let i0Beta = Self.besselI0(beta)
        let centre = Double(n - 1) / 2
        var proto = [Double](repeating: 0, count: n)
        for j in 0..<n {
            let t = Double(j) - centre
            let sinc = t == 0 ? 2 * fc : sin(2 * Double.pi * fc * t) / (Double.pi * t)
            let r = t / centre
            let w = Self.besselI0(beta * (max(0, 1 - r * r)).squareRoot()) / i0Beta
            proto[j] = sinc * w
        }
        // Normalise so each polyphase branch has unity DC gain on average (gain L overall).
        let sum = proto.reduce(0, +)
        let scale = Double(up) / sum
        for p in 0..<up {
            for t in 0..<tapsPerPhase {
                // Branch p tap t multiplies x[i - t]; store reversed for a forward dot product.
                let v = proto[p + t * up] * scale
                coefficients[p * tapsPerPhase + (tapsPerPhase - 1 - t)] = Float(v)
            }
        }
    }

    private static func besselI0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0
        let q = x * x / 4
        for k in 1..<64 {
            term *= q / Double(k * k)
            sum += term
            if term < sum * 1e-17 { break }
        }
        return sum
    }

    /// Clears the filter state; the next output frame is k = 0 and corresponds to input frame 0.
    func reset() {
        historyL.initialize(repeating: 0, count: historyCapacity)
        historyR.initialize(repeating: 0, count: historyCapacity)
        phase = 0
        nextInputIndex = 0
        historyBase = -Int64(tapsPerPhase - 1)
        outputFramesProduced = 0
        inputFramesConsumed = 0
    }

    /// Input-sample position (fractional, counted from `reset()`) represented by output frame `k`.
    @inline(__always)
    func inputPosition(ofOutputFrame k: Int64) -> Double {
        if isPassthrough { return Double(k) }
        // k·M/L computed without overflow for long sessions.
        let whole = (k / Int64(up)) * Int64(down)
        let rem = (k % Int64(up)) * Int64(down)
        return Double(whole) + Double(rem) / Double(up) - delayInputFrames
    }

    /// Maximum output frames that `process` can return for `inputFrames` input frames.
    func maxOutputFrames(forInput inputFrames: Int) -> Int {
        isPassthrough ? inputFrames : (inputFrames * up) / down + 2
    }

    /// Consumes `frameCount` stereo frames from planar `left`/`right` and writes interleaved stereo
    /// output into `output` (capacity `maxOutputFrames(forInput:)` frames). Returns frames written.
    /// RT-safe.
    func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int,
                 output: UnsafeMutablePointer<Float>) -> Int {
        precondition(frameCount <= maxInputFrames)
        if isPassthrough {
            for i in 0..<frameCount {
                output[2 * i] = left[i]
                output[2 * i + 1] = right[i]
            }
            inputFramesConsumed += Int64(frameCount)
            outputFramesProduced += Int64(frameCount)
            return frameCount
        }

        let keep = tapsPerPhase - 1
        // History layout: [keep samples ending at absolute index inputFramesConsumed-1][new input].
        (historyL + keep).update(from: left, count: frameCount)
        (historyR + keep).update(from: right, count: frameCount)
        let newestIndex = inputFramesConsumed + Int64(frameCount) - 1

        var produced = 0
        let taps = vDSP_Length(tapsPerPhase)
        while nextInputIndex <= newestIndex {
            let start = Int(nextInputIndex - historyBase) - keep
            let coeff = coefficients + phase * tapsPerPhase
            var l: Float = 0, r: Float = 0
            vDSP_dotpr(historyL + start, 1, coeff, 1, &l, taps)
            vDSP_dotpr(historyR + start, 1, coeff, 1, &r, taps)
            output[2 * produced] = l
            output[2 * produced + 1] = r
            produced += 1
            phase += down
            nextInputIndex += Int64(phase / up)
            phase %= up
        }

        // Slide: keep the last `keep` input samples at the front.
        historyL.update(from: historyL + frameCount, count: keep)
        historyR.update(from: historyR + frameCount, count: keep)
        inputFramesConsumed += Int64(frameCount)
        historyBase = inputFramesConsumed - Int64(keep)
        outputFramesProduced += Int64(produced)
        return produced
    }
}
