import Accelerate
import Foundation
import SyncCastCore

struct TimingReport {
    var calls = 0
    var frames: Int64 = 0
    var effectiveRate = 0.0            // frames per host second, least-squares slope
    var wallRate = 0.0                 // frames / elapsed host time between first and last call
    var maxLineDeviation = 0.0         // s, |hostTime − fitted line|
    var rmsLineDeviation = 0.0
    var maxContinuityError = 0.0       // s, |t_i − (t_{i−1} + n_{i−1}/44100)|
    var dropouts = 0                   // continuity errors > 1 ms
    var maxDeliveryLatency = 0.0       // s, call time − (hostTime + n/44100)  (how stale data is)
    var meanDeliveryLatency = 0.0
    var mapMaxResidual = 0.0           // s, timeline mapping vs delivered hostTime (after warm-up)
    var mapRmsResidual = 0.0
    var mapRatePPMMin = 0.0
    var mapRatePPMMax = 0.0
    var mapEpochs: UInt64 = 0
    var maxCallGap = 0.0               // s, longest wall-clock gap between handler calls
    var wakeRate = 0.0                 // frames per host second of handler *call times* (LSQ)
    /// Age of a buffer's FIRST frame when it is delivered (call time − hostTime): the latency the
    /// engine's capture allowance must cover. Percentiles over calls after the skip.
    var agePercentiles: [(Double, Double)] = []
    var agesOverAllowance = 0
    var ageCount = 0

    var lines: [String] {
        [
            String(format: "delivered %lld frames in %d calls", frames, calls),
            String(format: "effective rate (LSQ hostTime vs frame): %.3f frames/s (%+.1f ppm vs 44100); wall: %.3f frames/s",
                   effectiveRate, (effectiveRate / 44_100 - 1) * 1e6, wallRate),
            String(format: "timestamp vs straight line: max %.1f µs, rms %.1f µs", maxLineDeviation * 1e6, rmsLineDeviation * 1e6),
            String(format: "continuity: max |t_i − predicted| %.1f µs, dropouts(>1 ms) %d", maxContinuityError * 1e6, dropouts),
            String(format: "delivery latency (call time − end of buffer): mean %.2f ms, max %.2f ms; longest gap between calls %.1f ms",
                   meanDeliveryLatency * 1e3, maxDeliveryLatency * 1e3, maxCallGap * 1e3),
            String(format: "IO wake-up cadence (LSQ call time vs frame): %.3f frames/s (%+.2f ppm vs 44100)", wakeRate, (wakeRate / 44_100 - 1) * 1e6),
            String(format: "AudioTimeline mapping: residual max %.1f µs rms %.1f µs (after 2 s), rate %+.1f…%+.1f ppm, epochs %llu",
                   mapMaxResidual * 1e6, mapRmsResidual * 1e6, mapRatePPMMin, mapRatePPMMax, mapEpochs),
            "first-frame age at delivery (vs captureAllowance 60 ms): "
                + agePercentiles.map { String(format: "p%g %.2f ms", $0.0, $0.1 * 1e3) }.joined(separator: ", ")
                + String(format: "; %d of %d calls over 60 ms", agesOverAllowance, ageCount),
        ]
    }
}

