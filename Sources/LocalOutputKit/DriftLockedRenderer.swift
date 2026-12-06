import Accelerate
import Foundation
import SyncCastCore

/// Snapshot of a renderer's lock state, safe to read from any thread.
public struct LockStatus: Sendable, Equatable {
    public var isLocked: Bool
    /// Last measured position error (seconds; positive = audio would be early).
    public var errorSeconds: Double
    /// Exponential average of |error| (≈1 s window).
    public var meanAbsErrorSeconds: Double
    /// Estimated timestamp/mapping jitter seen by the loop (mean |raw − filtered error|).
    public var jitterSeconds: Double
    /// Peak |error| with ≈2 s decay.
    public var peakAbsErrorSeconds: Double
    /// Total playback-rate correction vs. nominal (timeline rate / device nominal rate), ppm,
    /// averaged over ≈3 s.
    public var ratePPM: Double
    public var relocks: Int
    public var underruns: Int
    public var callbacks: Int
    /// Renderer state (`.holding` = re-positioned behind already-played audio, silent until the
    /// read position passes it).
    public var mode: DriftLockedRenderer.Mode
    /// Error measurements since the last (re)positioning; `isLocked` needs a few of them.
    public var measurements: Int
    /// Re-locks that went backwards and were held silent instead of replaying (count, and total
    /// programme time not replayed).
    public var holds: Int
    public var heldSeconds: Double
}

/// Per-chunk trace for offline analysis (probe/diagnostics). Preallocated; RT writes stop when full.
public final class RenderTrace: @unchecked Sendable {
    public struct Entry: Sendable {
        public var outputHostTime: Double   // host time the chunk's first frame is consumed by the device
        public var errorSeconds: Double     // position error measured at this chunk (0 while fading/silent)
        public var ratePPM: Double
        public var mode: Int32              // DriftLockedRenderer.Mode raw value
        public var relocks: Int32
    }
    public let capacity: Int
    let entries: UnsafeMutablePointer<Entry>
    private(set) var count = 0

    public init(capacity: Int = 1 << 16) {
        self.capacity = capacity
        entries = .allocate(capacity: capacity)
    }
    deinit { entries.deallocate() }

    @inline(__always) func append(_ e: Entry) {
        guard count < capacity else { return }
        entries[count] = e
        count += 1
    }

    /// Copy of the recorded entries (call after the producer stopped, or accept a stale tail).
    public func snapshot() -> [Entry] { Array(UnsafeBufferPointer(start: entries, count: count)) }
    public func clear() { count = 0 }
}

/// Plays an `AudioTimeline` into an output stream whose buffers carry host timestamps, keeping
/// timeline frame `f` audible at `mapping.hostTime(f) + delay` (delay = presentationDelay +
/// syncOffset). Pure DSP + control; the HAL plumbing lives in `LocalOutputSink`. Public so the
/// same code can be driven by a simulated device clock in tests.
///
/// For every chunk it computes the target read position from the chunk's audible host time,
/// compares it with the resampler's actual position, and steers the resampling ratio with a
/// PI loop around a feed-forward ratio (timeline rate / device rate). Large errors, mapping
/// epoch changes and delay changes trigger a re-lock: fade out, jump, fade in.
///
/// Monotonic playback: within one mapping epoch the read position never goes back to a frame
/// that was already rendered. A re-lock whose target lies behind the highest rendered position
/// (presentationDelay or syncOffset increased, resync after being early) outputs silence until
/// the target passes that mark, then fades in — the programme pauses instead of repeating.
/// Forward re-locks skip as before; an epoch change forgets the mark. The rule is evaluated only
/// when the renderer re-positions: during rate-steered tracking the position advances by
/// construction, so mapping refinements and sub-3 ms errors (slewed by rate) can never mute.
/// There is no tolerance band: a re-lock landing d behind the mark holds exactly d.
///
/// Real-time safe after `init`. One rendering thread; stats readable from any thread.
public final class DriftLockedRenderer: @unchecked Sendable {
    public enum Mode: Int32, Sendable { case silent = 0, fadingOut = 1, fadingIn = 2, locked = 3, holding = 4 }

