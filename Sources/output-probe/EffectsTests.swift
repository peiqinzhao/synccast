import Accelerate
import EffectsKit
import Foundation

/// Energy above `cutoff` Hz in a Blackman-Harris-windowed 1024-point frame (dBFS). A smoothly
/// modulated tone keeps its energy within ~±100 Hz; a click or zipper noise is broadband.
final class HFMeter {
    let n = 1024
    let log2n: vDSP_Length = 10
    let setup: FFTSetup
    var window: [Float]
    init() {
        setup = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2))!
        window = (0..<1024).map { (i: Int) -> Float in
            let x: Double = 2 * Double.pi * Double(i) / 1023
            let a: Double = 0.35875 - 0.48829 * cos(x)
            let b: Double = 0.14128 * cos(2 * x) - 0.01168 * cos(3 * x)
            return Float(a + b)
        }
    }
    deinit { vDSP_destroy_fftsetup(setup) }
    func hfEnergyDB(_ x: [Float], start: Int, channel: Int, cutoff: Double, rate: Double) -> Double {
        var frame = [Float](repeating: 0, count: n)
        for i in 0..<n { frame[i] = x[2 * (start + i) + channel] * window[i] }
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        var e = 0.0
        re.withUnsafeMutableBufferPointer { rp in im.withUnsafeMutableBufferPointer { ip in
            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
            frame.withUnsafeBufferPointer { fp in
                fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
            }
            vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            let first = Int(cutoff / rate * Double(n))
            for k in first..<(n / 2) { e += Double(rp[k] * rp[k] + ip[k] * ip[k]) }
        } }
        // zrip output is scaled by 2; window coherent gain 0.35875; normalise to a full-scale sine ≈ 0 dB.
        let norm = Double(n) * 0.35875
        return 10 * log10(max(e, 1e-30) / (norm * norm))
    }
}

/// Fits A·sin + B·cos (plus t- and t²-modulated terms) at a known frequency over a window and
/// returns the residual RMS — i.e. everything that is not a smoothly varying tone (clicks).
func toneResidual(_ x: [Float], start: Int, count: Int, freq: Double, rate: Double, channel: Int) -> (amp: Double, residualRMS: Double) {
    let w = 2 * Double.pi * freq / rate
    var basis: [[Double]] = Array(repeating: [], count: 6)
    var y: [Double] = []
    for k in 0..<count {
        let n = start + k
        let t = Double(k) / Double(count) - 0.5
        let s = sin(w * Double(n)), c = cos(w * Double(n))
        basis[0].append(s); basis[1].append(c)
        basis[2].append(t * s); basis[3].append(t * c)
        basis[4].append(t * t * s); basis[5].append(t * t * c)
        y.append(Double(x[2 * n + channel]))
    }
    // Normal equations (6×6), Gaussian elimination.
    let m = 6
    var A = Array(repeating: Array(repeating: 0.0, count: m + 1), count: m)
    for i in 0..<m {
        for j in 0..<m { A[i][j] = zip(basis[i], basis[j]).reduce(0) { $0 + $1.0 * $1.1 } }
        A[i][m] = zip(basis[i], y).reduce(0) { $0 + $1.0 * $1.1 }
    }
    for col in 0..<m {
        var piv = col
        for r in col..<m where abs(A[r][col]) > abs(A[piv][col]) { piv = r }
        A.swapAt(col, piv)
        let d = A[col][col]
        guard abs(d) > 1e-30 else { continue }
        for j in col...m { A[col][j] /= d }
        for r in 0..<m where r != col {
            let f = A[r][col]
            if f != 0 { for j in col...m { A[r][j] -= f * A[col][j] } }
        }
    }
    let coef = (0..<m).map { A[$0][m] }
    var res = 0.0
    for k in 0..<count {
        var fit = 0.0
        for i in 0..<m { fit += coef[i] * basis[i][k] }
        res += (y[k] - fit) * (y[k] - fit)
    }
    return ((coef[0] * coef[0] + coef[1] * coef[1]).squareRoot(), (res / Double(count)).squareRoot())
}