enum Analysis {
    static func timing(_ r: Recorder, skipSeconds: Double = 0) -> TimingReport {
        var rep = TimingReport()
        let n = r.calls
        rep.calls = n
        rep.frames = r.totalFrames
        guard n > 2 else { return rep }
        let spf = 1.0 / MasterFormat.sampleRate

        // Least squares on centred values.
        var first = 0
        while first < n - 2 && Double(r.callStart[first]) / MasterFormat.sampleRate < skipSeconds { first += 1 }
        let count = Double(n - first)
        var mx = 0.0, my = 0.0
        let x0 = Double(r.callStart[first]), y0 = r.callHost[first]
        for i in first..<n { mx += Double(r.callStart[i]) - x0; my += r.callHost[i] - y0 }
        mx /= count; my /= count
        var sxx = 0.0, sxy = 0.0
        for i in first..<n {
            let dx = Double(r.callStart[i]) - x0 - mx, dy = r.callHost[i] - y0 - my
            sxx += dx * dx; sxy += dx * dy
        }
        let slope = sxy / sxx
        rep.effectiveRate = 1 / slope
        var maxDev = 0.0, sumSq = 0.0
        for i in first..<n {
            let pred = y0 + my + (Double(r.callStart[i]) - x0 - mx) * slope
            let d = r.callHost[i] - pred
            maxDev = max(maxDev, abs(d)); sumSq += d * d
        }
        rep.maxLineDeviation = maxDev
        rep.rmsLineDeviation = (sumSq / count).squareRoot()

        let lastEnd = r.callHost[n - 1] + Double(r.callFrames[n - 1]) * spf
        rep.wallRate = Double(r.totalFrames) / (lastEnd - r.callHost[0])

        var maxC = 0.0, drop = 0, maxLat = 0.0, sumLat = 0.0, maxGap = 0.0
        for i in 1..<n {
            let pred = r.callHost[i - 1] + Double(r.callFrames[i - 1]) * spf
            let e = r.callHost[i] - pred
            maxC = max(maxC, abs(e))
            if abs(e) > 0.001 { drop += 1 }
            maxGap = max(maxGap, r.callNow[i] - r.callNow[i - 1])
        }
        for i in 0..<n {
            let lat = r.callNow[i] - (r.callHost[i] + Double(r.callFrames[i]) * spf)
            maxLat = max(maxLat, lat); sumLat += lat
        }
        do {
            var mx = 0.0, my = 0.0
            let x0 = Double(r.callStart[first]), y0 = r.callNow[first]
            for i in first..<n { mx += Double(r.callStart[i]) - x0; my += r.callNow[i] - y0 }
            mx /= count; my /= count
            var sxx = 0.0, sxy = 0.0
            for i in first..<n {
                let dx = Double(r.callStart[i]) - x0 - mx, dy = r.callNow[i] - y0 - my
                sxx += dx * dx; sxy += dx * dy
            }
            rep.wakeRate = sxx / sxy
        }
        rep.maxContinuityError = maxC
        rep.dropouts = drop
        rep.maxDeliveryLatency = maxLat
        rep.meanDeliveryLatency = sumLat / Double(n)
        rep.maxCallGap = maxGap

        var mMax = 0.0, mSq = 0.0, mCount = 0.0, rMin = Double.infinity, rMax = -Double.infinity
        for i in 0..<n where Double(r.callStart[i]) / MasterFormat.sampleRate >= 2.0 {
            let res = r.callMapResidual[i]
            mMax = max(mMax, abs(res)); mSq += res * res; mCount += 1
            let ppm = (r.callMapRate[i] / MasterFormat.sampleRate - 1) * 1e6
            rMin = min(rMin, ppm); rMax = max(rMax, ppm)
        }
        rep.mapMaxResidual = mMax
        rep.mapRmsResidual = mCount > 0 ? (mSq / mCount).squareRoot() : 0
        rep.mapRatePPMMin = rMin.isFinite ? rMin : 0
        rep.mapRatePPMMax = rMax.isFinite ? rMax : 0
        rep.mapEpochs = r.callEpoch[n - 1]
        var ages: [Double] = []
        for i in first..<n { ages.append(r.callNow[i] - r.callHost[i]) }
        ages.sort()
        rep.ageCount = ages.count
        rep.agesOverAllowance = ages.filter { $0 > 0.060 }.count
        if !ages.isEmpty {
            for q in [50.0, 90.0, 99.0, 99.9, 100.0] {
                let idx = min(ages.count - 1, Int((q / 100 * Double(ages.count - 1)).rounded()))
                rep.agePercentiles.append((q, ages[idx]))
            }
        }
        return rep
    }

    struct Level { var peakDB: Float; var rmsDB: Float }