    public struct Tuning: Sendable {
        /// PI loop natural frequency (Hz) and damping.
        public var loopHz: Double = 0.25
        public var damping: Double = 1.0
        /// Clamp of the proportional and integral rate corrections (relative, e.g. 1500e-6).
        public var maxProportional: Double = 1500e-6
        public var maxIntegral: Double = 3000e-6
        /// |error| above this for `softErrorCount` consecutive chunks → re-lock.
        public var softErrorLimit: Double = 0.003
        public var softErrorCount: Int = 3
        /// |error| above this → immediate re-lock.
        public var hardErrorLimit: Double = 0.050
        /// Change of presentationDelay+syncOffset above this → re-lock (smaller ones are slewed by rate).
        public var delayChangeLimit: Double = 0.0005
        public var fadeOutSeconds: Double = 0.005
        public var fadeInSeconds: Double = 0.010
        /// Error low-pass before the controller (seconds), at low jitter.
        public var errorFilterSeconds: Double = 0.03
        /// Monotonic playback (see type docs). Off = re-lock straight to the target (replays on
        /// delay increases) — only for comparisons in tests.
        public var preventReplay: Bool = true
        /// Error measurements after a (re)positioning before `isLocked` reports true.
        public var lockConfirmMeasurements: Int = 10
        /// Jitter level up to which the loop runs at full bandwidth. Above it the loop slows
        /// (bandwidth ∝ 1/√(jitter/reference), up to 10×) so noisy timestamps (Bluetooth,
        /// staircase receiver mappings) are averaged instead of being turned into rate noise.
        public var jitterReference: Double = 10e-6
        public init() {}
    }

    public let inputRate: Double
    public let outputRate: Double
    public let tuning: Tuning
    public let resampler: PolyphaseResampler
    public static let maxChunk = 1024

    /// Optional trace of every rendered chunk (set before rendering starts).
    public var trace: RenderTrace?

    private let fetch: UnsafeMutablePointer<Float>
    private let fetchCapacity: Int
    private let nominalStep: Double
    private let wn: Double
    private let fadeOutStep: Double
    private let fadeInStep: Double

    // RT-thread state.
    private var mode: Mode = .silent
    private var ramp: Double = 0          // 0 … 1 envelope position
    private var step: Double
    private var integrator: Double = 0
    private var errFiltered: Double = 0
    private var overCount = 0
    private var lockedEpoch: UInt64 = 0
    private var lockedDelay: Double = 0
    private var hadData = false
    private var underrunActive = false
    private var absEMA: Double = 0
    private var peakHold: Double = 0
    private var jitterEMA: Double = 0
    private var ppmEMA: Double = 0
    private var ppmSamples = 0
    private var totalMeasurements = 0
    private var measurementsSinceJump = 0
    private var seenRelockRequests: Double = 0
    // Highest read position rendered in epoch `markEpoch` (timeline frames).
    private var markFrame: Double = 0
    private var markEpoch: UInt64 = 0
    private var markValid = false
    private var holdStartedAt: Double = -1

    // Published stats (RT writes, anyone reads) and the relock-request counter (any thread writes).
    let stats = SharedWords(count: 15)
    enum Slot {
        static let locked = 0, error = 1, meanAbs = 2, peak = 3, ppm = 4, relocks = 5, underruns = 6, callbacks = 7,
                   mode = 8, jitter = 9, relockRequests = 10, measurements = 11, holds = 12, heldSeconds = 13,
                   replayAllowed = 14
    }

