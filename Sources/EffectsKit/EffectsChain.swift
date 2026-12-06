import Foundation
import SyncCastCore

/// A named set of 10 graphic-EQ gains (dB, same order as `EffectsChain.bandFrequencies`).
public struct EQPreset: Hashable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    public let gains: [Float]
    public init(name: String, gains: [Float]) {
        precondition(gains.count == EffectsChain.bandFrequencies.count)
        self.name = name
        self.gains = gains
    }
}

/// Master effects for the capture path: 10-band graphic EQ → auto-headroom → balance → master
/// volume → look-ahead peak limiter. Interleaved stereo, in place.
///
/// Threading: setters/getters on one control thread (main); `process` on one real-time thread.
/// Every parameter crosses as an independent 64-bit word (no locks); the RT side smooths gains
/// in dB (two-stage, ≈20 ms) and recomputes the affected biquads every 32 frames while they move.
///
/// Transparency: with all bands at 0 dB (or EQ disabled), volume 1 and balance 0, the output
/// is the input sample-for-sample, delayed by `latencyFrames` (the limiter look-ahead) —
/// unless the input itself exceeds the limiter ceiling.
public final class EffectsChain: AudioEffect, @unchecked Sendable {
    public static let bandFrequencies: [Double] = [32, 64, 128, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    public static let gainRange: ClosedRange<Float> = -12...12
    /// Bandwidth of every peaking band, in octaves (RBJ "BW" definition, bilinear-warp compensated).
    public static let bandwidthOctaves = 1.0
    /// Constant delay added by the limiter look-ahead.
    public static let latencyFrames = Limiter.lookahead
    /// `AudioEffect` requirement: lets `SyncEngine` compensate the look-ahead in capture timestamps.
    public var latencyFrames: Int { Self.latencyFrames }
    /// Limiter ceiling (linear): 0.98 ≈ −0.18 dBFS, i.e. ≤ 32 112 in 16-bit.
    public static let ceiling: Float = 0.98

    public let sampleRate: Double

    // MARK: Control-thread state

    public var masterVolume: Float = 1 {
        didSet { masterVolume = min(max(masterVolume, 0), 1); publishGains() }
    }
    public var balance: Float = 0 {
        didSet { balance = min(max(balance, -1), 1); publishGains() }
    }
    public var eqEnabled: Bool = true {
        didSet { publishEQ() }
    }
    public var eqGains: [Float] = Array(repeating: 0, count: 10) {
        didSet {
            var g = eqGains
            if g.count != Self.bandFrequencies.count {
                g = Array((g + Array(repeating: 0, count: 10)).prefix(10))
            }
            g = g.map { $0.isFinite ? min(max($0, Self.gainRange.lowerBound), Self.gainRange.upperBound) : 0 }
            if g != eqGains { eqGains = g }   // assigning inside didSet does not re-trigger it
            publishEQ()
        }
    }
    /// Lower the overall level by the EQ curve's peak boost so boosting never pushes a
    /// full-scale signal into the limiter (default on).
    public var autoHeadroom: Bool = true {
        didSet { publishEQ() }
    }
    /// Current automatic pre-gain in dB (≤ 0).
    public private(set) var headroomDB: Float = 0

    /// Peak gain reduction applied by the limiter since the previous call, in dB (≤ 0).
    public func takeLimiterReductionDB() -> Float {
        let r = Float(words.load(Slot.limiterMin))
        words.store(Slot.limiterResetRequest, words.load(Slot.limiterResetRequest) + 1)
        return r >= 1 ? 0 : 20 * log10(max(r, 1e-6))
    }

    public func apply(_ preset: EQPreset) { eqGains = preset.gains }

    // MARK: RT state

    private enum Slot {
        static let master = 0, balance = 1, enabled = 2, band0 = 3, headroom = 13, limiterMin = 14,
                   limiterResetRequest = 15, count = 16
    }
    private let words = SharedWords(count: Slot.count)
    private let bands: UnsafeMutablePointer<PeakingBand>
    private let bandMid: UnsafeMutablePointer<Double>   // first smoothing stage of each band gain (dB)
    private let limiter: Limiter
    private var curGainL = 1.0, curGainR = 1.0, midGainL = 1.0, midGainR = 1.0
    private var curHeadroomDB = 0.0, midHeadroomDB = 0.0
    private var seenLimiterReset = 0.0
    private let smoothing: Double       // per 32-frame sub-block (band gains, headroom; dB domain)
    private let gainSmoothing: Double   // per sample (master volume, balance)
    private static let subBlock = 32

    public init(sampleRate: Double = 44_100) {
        self.sampleRate = sampleRate
        bands = .allocate(capacity: Self.bandFrequencies.count)
        for (i, f) in Self.bandFrequencies.enumerated() {
            (bands + i).initialize(to: PeakingBand(frequency: f, sampleRate: sampleRate, octaves: Self.bandwidthOctaves))
        }
        bandMid = .allocate(capacity: Self.bandFrequencies.count)
        bandMid.initialize(repeating: 0, count: Self.bandFrequencies.count)
        limiter = Limiter(sampleRate: sampleRate, ceiling: Self.ceiling)
        // Each parameter runs through two cascaded one-poles of τ = 10 ms (settles like a 20 ms ramp).
        smoothing = 1 - exp(-Double(Self.subBlock) / (0.010 * sampleRate))
        gainSmoothing = 1 - exp(-1 / (0.010 * sampleRate))
        words.store(Slot.master, 1)
        words.store(Slot.enabled, 1)
        words.store(Slot.limiterMin, 1)
    }

    deinit {
        bands.deinitialize(count: Self.bandFrequencies.count)
        bands.deallocate()
        bandMid.deallocate()
    }

    private func publishGains() {
        words.store(Slot.master, Double(VolumeCurve.gain(masterVolume)))
        words.store(Slot.balance, Double(balance))
    }

    private func publishEQ() {
        let peak = autoHeadroom && eqEnabled ? Self.peakResponseDB(gains: eqGains, sampleRate: sampleRate) : 0
        headroomDB = Float(-max(0, peak))
        for i in 0..<eqGains.count { words.store(Slot.band0 + i, Double(eqGains[i])) }
        words.store(Slot.headroom, Double(headroomDB))
        words.store(Slot.enabled, eqEnabled ? 1 : 0)
    }

    // MARK: Processing (RT)

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let n2 = frameCount * 2
        for i in 0..<n2 where !buffer[i].isFinite { buffer[i] = 0 }

        let enabled = words.load(Slot.enabled) != 0
        let master = words.load(Slot.master)
        let bal = words.load(Slot.balance)
        let targetHeadroom = enabled ? words.load(Slot.headroom) : 0
        let balL = bal > 0 ? 1 - bal : 1
        let balR = bal < 0 ? 1 + bal : 1

        var offset = 0
        while offset < frameCount {
            let m = min(Self.subBlock, frameCount - offset)
            let ptr = buffer + offset * 2

            for b in 0..<Self.bandFrequencies.count {
                let target = enabled ? words.load(Slot.band0 + b) : 0
                bandMid[b] = Self.approach(bandMid[b], target, smoothing, snap: 1e-5)
                bands[b].advance(toward: bandMid[b], smoothing: smoothing)
                if bands[b].active { bands[b].process(ptr, frames: m) }
            }

            // Headroom follows the band gains at the same per-block rate (so the curve's peak and
            // the compensation move together), linearly interpolated across the block.
            let prevHeadroom = curHeadroomDB
            midHeadroomDB = Self.approach(midHeadroomDB, targetHeadroom, smoothing, snap: 1e-5)
            curHeadroomDB = Self.approach(curHeadroomDB, midHeadroomDB, smoothing, snap: 1e-4)
            let pre0 = prevHeadroom == 0 ? 1.0 : pow(10, prevHeadroom / 20)
            let pre1 = curHeadroomDB == 0 ? 1.0 : pow(10, curHeadroomDB / 20)
            // Master volume and balance: per-sample one-pole (τ = 20 ms).
            let tL = master * balL, tR = master * balR
            if pre0 == 1 && pre1 == 1 && curGainL == tL && curGainR == tR && midGainL == tL && midGainR == tR {
                if !(tL == 1 && tR == 1) {
                    for i in 0..<m {
                        ptr[2 * i] = Float(Double(ptr[2 * i]) * tL)
                        ptr[2 * i + 1] = Float(Double(ptr[2 * i + 1]) * tR)
                    }
                }
            } else {
                // Two cascaded one-poles: the gain's slope starts from zero (no onset kink).
                var ml = midGainL, mr = midGainR, gl = curGainL, gr = curGainR, pre = pre0
                let dp = (pre1 - pre0) / Double(m)
                let a = gainSmoothing
                for i in 0..<m {
                    ml += (tL - ml) * a
                    mr += (tR - mr) * a
                    gl += (ml - gl) * a
                    gr += (mr - gr) * a
                    pre += dp
                    ptr[2 * i] = Float(Double(ptr[2 * i]) * gl * pre)
                    ptr[2 * i + 1] = Float(Double(ptr[2 * i + 1]) * gr * pre)
                }
                let settledL = abs(ml - tL) < 1e-8 && abs(gl - tL) < 1e-7
                let settledR = abs(mr - tR) < 1e-8 && abs(gr - tR) < 1e-7
                midGainL = settledL ? tL : ml; curGainL = settledL ? tL : gl
                midGainR = settledR ? tR : mr; curGainR = settledR ? tR : gr
            }
            offset += m
        }

        let resetRequest = words.load(Slot.limiterResetRequest)
        if resetRequest != seenLimiterReset {
            seenLimiterReset = resetRequest
            limiter.minGainSinceReset = 1
        }
        limiter.process(buffer, frames: frameCount)
        words.store(Slot.limiterMin, Double(limiter.minGainSinceReset))
    }