    static func levels(_ r: Recorder, from: Int = 0, to: Int? = nil) -> (left: Level, right: Level) {
        let end = min(to ?? r.audioFrames, r.audioFrames)
        let count = max(0, end - from)
        func db(_ v: Float) -> Float { v > 0 ? 20 * log10(v) : -Float.infinity }
        guard count > 0 else { return (Level(peakDB: -.infinity, rmsDB: -.infinity), Level(peakDB: -.infinity, rmsDB: -.infinity)) }
        var pl: Float = 0, pr: Float = 0, rl: Float = 0, rr: Float = 0
        let base = r.audio + from * 2
        vDSP_maxmgv(base, 2, &pl, vDSP_Length(count))
        vDSP_maxmgv(base + 1, 2, &pr, vDSP_Length(count))
        vDSP_rmsqv(base, 2, &rl, vDSP_Length(count))
        vDSP_rmsqv(base + 1, 2, &rr, vDSP_Length(count))
        return (Level(peakDB: db(pl), rmsDB: db(rl)), Level(peakDB: db(pr), rmsDB: db(rr)))
    }

    /// Dominant frequency (Hz, relative to 44.1 kHz frames) in a window, via a Hann-windowed FFT
    /// peak refined with Gaussian interpolation; also returns the peak level in dBFS (sine amplitude).
    static func dominantFrequency(_ r: Recorder, from: Int, log2n: Int = 16) -> (hz: Double, dB: Double)? {
        let n = 1 << log2n
        guard from >= 0, from + n <= r.audioFrames else { return nil }
        let spectrum = magnitudeSpectrum(r, from: from, log2n: log2n)
        var best = 1
        for k in 2..<(n / 2 - 1) where spectrum[k] > spectrum[best] { best = k }
        let a = log(Double(max(spectrum[best - 1], 1e-30))), b = log(Double(max(spectrum[best], 1e-30))),
            c = log(Double(max(spectrum[best + 1], 1e-30)))
        let delta = 0.5 * (a - c) / (a - 2 * b + c)
        let hz = (Double(best) + delta) * MasterFormat.sampleRate / Double(n)
        return (hz, 20 * log10(Double(spectrum[best]) + 1e-30))
    }

    /// Level (dBFS sine amplitude) of the strongest bin within ±3 Hz of `hz`.
    static func toneLevel(_ r: Recorder, hz: Double, from: Int, log2n: Int = 16) -> Double? {
        let n = 1 << log2n
        guard from >= 0, from + n <= r.audioFrames else { return nil }
        let spectrum = magnitudeSpectrum(r, from: from, log2n: log2n)
        let binHz = MasterFormat.sampleRate / Double(n)
        let k0 = max(1, Int(((hz - 3) / binHz).rounded(.down))), k1 = min(n / 2 - 1, Int(((hz + 3) / binHz).rounded(.up)))
        var m: Float = 0
        for k in k0...k1 { m = max(m, spectrum[k]) }
        return 20 * log10(Double(m) + 1e-30)
    }

    /// Precise frequency by interpolated positive-going zero crossings (clean, single-tone signal).
    static func zeroCrossingFrequency(_ r: Recorder, from: Int, count: Int) -> Double? {
        guard from >= 0, from + count <= r.audioFrames, count > 100 else { return nil }
        var firstT = -1.0, lastT = -1.0, crossings = 0
        var prev = r.audio[from * 2]
        for i in 1..<count {
            let v = r.audio[(from + i) * 2]
            if prev < 0 && v >= 0 {
                let t = Double(i - 1) + Double(-prev / (v - prev))
                if firstT < 0 { firstT = t } else { lastT = t; crossings += 1 }
            }
            prev = v
        }
        guard crossings > 10, lastT > firstT else { return nil }
        return Double(crossings) / (lastT - firstT) * MasterFormat.sampleRate
    }

