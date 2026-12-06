import Accelerate
import Foundation
import os

/// Kaiser-windowed-sinc polyphase filter bank for arbitrary-ratio resampling.
///
/// Coefficients are stored as `(phases + 1) × taps` floats; the row for phase `p` holds the
/// kernel for a fractional read position `μ = p / phases`. Positions between two rows are
/// served by linear interpolation of the two kernels (the extra row `phases` makes `μ → 1`
/// seamless). Every row is normalised to exactly unity DC gain.
public final class SincFilterBank: @unchecked Sendable {
    public let taps: Int
    public let phases: Int
    /// −6 dB cutoff in cycles per input sample (0.5 = input Nyquist).
    public let cutoff: Double
    /// Passband edge / stopband edge in cycles per input sample (design targets).
    public let passbandEdge: Double
    public let stopbandEdge: Double
    public let kaiserBeta: Double
    let coefficients: UnsafeMutablePointer<Float>

    /// Number of input frames needed after the read position (filter look-ahead).
    public var lookahead: Int { taps / 2 }

    /// - Parameters:
    ///   - ratio: output rate / input rate. Below 1 the cutoff follows the output Nyquist.
    ///   - baseTaps: taps at ratio ≥ 1 (scaled up by 1/ratio when decimating).
    ///   - attenuationDB: Kaiser design stopband attenuation.
    public init(ratio: Double, baseTaps: Int = 80, phases: Int = 512, attenuationDB: Double = 110) {
        let scale = min(1.0, ratio)
        // Transition band symmetric around the (output-limited) Nyquist frequency:
        // 20 kHz … 24.1 kHz for 44.1 kHz input, i.e. ±0.0465 cycles/sample.
        let halfTransition = 0.0465 * scale
        cutoff = 0.5 * scale
        passbandEdge = cutoff - halfTransition
        stopbandEdge = cutoff + halfTransition
        var t = Int((Double(baseTaps) / scale).rounded(.up))
        t = (t + 3) / 4 * 4
        taps = t
        self.phases = phases
        kaiserBeta = attenuationDB > 50 ? 0.1102 * (attenuationDB - 8.7)
            : (attenuationDB > 21 ? 0.5842 * pow(attenuationDB - 21, 0.4) + 0.07886 * (attenuationDB - 21) : 0)

        let rows = phases + 1
        coefficients = .allocate(capacity: rows * t)
        let half = Double(t / 2)
        let i0Beta = Self.besselI0(kaiserBeta)
        var row = [Double](repeating: 0, count: t)
        for p in 0..<rows {
            let mu = Double(p) / Double(phases)
            var sum = 0.0
            for k in 0..<t {
                // Tap k multiplies input sample (n − half + 1 + k) for output position n + μ.
                let d = Double(k) - half + 1 - mu
                let x = d / half
                var w = 0.0
                if abs(x) < 1 { w = Self.besselI0(kaiserBeta * (1 - x * x).squareRoot()) / i0Beta }
                let arg = 2 * cutoff * d
                let sinc = abs(arg) < 1e-12 ? 1.0 : sin(Double.pi * arg) / (Double.pi * arg)
                row[k] = 2 * cutoff * sinc * w
                sum += row[k]
            }
            for k in 0..<t { coefficients[p * t + k] = Float(row[k] / sum) }
        }
    }

    deinit { coefficients.deallocate() }

    static func besselI0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0
        let q = x * x / 4
        for k in 1..<200 {
            term *= q / Double(k * k)
            sum += term
            if term < sum * 1e-17 { break }
        }
        return sum
    }

    // Filter banks are immutable and shared between sinks with the same design.
    private static let cache = OSAllocatedUnfairLock(initialState: [String: SincFilterBank]())

    public static func shared(ratio: Double, baseTaps: Int = 80, phases: Int = 512, attenuationDB: Double = 110) -> SincFilterBank {
        let scale = min(1.0, ratio)
        let key = "\(Int((scale * 1e6).rounded()))-\(baseTaps)-\(phases)-\(attenuationDB)"
        if let bank = cache.withLock({ $0[key] }) { return bank }
        let bank = SincFilterBank(ratio: ratio, baseTaps: baseTaps, phases: phases, attenuationDB: attenuationDB)
        cache.withLock { $0[key] = bank }
        return bank
    }
}

/// Variable-ratio band-limited resampler for interleaved stereo input → planar stereo output.
///
/// The read position lives in absolute input-frame units (`Int64` frame + fractional part), so
/// a caller can keep it locked to a timeline frame index for hours without precision loss.
/// Input is appended contiguously (frame `nextInputFrame` first); output frame `i` of a
/// `process` call is the band-limited value of the input signal at `position + i·step`.
///
/// Real-time safe after `init`: no allocation, no locks.
public final class PolyphaseResampler {
    public let bank: SincFilterBank
    public let maxOutputFramesPerCall: Int
    public let maxStep: Double

    private let capacity: Int
    private let histL: UnsafeMutablePointer<Float>
    private let histR: UnsafeMutablePointer<Float>
    private let kernel: UnsafeMutablePointer<Float>
    private let half: Int