    public init(inputRate: Double, outputRate: Double, tuning: Tuning = Tuning()) {
        self.inputRate = inputRate
        self.outputRate = outputRate
        self.tuning = tuning
        nominalStep = inputRate / outputRate
        step = nominalStep
        let maxStep = nominalStep * 1.01
        let bank = SincFilterBank.shared(ratio: outputRate / inputRate)
        resampler = PolyphaseResampler(bank: bank, maxOutputFramesPerCall: Self.maxChunk, maxStep: maxStep)
        fetchCapacity = bank.taps + Int((Double(Self.maxChunk) * maxStep).rounded(.up)) + 64
        fetch = .allocate(capacity: fetchCapacity * 2)
        fetch.initialize(repeating: 0, count: fetchCapacity * 2)
        wn = 2 * Double.pi * tuning.loopHz
        fadeOutStep = 1.0 / max(1, tuning.fadeOutSeconds * outputRate)
        fadeInStep = 1.0 / max(1, tuning.fadeInSeconds * outputRate)
    }

    deinit { fetch.deallocate() }

    /// Input frames the resampler reads past the playback position (filter look-ahead).
    public var lookaheadSeconds: Double { Double(resampler.bank.lookahead + 2) / inputRate }

    public var status: LockStatus {
        LockStatus(isLocked: stats.load(Slot.locked) != 0,
                   errorSeconds: stats.load(Slot.error),
                   meanAbsErrorSeconds: stats.load(Slot.meanAbs),
                   jitterSeconds: stats.load(Slot.jitter),
                   peakAbsErrorSeconds: stats.load(Slot.peak),
                   ratePPM: stats.load(Slot.ppm),
                   relocks: Int(stats.load(Slot.relocks)),
                   underruns: Int(stats.load(Slot.underruns)),
                   callbacks: Int(stats.load(Slot.callbacks)),
                   mode: Mode(rawValue: Int32(stats.load(Slot.mode))) ?? .silent,
                   measurements: Int(stats.load(Slot.measurements)),
                   holds: Int(stats.load(Slot.holds)),
                   heldSeconds: stats.load(Slot.heldSeconds))
    }

    /// Runtime switch for the monotonic-playback rule (default on; see type docs). Any thread.
    public var preventReplay: Bool {
        get { tuning.preventReplay && stats.load(Slot.replayAllowed) == 0 }
        set { stats.store(Slot.replayAllowed, newValue ? 0 : 1) }
    }

    /// Forces a re-lock with fade on the next chunk. Any thread (single control thread).
    public func requestRelock() {
        stats.store(Slot.relockRequests, stats.load(Slot.relockRequests) + 1)
    }

    /// Renders `frames` frames into planar `left`/`right`.
    /// - Parameters:
    ///   - outputHostTime: host seconds at which the device consumes the first frame
    ///     (`AudioTimeStamp.mHostTime` of the IOProc's output time).
    ///   - deviceFramesPerSecond: actual device rate in frames per host second (nominal × rate scalar).
    ///   - presentationLatency: seconds from consumption to audible (device + stream latency).
    ///   - delay: `presentationDelay + syncOffset`.
    public func render(frames: Int, outputHostTime: Double, deviceFramesPerSecond: Double,
                       presentationLatency: Double, timeline: AudioTimeline, delay: Double,
                       left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        stats.increment(Slot.callbacks)
        let snap = timeline.snapshot()
        var done = 0
        while done < frames {
            let m = min(Self.maxChunk, frames - done)
            let t = outputHostTime + Double(done) / deviceFramesPerSecond
            renderChunk(m, outputHostTime: t, rate: deviceFramesPerSecond, latency: presentationLatency,
                        timeline: timeline, head: snap.head, mapping: snap.mapping, delay: delay,
                        left: left + done, right: right + done)
            done += m
        }
    }