    @inline(__always)
    static func approach(_ cur: Double, _ target: Double, _ a: Double, snap: Double) -> Double {
        if cur == target { return cur }
        let next = cur + (target - cur) * a
        return abs(next - target) < snap ? target : next
    }

    // MARK: Analysis

    /// Analytic magnitude response (dB) of the EQ cascade at `frequency`.
    public static func responseDB(gains: [Float], frequency: Double, sampleRate: Double = 44_100) -> Double {
        var total = 0.0
        for (i, f) in bandFrequencies.enumerated() where i < gains.count && gains[i] != 0 {
            var band = PeakingBand(frequency: f, sampleRate: sampleRate, octaves: bandwidthOctaves)
            band.setGain(Double(gains[i]))
            total += band.magnitudeDB(at: frequency)
        }
        return total
    }

    /// Maximum of the EQ curve between 20 Hz and 20 kHz (dB).
    public static func peakResponseDB(gains: [Float], sampleRate: Double = 44_100) -> Double {
        guard gains.contains(where: { $0 > 0 }) else { return 0 }
        var peak = -99.0
        let points = 400
        let top = min(20_000, sampleRate * 0.49)
        for k in 0...points {
            let f = 20 * pow(top / 20, Double(k) / Double(points))
            peak = max(peak, responseDB(gains: gains, frequency: f, sampleRate: sampleRate))
        }
        for f in bandFrequencies where f < top { peak = max(peak, responseDB(gains: gains, frequency: f, sampleRate: sampleRate)) }
        return peak
    }
}

/// Slider → gain taper shared by master volume: cubic (0.5 → −18 dB, 0.1 → −60 dB, 1 → unity).
public enum VolumeCurve {
    @inline(__always) public static func gain(_ slider: Float) -> Float {
        let v = min(max(slider, 0), 1)
        return v * v * v
    }
}