    /// Absolute input frame stored at history index 0.
    private var baseFrame: Int64 = 0
    /// Valid history length (frames baseFrame ..< baseFrame + filled).
    private var filled: Int = 0
    private var posInt: Int64 = 0
    private var posFrac: Double = 0

    public init(bank: SincFilterBank, maxOutputFramesPerCall: Int = 1024, maxStep: Double) {
        self.bank = bank
        self.maxOutputFramesPerCall = maxOutputFramesPerCall
        self.maxStep = maxStep
        half = bank.taps / 2
        capacity = bank.taps + Int((Double(maxOutputFramesPerCall) * maxStep).rounded(.up)) + 64
        histL = .allocate(capacity: capacity * 2)
        histR = .allocate(capacity: capacity * 2)
        histL.initialize(repeating: 0, count: capacity * 2)
        histR.initialize(repeating: 0, count: capacity * 2)
        kernel = .allocate(capacity: bank.taps)
        kernel.initialize(repeating: 0, count: bank.taps)
    }

    deinit {
        histL.deallocate(); histR.deallocate(); kernel.deallocate()
    }

    /// Integer and fractional part of the read position (input frames).
    public var position: (frame: Int64, fraction: Double) { (posInt, posFrac) }
    public var positionDouble: Double { Double(posInt) + posFrac }

    /// Absolute index of the next input frame `append` expects.
    public var nextInputFrame: Int64 { baseFrame + Int64(filled) }

    /// Moves the read position and discards history; the next appended frame must be
    /// `nextInputFrame` (= first frame of the new filter window).
    public func reset(frame: Int64, fraction: Double) {
        var f = frame, fr = fraction
        if fr >= 1 || fr < 0 { let c = fr.rounded(.down); f += Int64(c); fr -= c }
        posInt = f
        posFrac = fr
        baseFrame = f - Int64(half) + 1
        filled = 0
    }

    public func reset(position: Double) {
        let i = position.rounded(.down)
        reset(frame: Int64(i), fraction: position - i)
    }

    /// Input frames that must still be appended before `process(outputFrames:step:)` can run.
    public func inputFramesNeeded(outputFrames: Int, step: Double) -> Int {
        guard outputFrames > 0 else { return 0 }
        let lastPos = posFrac + Double(outputFrames - 1) * step
        // +1 frame margin for accumulated rounding in the per-frame position update.
        let endExclusive = posInt + Int64(lastPos.rounded(.down)) + Int64(half) + 2
        return max(0, Int(endExclusive - nextInputFrame))
    }

    /// Appends interleaved stereo frames (de-interleaved into the history).
    public func append(interleaved src: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        makeRoom(frames)
        var split = DSPSplitComplex(realp: histL + filled, imagp: histR + filled)
        src.withMemoryRebound(to: DSPComplex.self, capacity: frames) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(frames))
        }
        filled += frames
    }

    /// Appends `frames` of silence.
    public func appendSilence(frames: Int) {
        guard frames > 0 else { return }
        makeRoom(frames)
        memset(histL + filled, 0, frames * MemoryLayout<Float>.size)
        memset(histR + filled, 0, frames * MemoryLayout<Float>.size)
        filled += frames
    }

    private func makeRoom(_ frames: Int) {
        if filled + frames <= capacity { return }
        // Keep only what the filter window at the current position can still reach.
        let keepFrom = max(0, min(filled, Int(posInt - baseFrame) - half + 1))
        let keep = filled - keepFrom
        if keepFrom > 0 && keep > 0 {
            memmove(histL, histL + keepFrom, keep * MemoryLayout<Float>.size)
            memmove(histR, histR + keepFrom, keep * MemoryLayout<Float>.size)
        }
        baseFrame += Int64(keepFrom)
        filled = keep
        precondition(filled + frames <= capacity * 2, "resampler history overflow")
    }

    /// Renders `n` output frames (n ≤ maxOutputFramesPerCall) at a constant `step` (input frames
    /// per output frame) and advances the read position by `n·step`. Missing input reads as 0.
    public func process(outputFrames n: Int, step: Double,
                        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        guard n > 0 else { return }
        let taps = bank.taps
        let phases = Double(bank.phases)
        let coeffs = bank.coefficients
        let tapsLen = vDSP_Length(taps)
        let validEnd = baseFrame + Int64(filled)
        var pi = posInt
        var pf = posFrac
        for i in 0..<n {
            let windowStart = pi - Int64(half) + 1
            if windowStart >= baseFrame && windowStart + Int64(taps) <= validEnd {
                let phase = pf * phases
                let p0 = Int(phase)
                var frac = Float(phase - Double(p0))
                let c0 = coeffs + p0 * taps
                vDSP_vintb(c0, 1, c0 + taps, 1, &frac, kernel, 1, tapsLen)
                let off = Int(windowStart - baseFrame)
                var l: Float = 0, r: Float = 0
                vDSP_dotpr(kernel, 1, histL + off, 1, &l, tapsLen)
                vDSP_dotpr(kernel, 1, histR + off, 1, &r, tapsLen)
                left[i] = l
                right[i] = r
            } else {
                left[i] = 0
                right[i] = 0
            }
            pf += step
            if pf >= 1 {
                let c = pf.rounded(.down)
                pi += Int64(c)
                pf -= c
            }
        }
        posInt = pi
        posFrac = pf
    }
}