/// Steady-state gain (dB) of the chain for a tone, measured by least squares after settling.
func measureGainDB(_ chain: EffectsChain, freq: Double, amplitude: Float = 0.05, rate: Double = 44_100) -> Double {
    let settle = Int(rate * 0.6), measure = Int(rate * 0.4)
    let total = settle + measure
    var buf = [Float](repeating: 0, count: total * 2)
    let w = 2 * Double.pi * freq / rate
    for n in 0..<total { let v = amplitude * Float(sin(w * Double(n))); buf[2 * n] = v; buf[2 * n + 1] = v }
    buf.withUnsafeMutableBufferPointer { b in
        var o = 0
        while o < total { let k = min(512, total - o); chain.process(b.baseAddress! + 2 * o, frameCount: k); o += k }
    }
    var ss = 0.0, cc = 0.0, sc = 0.0, ys = 0.0, yc = 0.0
    for n in settle..<total {
        let s = sin(w * Double(n)), c = cos(w * Double(n)), y = Double(buf[2 * n])
        ss += s * s; cc += c * c; sc += s * c; ys += y * s; yc += y * c
    }
    let det = ss * cc - sc * sc
    let a = (ys * cc - yc * sc) / det, b = (yc * ss - ys * sc) / det
    return dB((a * a + b * b).squareRoot() / Double(amplitude))
}

