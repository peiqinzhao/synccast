import Foundation
import LocalOutputKit

/// Drives a resampler with an analytic input signal and compares every output sample with the
/// exact value of that signal at the resampler's (fractional) read position. This measures
/// filter quality *and* position tracking at once: a timing error of δ frames shows up as a
/// phase error proportional to δ·f.
struct ResamplerHarness {
    let resampler: PolyphaseResampler
    let inRate: Double
    let signal: (Double) -> Double          // value at continuous input position (frames)
    private var scratch: [Float]

    init(outRate: Double, inRate: Double = 44_100, baseTaps: Int = 80, phases: Int = 512, attenuation: Double = 110,
         signal: @escaping (Double) -> Double) {
        let bank = SincFilterBank(ratio: outRate / inRate, baseTaps: baseTaps, phases: phases, attenuationDB: attenuation)
        resampler = PolyphaseResampler(bank: bank, maxOutputFramesPerCall: 1024, maxStep: inRate / outRate * 1.01)
        self.inRate = inRate
        self.signal = signal
        scratch = [Float](repeating: 0, count: 2 * (bank.taps + 8192))
    }

    mutating func feed(outputFrames n: Int, step: Double) {
        let need = resampler.inputFramesNeeded(outputFrames: n, step: step)
        guard need > 0 else { return }
        if scratch.count < need * 2 { scratch = [Float](repeating: 0, count: need * 2) }
        let start = resampler.nextInputFrame
        for i in 0..<need {
            let v = Float(signal(Double(start + Int64(i))))
            scratch[2 * i] = v
            scratch[2 * i + 1] = -v
        }
        scratch.withUnsafeBufferPointer { resampler.append(interleaved: $0.baseAddress!, frames: need) }
    }

    /// Runs `totalOut` output frames in calls of `chunk` with a per-call step from `stepAt(outputIndex)`.
    /// Returns output (left), the exact read position of every output frame, and right-channel sanity.
    mutating func run(totalOut: Int, chunk: Int, startPosition: Double, stepAt: (Int) -> Double)
        -> (out: [Float], positions: [Double], rightMismatch: Float) {
        resampler.reset(position: startPosition)
        var out = [Float](repeating: 0, count: totalOut)
        var right = [Float](repeating: 0, count: chunk)
        var positions = [Double](repeating: 0, count: totalOut)
        var o = 0
        var mismatch: Float = 0
        while o < totalOut {
            let n = min(chunk, totalOut - o)
            let step = stepAt(o)
            feed(outputFrames: n, step: step)
            let (pi, pf) = resampler.position
            var acc = pf
            var base = pi
            for i in 0..<n {
                positions[o + i] = Double(base) + acc
                acc += step
                if acc >= 1 { let c = acc.rounded(.down); base += Int64(c); acc -= c }
            }
            out.withUnsafeMutableBufferPointer { ob in
                right.withUnsafeMutableBufferPointer { rb in
                    resampler.process(outputFrames: n, step: step, left: ob.baseAddress! + o, right: rb.baseAddress!)
                }
            }
            for i in 0..<n { mismatch = max(mismatch, abs(out[o + i] + right[i])) }
            o += n
        }
        return (out, positions, mismatch)
    }
}

/// Least-squares fit of `out` against the exact analytic signal (in-phase) and its quadrature.
/// Returns gain (dB), timing error (frames of input) and residual power relative to the fitted
/// signal (THD+N, dB).
func analyse(out: [Float], positions: [Double], range: Range<Int>, inPhase: (Double) -> Double, quadrature: (Double) -> Double,
             freqCyclesPerInputFrame: Double) -> (gainDB: Double, timingFrames: Double, thdnDB: Double) {
    var sii = 0.0, sqq = 0.0, siq = 0.0, soi = 0.0, soq = 0.0
    for k in range {
        let i = inPhase(positions[k]), q = quadrature(positions[k]), o = Double(out[k])
        sii += i * i; sqq += q * q; siq += i * q; soi += o * i; soq += o * q
    }
    let det = sii * sqq - siq * siq
    let a = (soi * sqq - soq * siq) / det
    let b = (soq * sii - soi * siq) / det
    var res = 0.0, sig = 0.0
    for k in range {
        let fit = a * inPhase(positions[k]) + b * quadrature(positions[k])
        let e = Double(out[k]) - fit
        res += e * e
        sig += fit * fit
    }
    let gain = (a * a + b * b).squareRoot()
    // in-phase = sin(ωp), quadrature = cos(ωp): a·sin + b·cos = g·sin(ωp + φ); φ = atan2(b, a).
    let phi = atan2(b, a)
    let timing = phi / (2 * Double.pi * freqCyclesPerInputFrame)
    return (dB(gain), timing, powerDB(res / sig))
}