    private func renderChunk(_ m: Int, outputHostTime: Double, rate: Double, latency: Double,
                             timeline: AudioTimeline, head: Int64, mapping: AudioTimeline.Mapping, delay: Double,
                             left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        guard mapping.isValid, mapping.framesPerSecond > 0 else {
            memset(left, 0, m * MemoryLayout<Float>.size)
            memset(right, 0, m * MemoryLayout<Float>.size)
            mode = .silent
            ramp = 0
            stats.store(Slot.locked, 0)
            stats.store(Slot.mode, Double(Mode.silent.rawValue))
            record(outputHostTime, 0)
            return
        }

        let target = mapping.frame(atHostTime: outputHostTime + latency - delay)
        let ideal = mapping.framesPerSecond / rate
        let chunkSeconds = Double(m) / rate
        var measuredError = 0.0

        if mode == .locked || mode == .fadingIn {
            var relock = false
            let requests = stats.load(Slot.relockRequests)
            if mapping.epoch != lockedEpoch || abs(delay - lockedDelay) > tuning.delayChangeLimit || requests != seenRelockRequests {
                seenRelockRequests = requests
                relock = true
            } else {
                let (pi, pf) = resampler.position
                let ti = target.rounded(.down)
                let errFrames = Double(pi - Int64(ti)) + (pf - (target - ti))
                let e = errFrames / mapping.framesPerSecond
                measuredError = e
                if abs(e) > tuning.hardErrorLimit {
                    relock = true
                } else if abs(e) > tuning.softErrorLimit {
                    overCount += 1
                    if overCount >= tuning.softErrorCount { relock = true }
                } else {
                    overCount = 0
                }
                if !relock {
                    // Small delay changes are absorbed by the loop: re-centre the reference.
                    lockedDelay = delay
                    control(error: e, ideal: ideal, dt: chunkSeconds)
                    publishLock(e)
                }
            }
            if relock {
                stats.increment(Slot.relocks)
                mode = .fadingOut
                stats.store(Slot.locked, 0)
            }
        }

        var o = 0
        while o < m {
            switch mode {
            case .silent, .holding:
                // (Re)position at the target — unless that is behind audio already rendered in
                // this epoch: then stay silent until the target reaches the mark.
                let t = target + Double(o) * ideal
                let guarded = tuning.preventReplay && stats.load(Slot.replayAllowed) == 0
                let behind = guarded && markValid && mapping.epoch == markEpoch ? markFrame - t : 0
                if behind <= 0 {
                    // Account the held programme only if the hold ended in its own epoch.
                    if mode == .holding && holdStartedAt >= 0 && mapping.epoch == markEpoch {
                        stats.store(Slot.heldSeconds, stats.load(Slot.heldSeconds) + (t - holdStartedAt) / mapping.framesPerSecond)
                    }
                    holdStartedAt = -1
                    jump(to: t, ideal: ideal, mapping: mapping, delay: delay)
                    mode = .fadingIn
                    ramp = 0
                } else {
                    if holdStartedAt < 0 {
                        holdStartedAt = t
                        stats.increment(Slot.holds)
                    }
                    mode = .holding
                    let k = min(m - o, max(1, Int((behind / ideal).rounded(.up))))
                    memset(left + o, 0, k * MemoryLayout<Float>.size)
                    memset(right + o, 0, k * MemoryLayout<Float>.size)
                    o += k
                }
            case .fadingOut:
                let k = min(m - o, max(1, Int((ramp / fadeOutStep).rounded(.up))))
                renderSegment(k, timeline: timeline, head: head, left: left + o, right: right + o)
                applyRamp(k, left: left + o, right: right + o, delta: -fadeOutStep)
                o += k
                if ramp <= 0 {
                    ramp = 0
                    mode = .holding      // next pass decides: jump now, or hold until the mark
                }
            case .fadingIn:
                let k = min(m - o, max(1, Int(((1 - ramp) / fadeInStep).rounded(.up))))
                renderSegment(k, timeline: timeline, head: head, left: left + o, right: right + o)
                applyRamp(k, left: left + o, right: right + o, delta: fadeInStep)
                o += k
                if ramp >= 1 { ramp = 1; mode = .locked }
            case .locked:
                renderSegment(m - o, timeline: timeline, head: head, left: left + o, right: right + o)
                o = m
            }
        }
        stats.store(Slot.mode, Double(mode.rawValue))
        if mode == .holding { stats.store(Slot.locked, 0) }
        // Applied rate, averaged (plain mean while warming up, then ≈3 s EMA).
        let ppm = (step / nominalStep - 1) * 1e6
        ppmSamples += 1
        ppmEMA += max(1 - exp(-chunkSeconds / 3.0), 1 / Double(ppmSamples)) * (ppm - ppmEMA)
        stats.store(Slot.ppm, ppmEMA)
        record(outputHostTime, measuredError)
    }