func runEffectsTests() {
    Probe.section("EffectsKit: 10-band EQ, balance, master volume, limiter")
    let rate = 44_100.0
    let freqs = EffectsChain.bandFrequencies

    // --- Presets sanity.
    Probe.check(EffectsChain.presets.first?.name == "Flat" && EffectsChain.presets.first!.gains.allSatisfy { $0 == 0 },
                "first preset is Flat (\(EffectsChain.presets.count) presets: \(EffectsChain.presets.map(\.name).joined(separator: ", ")))")
    Probe.check(EffectsChain.presets.allSatisfy { $0.gains.count == 10 && $0.gains.allSatisfy { EffectsChain.gainRange.contains($0) } },
                "all presets have 10 gains within ±12 dB")

    // --- 1. Per-band response vs analytic RBJ response (auto-headroom off to see absolute gain).
    print("        band     +12 dB @f0   ±1 oct (meas / expected)        −12 dB @f0")
    var worstDev = 0.0, worstCenter = 0.0
    for (i, f0) in freqs.enumerated() {
        var gains = [Float](repeating: 0, count: 10)
        gains[i] = 12
        let chain = EffectsChain(sampleRate: rate)
        chain.autoHeadroom = false
        chain.eqGains = gains
        let c = measureGainDB(chain, freq: f0)
        var line = String(format: "        %5.0f Hz  %+6.2f dB  ", f0, c)
        worstCenter = max(worstCenter, abs(c - 12))
        for f in [f0 / 2, f0 * 2] where f < 20_000 {
            let chain2 = EffectsChain(sampleRate: rate); chain2.autoHeadroom = false; chain2.eqGains = gains
            let m = measureGainDB(chain2, freq: f)
            let e = EffectsChain.responseDB(gains: gains, frequency: f, sampleRate: rate)
            worstDev = max(worstDev, abs(m - e))
            line += String(format: " %+6.2f/%+6.2f", m, e)
        }
        gains[i] = -12
        let chain3 = EffectsChain(sampleRate: rate); chain3.autoHeadroom = false; chain3.eqGains = gains
        let cut = measureGainDB(chain3, freq: f0)
        worstCenter = max(worstCenter, abs(cut + 12))
        line += String(format: "      %+6.2f dB", cut)
        print(line)
    }
    Probe.check(worstCenter < 0.05, String(format: "each band reaches ±12.00 dB at its centre (worst deviation %.3f dB)", worstCenter))
    Probe.check(worstDev < 0.05, String(format: "measured response matches analytic biquad response ±1 octave (worst %.3f dB)", worstDev))

    // Interaction: all bands at +6 dB and an alternating pattern.
    do {
        let all6 = [Float](repeating: 6, count: 10)
        var lo = 99.0, hi = -99.0
        var f = 40.0
        while f < 12_000 { let r = EffectsChain.responseDB(gains: all6, frequency: f, sampleRate: rate); lo = min(lo, r); hi = max(hi, r); f *= 1.02 }
        Probe.note(String(format: "all bands +6 dB: combined response %.2f … %.2f dB over 40 Hz–12 kHz (ripple %.2f dB)", lo, hi, hi - lo))
        Probe.check(hi - lo < 3, "band interaction sensible: all-bands +6 dB gives a near-uniform lift (ripple \(String(format: "%.2f", hi - lo)) dB)")
        let chain = EffectsChain(sampleRate: rate); chain.autoHeadroom = false; chain.eqGains = all6
        let m = measureGainDB(chain, freq: 700), e = EffectsChain.responseDB(gains: all6, frequency: 700, sampleRate: rate)
        Probe.check(abs(m - e) < 0.05, String(format: "cascade measured %.2f dB vs analytic %.2f dB at 700 Hz", m, e))
    }

    // --- 2. Flat / disabled = bit-transparent (after the constant 64-frame limiter delay).
    func transparencyCheck(_ label: String, configure: (EffectsChain) -> Void, preRoll: (EffectsChain) -> Void = { _ in }) {
        let chain = EffectsChain(sampleRate: rate)
        preRoll(chain)
        configure(chain)
        // Let any smoothing settle on silence first.
        var settle = [Float](repeating: 0, count: Int(rate) * 2)
        settle.withUnsafeMutableBufferPointer { chain.process($0.baseAddress!, frameCount: Int(rate)) }
        let n = Int(rate * 2)
        var rng = SystemRandomNumberGenerator()
        let input = (0..<(n * 2)).map { _ in Float.random(in: -0.97...0.97, using: &rng) }
        var buf = input
        buf.withUnsafeMutableBufferPointer { b in
            var o = 0
            while o < n { let k = min(Int.random(in: 1...1500, using: &rng), n - o); chain.process(b.baseAddress! + 2 * o, frameCount: k); o += k }
        }
        let d = EffectsChain.latencyFrames
        var mismatches = 0
        for i in (d * 2)..<(n * 2) where buf[i].bitPattern != input[i - d * 2].bitPattern { mismatches += 1 }
        Probe.check(mismatches == 0, "\(label): output == input delayed \(d) frames, bit-exact (\(mismatches) mismatches in \(n) frames)")
    }
    transparencyCheck("Flat preset, EQ on", configure: { $0.apply(EffectsChain.presets[0]) })
    transparencyCheck("EQ disabled with Rock preset loaded", configure: { $0.eqGains = EffectsChain.presets.first { $0.name == "Rock" }!.gains; $0.eqEnabled = false })
    transparencyCheck("back to Flat after a +12 dB excursion", configure: { $0.eqGains = Array(repeating: 0, count: 10) }, preRoll: { c in
        c.eqGains = Array(repeating: 12, count: 10)
        var b = [Float](repeating: 0.1, count: 44_100 * 2)
        b.withUnsafeMutableBufferPointer { c.process($0.baseAddress!, frameCount: 44_100) }
        c.masterVolume = 0.5; c.balance = 0.3
        b.withUnsafeMutableBufferPointer { c.process($0.baseAddress!, frameCount: 44_100) }
        c.masterVolume = 1; c.balance = 0
    })

    // --- 3. Click test: abrupt UI changes while a 1 kHz tone plays.
    do {
        let chain = EffectsChain(sampleRate: rate)
        let total = Int(rate * 3.0)
        var buf = [Float](repeating: 0, count: total * 2)
        for n in 0..<total { let v = 0.5 * Float(sin(2 * Double.pi * 1000 * Double(n) / rate)); buf[2 * n] = v; buf[2 * n + 1] = v }
        let changes: [(Int, String, (EffectsChain) -> Void)] = [
            (Int(rate * 0.3), "1 kHz band 0→+12 dB", { $0.eqGains = [0, 0, 0, 0, 0, 12, 0, 0, 0, 0] }),
            (Int(rate * 0.8), "master 1→0.3", { $0.masterVolume = 0.3 }),
            (Int(rate * 1.2), "balance 0→+0.8", { $0.balance = 0.8 }),
            (Int(rate * 1.6), "EQ off", { $0.eqEnabled = false }),
            (Int(rate * 2.0), "preset Rock, EQ on", { $0.eqEnabled = true; $0.apply(EffectsChain.presets.first { $0.name == "Rock" }!) }),
            (Int(rate * 2.4), "master 0.3→1, balance 0", { $0.masterVolume = 1; $0.balance = 0 }),
        ]
        var o = 0, ci = 0
        buf.withUnsafeMutableBufferPointer { b in
            while o < total {
                if ci < changes.count && o >= changes[ci].0 { changes[ci].2(chain); ci += 1 }
                let next = ci < changes.count ? changes[ci].0 : total
                let k = min(256, next - o, total - o)
                chain.process(b.baseAddress! + 2 * o, frameCount: k)
                o += k
            }
        }
        let meter = HFMeter()
        var worst = -999.0, quiet = -999.0
        var perChange = [Double](repeating: -999, count: changes.count)
        var s = EffectsChain.latencyFrames + Int(rate * 0.1)
        while s + meter.n < total {
            let res = max(meter.hfEnergyDB(buf, start: s, channel: 0, cutoff: 3000, rate: rate),
                          meter.hfEnergyDB(buf, start: s, channel: 1, cutoff: 3000, rate: rate))
            let nearChange = changes.contains { s + meter.n > $0.0 && s < $0.0 + Int(rate * 0.25) }
            if nearChange { worst = max(worst, res) } else { quiet = max(quiet, res) }
            if let c = changes.firstIndex(where: { s + meter.n > $0.0 && s < $0.0 + Int(rate * 0.25) }) { perChange[c] = max(perChange[c], res) }
            s += 256
        }
        // Reference: the same meter on an unsmoothed 1 → 0.3 gain step (what a click looks like).
        var hard = [Float](repeating: 0, count: 4096 * 2)
        for n in 0..<4096 { let g: Float = n < 2048 ? 1 : 0.3; let v = 0.5 * g * Float(sin(2 * Double.pi * 1000 * Double(n) / rate)); hard[2 * n] = v; hard[2 * n + 1] = v }
        let ref = meter.hfEnergyDB(hard, start: 2048 - 512, channel: 0, cutoff: 3000, rate: rate)
        for (i, c) in changes.enumerated() { Probe.note(String(format: "  %-26@ %.1f dB", c.1 as NSString, perChange[i])) }
        Probe.note(String(format: "energy above 3 kHz with a 1 kHz tone: %.1f dB during parameter changes, %.1f dB steady; an unsmoothed step reads %.1f dB", worst, quiet, ref))
        Probe.check(worst < -90, String(format: "parameter changes are click-free (HF energy %.1f dB vs %.1f dB for a hard step)", worst, ref))
    }

    // --- 4. Clip protection.
    do {
        func run(_ chain: EffectsChain, amp: Float, freq: Double, seconds: Double = 1.5) -> [Float] {
            let total = Int(rate * seconds)
            var buf = [Float](repeating: 0, count: total * 2)
            for n in 0..<total { let v = amp * Float(sin(2 * Double.pi * freq * Double(n) / rate)); buf[2 * n] = v; buf[2 * n + 1] = v }
            buf.withUnsafeMutableBufferPointer { b in
                var o = 0
                while o < total { let k = min(512, total - o); chain.process(b.baseAddress! + 2 * o, frameCount: k); o += k }
            }
            return buf
        }
        func peak(_ b: [Float], from: Int) -> Float { b[(from * 2)...].map { abs($0) }.max() ?? 0 }
        func thd(_ b: [Float], freq: Double, from: Int) -> Double {
            let r = toneResidual(b, start: from, count: Int(rate * 0.5), freq: freq, rate: rate, channel: 0)
            return dB(r.residualRMS / (r.amp / 2.0.squareRoot()))
        }
        let start = Int(rate * 0.8)

        let a = EffectsChain(sampleRate: rate)
        a.eqGains = [0, 12, 0, 0, 0, 0, 0, 0, 0, 0]
        let outA = run(a, amp: 0.99, freq: 64)
        Probe.check(peak(outA, from: start) <= EffectsChain.ceiling, String(format: "64 Hz +12 dB, 0 dBFS sine, auto-headroom (%.2f dB): peak %.4f ≤ ceiling, THD+N %.1f dB",
                                                                            a.headroomDB, peak(outA, from: start), thd(outA, freq: 64, from: start)))

        let b = EffectsChain(sampleRate: rate)
        b.autoHeadroom = false
        b.eqGains = [0, 12, 0, 0, 0, 0, 0, 0, 0, 0]
        let outB = run(b, amp: 0.99, freq: 64)
        let pb = outB.map { abs($0) }.max() ?? 0
        let gr = b.takeLimiterReductionDB()
        // Compare against what hard clipping the same boosted signal would do.
        var clipped = outB
        let boost = Float(pow(10, EffectsChain.responseDB(gains: b.eqGains, frequency: 64, sampleRate: rate) / 20))
        for n in 0..<(clipped.count / 2) { let v = min(max(0.99 * boost * Float(sin(2 * Double.pi * 64 * Double(n) / rate)), -1), 1); clipped[2 * n] = v; clipped[2 * n + 1] = v }
        Probe.check(pb <= EffectsChain.ceiling, String(format: "auto-headroom off, +12 dB boost into 0 dBFS: limiter holds peak %.4f ≤ %.2f (gain reduction %.1f dB), THD+N %.1f dB vs %.1f dB hard-clipped",
                                                        pb, EffectsChain.ceiling, gr, thd(outB, freq: 64, from: start), thd(clipped, freq: 64, from: start)))

        let c = EffectsChain(sampleRate: rate)
        let outC = run(c, amp: 1.6, freq: 1000, seconds: 0.5)
        let pc = outC.map { abs($0) }.max() ?? 0
        let int16OK = outC.allSatisfy { Int(($0 * 32767).rounded()) <= 32767 && Int(($0 * 32767).rounded()) >= -32767 }
        Probe.check(pc <= EffectsChain.ceiling && int16OK, String(format: "+4 dBFS input, flat EQ: output peak %.4f, every sample fits 16-bit without wrap", pc))

        // Transients: a burst of full-scale noise with all bands +12 and headroom off.
        let d = EffectsChain(sampleRate: rate)
        d.autoHeadroom = false
        d.eqGains = Array(repeating: 12, count: 10)
        var rng = SystemRandomNumberGenerator()
        var noise = (0..<(Int(rate) * 2)).map { _ in Float.random(in: -1...1, using: &rng) }
        noise.withUnsafeMutableBufferPointer { d.process($0.baseAddress!, frameCount: Int(rate)) }
        let pd = noise.map { abs($0) }.max() ?? 0
        Probe.check(pd <= EffectsChain.ceiling, String(format: "full-scale noise, all bands +12 dB, no headroom: peak %.4f ≤ ceiling", pd))
    }

    // --- 5. Cost.
    do {
        let chain = EffectsChain(sampleRate: rate)
        chain.eqGains = [3, -2, 4, 1, -3, 2, 5, -1, 2, 4]
        chain.masterVolume = 0.8; chain.balance = 0.2
        let n = Int(rate * 10)
        var buf = (0..<(n * 2)).map { Float(sin(Double($0) * 0.001)) * 0.3 }
        let t0 = Date()
        buf.withUnsafeMutableBufferPointer { b in
            var o = 0
            while o < n { chain.process(b.baseAddress! + 2 * o, frameCount: 512); o += 512 }
        }
        let dt = Date().timeIntervalSince(t0)
        Probe.note(String(format: "cost: 10 active bands + gains + limiter: %.0f ns per stereo frame → %.2f %% of one core at 44.1 kHz (this build)",
                          dt / Double(n) * 1e9, dt / 10 * 100))
    }
}