func runResamplerTests() {
    Probe.section("Resampler: windowed-sinc polyphase, variable ratio (pure DSP)")
    let bank = SincFilterBank(ratio: 48_000 / 44_100)
    Probe.note(String(format: "design: %d taps × %d phases, Kaiser β=%.2f, passband ≤ %.0f Hz, stopband ≥ %.0f Hz (44.1 kHz in)",
                      bank.taps, bank.phases, bank.kaiserBeta, bank.passbandEdge * 44_100, bank.stopbandEdge * 44_100))

    // --- 1. Tones through several conversions with a varying ratio (±300 ppm wobble).
    let inRate = 44_100.0
    let outRates: [Double] = [48_000, 44_100, 96_000, 88_200, 192_000, 32_000, 22_050, 16_000]
    var worstTHDN = -999.0, worstGain = 0.0, worstTiming = 0.0
    print("        out rate   tone     gain dB    THD+N dB   timing err (frames)")
    for outRate in outRates {
        let passEdge = min(20_000, 0.4535 * outRate)
        let tones = [100.0, 1_000, 5_000, 10_000, 15_000, 18_000, 19_500, 20_000].filter { $0 <= passEdge * 0.999 }
        for f in tones {
            let w = 2 * Double.pi * f / inRate
            let amp = 0.5
            var h = ResamplerHarness(outRate: outRate, signal: { amp * sin(w * $0 + 0.3) })
            let nominal = inRate / outRate
            let totalOut = Int(outRate * 0.6)
            let (out, pos, rightMismatch) = h.run(totalOut: totalOut, chunk: 512, startPosition: 1_000_000.37) { o in
                nominal * (1 + 300e-6 * sin(2 * Double.pi * Double(o) / outRate * 3))
            }
            let r = analyse(out: out, positions: pos, range: 200..<(totalOut - 200),
                            inPhase: { amp * sin(w * $0 + 0.3) }, quadrature: { amp * cos(w * $0 + 0.3) },
                            freqCyclesPerInputFrame: f / inRate)
            print(String(format: "        %6.0f  %7.0f Hz  %+9.5f  %9.1f   %+.2e", outRate, f, r.gainDB, r.thdnDB, r.timingFrames))
            if rightMismatch > 1e-6 { Probe.check(false, "right channel mirrors left (\(rightMismatch))") }
            if f <= 18_000 && f <= passEdge * 0.9 {
                worstTHDN = max(worstTHDN, r.thdnDB)
                worstGain = max(worstGain, abs(r.gainDB))
                worstTiming = max(worstTiming, abs(r.timingFrames))
            }
        }
    }
    Probe.check(worstTHDN < -100, String(format: "THD+N ≤ −100 dB for all tones ≤ 18 kHz, all ratios, varying ratio (worst %.1f dB)", worstTHDN))
    Probe.check(worstGain < 0.001, String(format: "passband ripple < 0.001 dB up to 18 kHz (worst %.5f dB)", worstGain))
    Probe.check(worstTiming < 1e-4, String(format: "position/timing error < 1e-4 frames (worst %.2e frames = %.2f ns)", worstTiming, worstTiming / inRate * 1e9))

    // --- 2. Stopband: tones above the output Nyquist must not alias back (decimation), and
    //        images of in-band tones must not appear (interpolation; covered by THD+N above).
    print("        alias rejection (tone above output Nyquist → output level):")
    var worstAlias = -999.0
    for (outRate, f) in [(16_000.0, 10_000.0), (22_050.0, 13_000.0), (32_000.0, 19_000.0), (16_000.0, 15_000.0), (44_100.0 * 0.999, 22_000.0)] {
        guard f >= (0.5465 * min(outRate, inRate)) || outRate >= inRate * 0.99 else { continue }
        let w = 2 * Double.pi * f / inRate
        var h = ResamplerHarness(outRate: outRate, signal: { 0.5 * sin(w * $0) })
        let totalOut = Int(outRate * 0.5)
        let (out, _, _) = h.run(totalOut: totalOut, chunk: 700, startPosition: 12_345.6) { _ in inRate / outRate }
        var p = 0.0
        for k in 200..<(totalOut - 200) { p += Double(out[k]) * Double(out[k]) }
        p /= Double(totalOut - 400)
        let rel = powerDB(p / (0.5 * 0.5 / 2))
        print(String(format: "          %6.0f Hz out, %6.0f Hz tone: %7.1f dB", outRate, f, rel))
        if f >= 0.5465 * min(outRate, inRate) * 1.05 { worstAlias = max(worstAlias, rel) }
    }
    Probe.check(worstAlias < -100, String(format: "stopband rejection > 100 dB (worst %.1f dB)", worstAlias))

    // --- 3. Log sweep 20 Hz → 20 kHz at 44.1→48 kHz with a ratio that wobbles ±500 ppm,
    //        evaluated per 20 ms segment against the exact sweep: passband response and THD+N.
    do {
        let f0 = 20.0, f1 = 20_000.0, T = 4.0
        let k = log(f1 / f0)
        let phase: (Double) -> Double = { pos in let t = pos / inRate; return 2 * Double.pi * f0 * T / k * (exp(t * k / T) - 1) }
        let inst: (Double) -> Double = { pos in f0 * exp(pos / inRate * k / T) }
        let outRate = 48_000.0
        var h = ResamplerHarness(outRate: outRate, signal: { $0 < 0 ? 0 : 0.5 * sin(phase($0)) })
        let totalOut = Int(outRate * T)
        let (out, pos, _) = h.run(totalOut: totalOut, chunk: 480, startPosition: 0) { o in
            inRate / outRate * (1 + 500e-6 * sin(2 * Double.pi * Double(o) / outRate * 1.7))
        }
        let seg = Int(outRate * 0.02)
        var minG = 99.0, maxG = -99.0, worst = -999.0, worstF = 0.0
        var s = seg
        while s + seg < totalOut {
            let center = pos[s + seg / 2]
            let f = inst(center)
            if f > 19_000 { break }
            // Locally the sweep is a tone: fit with the exact phase.
            let r = analyse(out: out, positions: pos, range: s..<(s + seg),
                            inPhase: { 0.5 * sin(phase($0)) }, quadrature: { 0.5 * cos(phase($0)) },
                            freqCyclesPerInputFrame: f / inRate)
            minG = min(minG, r.gainDB); maxG = max(maxG, r.gainDB)
            if r.thdnDB > worst { worst = r.thdnDB; worstF = f }
            s += seg
        }
        Probe.check(maxG - minG < 0.002, String(format: "sweep 20 Hz–19 kHz, ratio wobbling ±500 ppm: response flat within %.4f dB", maxG - minG))
        Probe.check(worst < -95, String(format: "sweep THD+N per 20 ms segment ≤ −95 dB (worst %.1f dB near %.0f Hz)", worst, worstF))
    }

    // --- 4. Sample-accurate position bookkeeping over many calls with random sizes/steps.
    do {
        var h = ResamplerHarness(outRate: 48_000, signal: { _ in 0 })
        h.resampler.reset(frame: 5_000_000_000, fraction: 0.25)
        var expectedInt: Int64 = 5_000_000_000
        var expectedFrac = 0.25
        var left = [Float](repeating: 0, count: 1024), right = left
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            let n = Int.random(in: 1...1024, using: &rng)
            let step = 44_100.0 / 48_000.0 * (1 + Double.random(in: -2000e-6...2000e-6, using: &rng))
            h.feed(outputFrames: n, step: step)
            left.withUnsafeMutableBufferPointer { l in right.withUnsafeMutableBufferPointer { r in
                h.resampler.process(outputFrames: n, step: step, left: l.baseAddress!, right: r.baseAddress!)
            } }
            for _ in 0..<n { expectedFrac += step; if expectedFrac >= 1 { let c = expectedFrac.rounded(.down); expectedInt += Int64(c); expectedFrac -= c } }
        }
        let (pi, pf) = h.resampler.position
        let err = Double(pi - expectedInt) + (pf - expectedFrac)
        Probe.check(abs(err) < 1e-9, String(format: "read position exact after 20 000 random calls at frame 5e9 (error %.1e frames)", err))
    }

    // --- 5. Cost.
    do {
        var h = ResamplerHarness(outRate: 48_000, signal: { sin($0 * 0.01) })
        let seconds = 5.0
        let t0 = Date()
        _ = h.run(totalOut: Int(48_000 * seconds), chunk: 512, startPosition: 0) { _ in 44_100.0 / 48_000.0 }
        let dt = Date().timeIntervalSince(t0)
        // Includes the harness's own analytic signal generation (sin per input frame).
        Probe.note(String(format: "cost: %.0f ns per stereo output frame incl. harness → %.2f %% of one core at 48 kHz (this build)",
                          dt / (48_000 * seconds) * 1e9, dt / seconds * 100))
    }
}