    private func record(_ t: Double, _ e: Double) {
        guard let trace else { return }
        trace.append(.init(outputHostTime: t, errorSeconds: e, ratePPM: (step / nominalStep - 1) * 1e6,
                           mode: mode.rawValue, relocks: Int32(stats.load(Slot.relocks))))
    }

    private func jump(to target: Double, ideal: Double, mapping: AudioTimeline.Mapping, delay: Double) {
        resampler.reset(position: target)
        if !markValid || mapping.epoch != markEpoch {
            markEpoch = mapping.epoch
            markFrame = target
            markValid = true
        }
        measurementsSinceJump = 0
        stats.store(Slot.measurements, 0)
        seenRelockRequests = stats.load(Slot.relockRequests)   // a resync asked during a hold is satisfied by this jump
        lockedEpoch = mapping.epoch
        lockedDelay = delay
        overCount = 0
        errFiltered = 0
        // The integrator holds the learned drift beyond feed-forward; keep it across re-locks.
        step = ideal * (1 + integrator)
        underrunActive = false
    }

    private func control(error e: Double, ideal: Double, dt: Double) {
        // Adapt to measurement noise: slower loop and longer error filter when jittery.
        let noise = min(max(jitterEMA / tuning.jitterReference, 1), 10)
        let a = 1 - exp(-dt / (tuning.errorFilterSeconds * noise))
        errFiltered += a * (e - errFiltered)
        jitterEMA += (1 - exp(-dt / 2.0)) * (abs(e - errFiltered) - jitterEMA)
        stats.store(Slot.jitter, jitterEMA)
        let w = wn / noise.squareRoot()
        let kp = 2 * tuning.damping * w
        let ki = w * w
        var p = -kp * errFiltered
        let saturated = abs(p) > tuning.maxProportional
        p = min(max(p, -tuning.maxProportional), tuning.maxProportional)
        if !saturated {
            integrator -= ki * errFiltered * dt
            integrator = min(max(integrator, -tuning.maxIntegral), tuning.maxIntegral)
        }
        step = ideal * (1 + integrator + p)
    }

    private func publishLock(_ e: Double) {
        let ae = abs(e)
        totalMeasurements += 1
        measurementsSinceJump += 1
        // Plain mean while warming up so the first values shown are measurements, not zeros.
        absEMA += max(0.01, 1 / Double(totalMeasurements)) * (ae - absEMA)
        peakHold = max(ae, peakHold * 0.995)
        stats.store(Slot.error, e)
        stats.store(Slot.meanAbs, absEMA)
        stats.store(Slot.peak, peakHold)
        stats.store(Slot.measurements, Double(measurementsSinceJump))
        stats.store(Slot.locked, mode == .locked && measurementsSinceJump >= tuning.lockConfirmMeasurements ? 1 : 0)
    }

    private func renderSegment(_ k: Int, timeline: AudioTimeline, head: Int64,
                               left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        let need = min(resampler.inputFramesNeeded(outputFrames: k, step: step), fetchCapacity)
        if need > 0 {
            let start = resampler.nextInputFrame
            let got = timeline.read(from: start, into: fetch, frameCount: need)
            if got > 0 { hadData = true }
            let late = got < need && start + Int64(need) > head
            if late && hadData && !underrunActive { stats.increment(Slot.underruns) }
            underrunActive = late && hadData
            resampler.append(interleaved: fetch, frames: need)
        }
        resampler.process(outputFrames: k, step: step, left: left, right: right)
        let p = resampler.positionDouble
        if p > markFrame { markFrame = p }
    }

    /// Raised-cosine envelope; `ramp` moves linearly by `delta` per frame, clamped to 0…1.
    private func applyRamp(_ k: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, delta: Double) {
        var r = ramp
        for i in 0..<k {
            r = min(1, max(0, r + delta))
            let g = Float(0.5 - 0.5 * cos(Double.pi * r))
            left[i] *= g
            right[i] *= g
        }
        ramp = r
    }
}