    /// Single-sided amplitude spectrum normalised so a full-scale sine reads 1.0 (left channel).
    static func magnitudeSpectrum(_ r: Recorder, from: Int, log2n: Int) -> [Float] {
        let n = 1 << log2n
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n { x[i] = r.audio[(from + i) * 2] * window[i] }
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        var mags = [Float](repeating: 0, count: n / 2)
        let setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        re.withUnsafeMutableBufferPointer { reP in
            im.withUnsafeMutableBufferPointer { imP in
                var split = DSPSplitComplex(realp: reP.baseAddress!, imagp: imP.baseAddress!)
                x.withUnsafeBufferPointer { xp in
                    xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2n), FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(n / 2))
            }
        }
        // zrip output is 2× the DFT; Hann coherent gain 0.5; single-sided ×2 → amplitude = |X|·2/(N·0.5)/2
        let scale = Float(2.0 / Double(n))
        var s = scale
        vDSP_vsmul(mags, 1, &s, &mags, 1, vDSP_Length(n / 2))
        return mags
    }

    /// Tracks the phase of a tone at `hz` (nominal, in 44.1 kHz frames) in 100 ms blocks over
    /// [from, to). Content that is exactly `hz` per 44100 frames has constant phase; a rate error
    /// shows as a slope, a slipped/duplicated sample as a step of 1/inputRate.
    /// Returns slope (ppm), max deviation from the fitted line and max block-to-block step (µs).
    static func phaseTrack(_ r: Recorder, hz: Double, from: Int, to: Int) -> (ppm: Double, maxDevUS: Double, maxStepUS: Double, blocks: Int)? {
        let block = 4410
        let end = min(to, r.audioFrames)
        guard end - from > block * 10 else { return nil }
        var phases: [Double] = []
        var centres: [Double] = []
        var k = from
        let w = 2 * Double.pi * hz / MasterFormat.sampleRate
        while k + block <= end {
            var i = 0.0, q = 0.0
            for n in k..<(k + block) {
                let x = Double(r.audio[n * 2])
                i += x * cos(w * Double(n)); q += x * sin(w * Double(n))
            }
            var ph = atan2(i, q)
            if let last = phases.last {
                while ph - last > Double.pi { ph -= 2 * Double.pi }
                while ph - last < -Double.pi { ph += 2 * Double.pi }
            }
            phases.append(ph)
            centres.append(Double(k + block / 2))
            k += block
        }
        let n = Double(phases.count)
        let mx = centres.reduce(0, +) / n, my = phases.reduce(0, +) / n
        var sxx = 0.0, sxy = 0.0
        for j in 0..<phases.count { sxx += (centres[j] - mx) * (centres[j] - mx); sxy += (centres[j] - mx) * (phases[j] - my) }
        let slope = sxy / sxx                                  // rad per frame
        var maxDev = 0.0, maxStep = 0.0
        for j in 0..<phases.count {
            maxDev = max(maxDev, abs(phases[j] - (my + slope * (centres[j] - mx))))
            if j > 0 { maxStep = max(maxStep, abs((phases[j] - phases[j - 1]) - slope * Double(block))) }
        }
        let toUS = 1e6 / (2 * Double.pi * hz)
        // Phase advancing by +slope per frame means the tone is at hz·(1 + slope/w): ppm = slope / w.
        return (slope / w * 1e6, maxDev * toUS, maxStep * toUS, phases.count)
    }

    /// Finds the impulse nearest to `expectedFrame` (±window): returns the interpolated frame of the
    /// absolute peak and the ratio of that peak to the largest value outside ±2 ms of it.
    static func findClick(_ r: Recorder, expectedFrame: Double, window: Int = 6615) -> (frame: Double, peak: Float, prominence: Float)? {
        let c = Int(expectedFrame.rounded())
        let lo = max(1, c - window), hi = min(r.audioFrames - 2, c + window)
        guard hi > lo else { return nil }
        var best = lo
        var bestV: Float = 0
        for i in lo...hi {
            let v = abs(r.audio[i * 2])
            if v > bestV { bestV = v; best = i }
        }
        guard bestV > 0 else { return nil }
        let a = abs(r.audio[(best - 1) * 2]), b = bestV, cc = abs(r.audio[(best + 1) * 2])
        let denom = a - 2 * b + cc
        let delta = denom != 0 ? 0.5 * (a - cc) / denom : 0
        var other: Float = 0
        for i in lo...hi where abs(i - best) > 88 { other = max(other, abs(r.audio[i * 2])) }
        return (Double(best) + Double(delta), bestV, other > 0 ? bestV / other : .infinity)
    }
}
