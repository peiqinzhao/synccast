import Foundation
import LocalOutputKit
import SyncCastCore

/// Ground truth for a synthetic writer: piecewise-linear frame ↔ time segments, one per
/// contiguous run of frames (a new one starts wherever the timeline index jumps or restarts —
/// bridged stall, re-anchor, FLUSH). Times are the nominal (jitter-free) timestamps the writer
/// reported, i.e. what the mapping is supposed to say.
struct TruthModel {
    var rate: Double
    private(set) var segments: [(frame: Int64, time: Double)] = []
    private var nextFrame: Int64 = .min

    init(rate: Double) { self.rate = rate }

    /// Records a block of `count` frames written at timeline index `frame`, first frame at `time`.
    mutating func wrote(frame: Int64, count: Int, time: Double) {
        // New segment when the index jumps (bridged stall, FLUSH) or the time leaves the line
        // (re-anchor after a backward / long jump with contiguous indexes).
        let offLine = segments.last.map { abs($0.time + Double(frame - $0.frame) / rate - time) > 0.001 } ?? true
        if frame != nextFrame || offLine {
            segments.append((frame, time))
        }
        nextFrame = frame + Int64(count)
    }

    /// Segment in force at host time `t` (segments are in time order).
    func segment(at t: Double) -> (frame: Int64, time: Double)? {
        var found: (frame: Int64, time: Double)? = nil
        for s in segments where s.time <= t + 1e-9 { found = s }
        return found ?? segments.first
    }

    /// The marker pulse nearest to host time `t`, and the time its centre was written for.
    func pulse(near t: Double) -> (center: Int64, time: Double)? {
        guard let s = segment(at: t) else { return nil }
        let f = Double(s.frame) + (t - s.time) * rate
        let k = ((f - Double(Pulse.offset)) / Double(Pulse.spacing)).rounded()
        let center = Pulse.offset + Int64(k) * Pulse.spacing
        return (center, s.time + Double(center - s.frame) / rate)
    }

    func time(ofFrame f: Int64, at hint: Double) -> Double? {
        guard let s = segment(at: hint) else { return nil }
        return s.time + Double(f - s.frame) / rate
    }
}

/// Fills interleaved stereo with marker pulses for timeline frames `start ..< start + count`.
func fillPulses(_ buf: inout [Float], start: Int64, count: Int, amplitude: Float) {
    for i in 0..<count {
        let f = start + Int64(i)
        let r = (f - Pulse.offset) % Pulse.spacing
        let nearest = f - (r > Pulse.spacing / 2 ? r - Pulse.spacing : (r < -Pulse.spacing / 2 ? r + Pulse.spacing : r))
        let v = Pulse.value(f, center: nearest, amplitude: amplitude)
        buf[2 * i] = v
        buf[2 * i + 1] = v
    }
}

/// A detected marker: which timeline frame, when it became audible, error vs expectation.
struct Hit { var center: Int64; var audible: Double; var error: Double }

/// Programme continuity of a hit sequence (audible order): a step back in frame index within one
/// epoch is a replay. Returns (replay count, replayed seconds).
func replays(_ hits: [Hit], rate: Double, epochBreaks: [Double]) -> (Int, Double) {
    var n = 0, secs = 0.0
    for i in 1..<max(1, hits.count) {
        let a = hits[i - 1], b = hits[i]
        if epochBreaks.contains(where: { $0 > a.audible - 0.5 && $0 < b.audible }) { continue }
        if b.center <= a.center { n += 1; secs += Double(a.center - b.center + Pulse.spacing) / rate }
    }
    return (n, secs)
}

/// Offline simulation of capture → timeline → DriftLockedRenderer → device with independent
/// simulated clocks. Runs much faster than real time and knows the *true* schedule, so it
/// measures the renderer's actual output timing (via pulse markers), not just its own estimate.
struct SimScenario {
    enum CaptureEvent { case stall(Double), timestampJump(Double), reset }
    var name: String
    var deviceRate = 48_000.0
    var devicePPM = -37.0               // device crystal vs host clock
    var rateScalarErrorPPM = 3.0        // HAL's rate-scalar estimate error (integrator must absorb it)
    var bufferFrames = 512
    var latencyFrames = 96
    var safetyFrames = 74
    var halJitter = 0.0                 // ± seconds on reported output host times (true times stay smooth)
    var sourcePPM = 23.0                // capture clock vs host clock
    var captureChunk = 512
    var captureJitter = 30e-6
    var duration = 40.0
    var receiverMode = false
    /// (time, presentationDelay, syncOffset) changes; first entry applies at t = 0.
    var schedule: [(Double, Double, Double)] = [(0, 0.080, 0)]
    var captureEvents: [(Double, CaptureEvent)] = []
    /// Receiver: drop every n-th packet and deliver it 0.3 s later (retransmission).
    var retransmitEvery = 0
    /// Receiver: FLUSH at this time — new epoch, frame indexes restart 1 000 000 lower.
    var flushAt: Double? = nil
    var tuning = DriftLockedRenderer.Tuning()
    var expectedRelocks = 0
    var expectedHolds = 0
    var expectedUnderruns = 0
}

struct SimResult {
    var acquisition: Double = .nan
    var steadyRMS = 0.0, steadyMax = 0.0
    var finalPPM = 0.0, expectedPPM = 0.0
    var pulseRMS = 0.0, pulseMax = 0.0, pulseCount = 0
    var earlyPulseMax = 0.0
    var relocks = 0, underruns = 0, holds = 0, heldSeconds = 0.0
    var replayCount = 0, replaySeconds = 0.0
    var stallChecks: [(String, Bool)] = []
    var transitions: [String] = []
}

func runSimulation(_ sc: SimScenario) -> SimResult {
    let inRate = 44_100.0
    let timeline = AudioTimeline(sampleRate: inRate, minimumCapacitySeconds: 12)
    let renderer = DriftLockedRenderer(inputRate: inRate, outputRate: sc.deviceRate, tuning: sc.tuning)
    let trace = RenderTrace(capacity: 1 << 18)
    renderer.trace = trace
    var rng = SystemRandomNumberGenerator()

    let T0 = 5_000.0
    let srcRate = inRate * (1 + sc.sourcePPM * 1e-6)
    let devRate = sc.deviceRate * (1 + sc.devicePPM * 1e-6)
    let reportedRate = devRate * (1 + sc.rateScalarErrorPPM * 1e-6)
    let latency = Double(sc.latencyFrames) / sc.deviceRate
    let pulseAmp: Float = 0.5
    var truth = TruthModel(rate: srcRate)

    func params(at t: Double) -> (Double, Double) {
        var d = sc.schedule[0].1, o = sc.schedule[0].2
        for (ts, dd, oo) in sc.schedule where ts <= t { d = dd; o = oo }
        return (d, o)
    }

    // Recorded output with TRUE audible times.
    let totalOut = Int(sc.duration * sc.deviceRate) + sc.bufferFrames
    var out = [Float](repeating: 0, count: totalOut)
    var blockStarts: [(Int, Double)] = []
    var outCount = 0
    var left = [Float](repeating: 0, count: sc.bufferFrames)
    var right = [Float](repeating: 0, count: sc.bufferFrames)
    var chunk = [Float](repeating: 0, count: max(sc.captureChunk, 352) * 2)

    // Writer clock: `produced` frames of source time since T0, plus accumulated stall time;
    // `stampShift` is added to reported timestamps (backward jump); receiver index offset for FLUSH.
    var produced: Int64 = 0
    var stallTime = 0.0
    var stampShift = 0.0
    var eventIndex = 0
    var flushed = false
    var indexShift: Int64 = 0
    var lastMappingUpdate = -1.0
    var pending: [(due: Double, frame: Int64, time: Double)] = []   // receiver retransmissions
    var packetNo = 0
    var deviceCycle = 0
    let D0 = T0 + 0.05
    let endTime = T0 + sc.duration

    while true {
        let chunkFrames = sc.receiverMode ? 352 : sc.captureChunk
        let sourceTime = T0 + Double(produced) / srcRate + stallTime      // true time of next frame
        let captureReady = sc.receiverMode ? sourceTime - 1.0 : sourceTime + Double(chunkFrames) / srcRate + 0.001
        let nextRetransmit = pending.first?.due ?? .infinity
        let outTrue = D0 + Double(deviceCycle * sc.bufferFrames) / devRate
        let wake = outTrue - Double(sc.bufferFrames + sc.safetyFrames) / devRate
        if wake > endTime { break }

        if nextRetransmit <= min(captureReady, wake) {
            let p = pending.removeFirst()
            fillPulses(&chunk, start: p.frame, count: 352, amplitude: pulseAmp)
            chunk.withUnsafeBufferPointer { timeline.write(at: p.frame, $0.baseAddress!, frameCount: 352) }
            continue
        }
        if captureReady <= wake {
            if !sc.receiverMode, eventIndex < sc.captureEvents.count, sourceTime - T0 >= sc.captureEvents[eventIndex].0 {
                switch sc.captureEvents[eventIndex].1 {
                case .stall(let s): stallTime += s
                case .timestampJump(let j): stampShift += j
                case .reset: timeline.reset()
                }
                eventIndex += 1
                continue
            }
            if sc.receiverMode, let fa = sc.flushAt, !flushed, sourceTime - 1.0 - T0 >= fa {
                flushed = true
                indexShift -= 1_000_000
                lastMappingUpdate = -1     // the next sync is a discontinuity
            }
            if sc.receiverMode {
                let frame = produced + indexShift
                let heard = sourceTime
                truth.wrote(frame: frame, count: chunkFrames, time: heard)
                packetNo += 1
                if sc.retransmitEvery > 0 && packetNo % sc.retransmitEvery == 0 {
                    // Lost: retransmitted 0.3 s later. Advance the head with a silent placeholder
                    // only if a later packet arrives first (write(at:) zero-fills gaps itself).
                    pending.append((captureReady + 0.3, frame, heard))
                } else {
                    fillPulses(&chunk, start: frame, count: chunkFrames, amplitude: pulseAmp)
                    chunk.withUnsafeBufferPointer { timeline.write(at: frame, $0.baseAddress!, frameCount: chunkFrames) }
                }
                if captureReady - lastMappingUpdate >= 1.0 {
                    let noise = Double.random(in: -20e-6...20e-6, using: &rng)
                    timeline.setMapping(anchorFrame: Double(frame), anchorHostTime: heard + noise,
                                        framesPerSecond: inRate, discontinuity: lastMappingUpdate < 0)
                    lastMappingUpdate = captureReady
                }
            } else {
                let stamp = sourceTime + stampShift
                let at = timeline.appendPosition(forHostTime: stamp)
                fillPulses(&chunk, start: at, count: chunkFrames, amplitude: pulseAmp)
                let jitter = Double.random(in: -sc.captureJitter...sc.captureJitter, using: &rng)
                let landed = chunk.withUnsafeBufferPointer {
                    timeline.append($0.baseAddress!, frameCount: chunkFrames, hostTime: stamp + jitter)
                }
                truth.wrote(frame: landed, count: chunkFrames, time: stamp)
            }
            produced += Int64(chunkFrames)
            continue
        }

        let reported = outTrue + Double.random(in: -sc.halJitter...max(sc.halJitter, 0), using: &rng)
        let (d, o) = params(at: wake - T0)
        left.withUnsafeMutableBufferPointer { l in right.withUnsafeMutableBufferPointer { r in
            renderer.render(frames: sc.bufferFrames, outputHostTime: reported, deviceFramesPerSecond: reportedRate,
                            presentationLatency: latency, timeline: timeline, delay: d + o,
                            left: l.baseAddress!, right: r.baseAddress!)
        } }
        if outCount + sc.bufferFrames <= totalOut {
            blockStarts.append((outCount, outTrue + latency))
            for i in 0..<sc.bufferFrames { out[outCount + i] = left[i] }
            outCount += sc.bufferFrames
        }
        deviceCycle += 1
    }

    // ---- Analysis
    var res = SimResult()
    let entries = trace.snapshot()
    let st = renderer.status
    res.relocks = st.relocks
    res.underruns = st.underruns
    res.holds = st.holds
    res.heldSeconds = st.heldSeconds
    let lastT = entries.last?.outputHostTime ?? 0
    let tail = entries.filter { $0.outputHostTime > lastT - 10 && $0.mode == DriftLockedRenderer.Mode.locked.rawValue }
    res.finalPPM = Stats(tail.map { $0.ratePPM }).mean
    res.expectedPPM = ((1 + sc.sourcePPM * 1e-6) / (1 + sc.devicePPM * 1e-6) - 1) * 1e6

    // Event times (relative): schedule changes, capture events (in source time; the stall moves
    // later events by its length), flush.
    var events: [Double] = sc.schedule.dropFirst().map { $0.0 }
    var shift = 0.0
    for (t, e) in sc.captureEvents { events.append(t + shift); if case .stall(let s) = e { shift += s } }
    if let f = sc.flushAt { events.append(f) }
    let renderLead = Double(sc.bufferFrames + sc.safetyFrames + sc.latencyFrames) / sc.deviceRate
    func nearEvent(_ t: Double, after: Double) -> Bool { events.contains { t > $0 - 0.05 && t < $0 + after } }

    // Lock acquisition: first time after which |error| < threshold for a full second.
    let lockThreshold = 50e-6 + 1.2 * sc.halJitter + (sc.receiverMode ? 50e-6 : 0)
    var streakStart: Double? = nil
    var firstLocked: Double? = nil
    for e in entries {
        if e.mode == DriftLockedRenderer.Mode.locked.rawValue && abs(e.errorSeconds) < lockThreshold {
            if streakStart == nil { streakStart = e.outputHostTime }
            if e.outputHostTime - streakStart! >= 1.0 { firstLocked = streakStart; break }
        } else { streakStart = nil }
    }
    if let fl = firstLocked, let firstAudio = entries.first(where: { $0.mode != DriftLockedRenderer.Mode.silent.rawValue })?.outputHostTime {
        res.acquisition = fl - firstAudio
    }
    let steady = entries.filter { e in
        let t = e.outputHostTime - T0
        return e.mode == DriftLockedRenderer.Mode.locked.rawValue && t > 3 && !nearEvent(t, after: 5)
    }.map { $0.errorSeconds }
    res.steadyRMS = Stats(steady).rms
    res.steadyMax = Stats(steady).maxAbs

    // Pulses: expected audible = written time of the centre + delay + offset in force.
    let samples = Array(out[0..<outCount])
    let centroids = Pulse.detect(samples, threshold: pulseAmp * 0.25, minSpacing: Int(Double(Pulse.spacing) * sc.deviceRate / inRate * 0.8))
    var hits: [Hit] = []
    var bi = 0
    for c in centroids {
        while bi + 1 < blockStarts.count && Double(blockStarts[bi + 1].0) <= c { bi += 1 }
        let (s0, a0) = blockStarts[bi]
        let audible = a0 + (c - Double(s0)) / devRate
        let (d, o) = params(at: audible - T0 - renderLead)
        let written = audible - (sc.receiverMode ? 0 : d) - o
        guard let p = truth.pulse(near: written) else { continue }
        let err = audible - (p.time + (sc.receiverMode ? 0 : d) + o)
        if abs(err) < 0.01 { hits.append(Hit(center: p.center, audible: audible, error: err)) }
    }
    var errs: [Double] = []
    for h in hits {
        let tRel = h.audible - T0
        if nearEvent(tRel - renderLead, after: 5) || tRel < 1.0 { continue }
        if tRel < 5 { res.earlyPulseMax = max(res.earlyPulseMax, abs(h.error)) } else { errs.append(h.error) }
    }
    res.pulseRMS = Stats(errs).rms
    res.pulseMax = Stats(errs).maxAbs
    res.pulseCount = errs.count

    // Monotonic playback within an epoch (epoch breaks: true discontinuities and FLUSH).
    var breaks: [Double] = []
    shift = 0
    for (t, e) in sc.captureEvents {
        switch e { case .stall(let s): if s > 5 { breaks.append(T0 + t + s + shift) }; shift += s
                   case .timestampJump, .reset: breaks.append(T0 + t + shift) }
    }
    if let f = sc.flushAt { breaks.append(T0 + f) }
    (res.replayCount, res.replaySeconds) = replays(hits, rate: inRate, epochBreaks: breaks.map { $0 + 0.0 })

    // Delay/offset increases: the programme must continue with the next marker (no replay, no skip
    // beyond a marker lost in the fades).
    for (i, ch) in sc.schedule.enumerated() where i > 0 {
        let prev = sc.schedule[i - 1]
        let delta = (ch.1 + ch.2) - (prev.1 + prev.2)
        guard abs(delta) > 0.0005 else { continue }
        let tEv = T0 + ch.0 + renderLead
        guard let before = hits.last(where: { $0.audible < tEv - 0.01 }), let after = hits.first(where: { $0.audible > tEv }) else { continue }
        let step = Int((after.center - before.center) / Pulse.spacing)
        let gap = after.audible - before.audible
        res.transitions.append(String(format: "%+.1f ms at %.0f s: markers %d → %d (%@), %.0f ms between them",
                                      delta * 1000, ch.0, before.center / Pulse.spacing, after.center / Pulse.spacing,
                                      step == 1 ? "continuous" : (step > 1 ? "skips \(step - 1)" : "REPLAYS \(1 - step)") as NSString, gap * 1000))
        if delta > 0 { res.stallChecks.append(("delay/offset +\(String(format: "%.1f", delta * 1000)) ms continues the programme (step \(step))", step >= 1 && step <= 2)) }
    }

    // Bridged stalls: audio captured before the stall still plays on time, audio after it too.
    shift = 0
    for (t, e) in sc.captureEvents {
        guard case .stall(let s) = e else { continue }
        defer { shift += s }
        guard s <= 5 else { continue }
        let stallStart = T0 + t + shift
        let (d, o) = params(at: t + shift)
        let preFrom = stallStart - d - o + 0.05, preTo = stallStart - 0.02
        let preExpected = Int(((preTo - preFrom) * 10).rounded())
        let pre = hits.filter { h in
            guard let wt = truth.time(ofFrame: h.center, at: h.audible - d - o) else { return false }
            return wt >= preFrom && wt <= preTo
        }
        let post = hits.filter { $0.audible > stallStart + s + d + o + 0.1 && $0.audible < stallStart + s + d + o + 3 }
        let preOK = pre.count >= preExpected - 1 && Stats(pre.map(\.error)).maxAbs < 30e-6
        let postOK = post.count >= 25 && Stats(post.map(\.error)).maxAbs < 30e-6
        res.stallChecks.append((String(format: "bridged %.0f ms stall: %d/%d markers captured just before it played on time (max %.1f µs)",
                                       s * 1000, pre.count, preExpected, Stats(pre.map(\.error)).maxAbs * 1e6), preOK))
        res.stallChecks.append((String(format: "bridged %.0f ms stall: markers after it on time (n=%d, max %.1f µs)",
                                       s * 1000, post.count, Stats(post.map(\.error)).maxAbs * 1e6), postOK))
    }
    return res
}

func runSimulationTests() {
    Probe.section("Drift-locked renderer: simulated clocks (capture → timeline → renderer → device)")
    var scenarios: [SimScenario] = []

    var a = SimScenario(name: "sender 48k: delay↑ offset↑ (held), 0.3 ms slew, bridged stall, delay↓")
    a.schedule = [(0, 0.080, 0), (10, 0.300, 0), (15, 0.300, 0.025), (20, 0.300, 0.0253), (32, 0.150, 0.0253)]
    a.captureEvents = [(26, .stall(0.2))]
    a.duration = 40
    a.expectedRelocks = 3; a.expectedHolds = 2
    scenarios.append(a)

    var b = SimScenario(name: "sender 48k: true discontinuities (reset, stamp −0.1 s, 6 s stall)")
    b.schedule = [(0, 0.300, 0)]
    b.captureEvents = [(8, .reset), (16, .timestampJump(-0.1)), (24, .stall(6))]
    b.duration = 40
    // Each changes the epoch while the sink is locked (reset() and the next append fall between
    // two IO cycles, so the sink sees the new epoch directly). The 6 s stall starves the sink
    // (one underrun episode) — the source's outage, not a sink fault.
    b.expectedRelocks = 3; b.expectedHolds = 0; b.expectedUnderruns = 1
    scenarios.append(b)

    var c = SimScenario(name: "sender 44.1k device, +80 ppm, large buffers")
    c.deviceRate = 44_100; c.devicePPM = 80; c.bufferFrames = 1024; c.latencyFrames = 300; c.duration = 25
    scenarios.append(c)

    var d = SimScenario(name: "sender 96k, HAL jitter ±100 µs")
    d.deviceRate = 96_000; d.halJitter = 100e-6; d.duration = 25; d.bufferFrames = 480
    scenarios.append(d)

    var e = SimScenario(name: "Bluetooth-like: 16 kHz HFP, jitter ±300 µs")
    e.deviceRate = 16_000; e.halJitter = 300e-6; e.bufferFrames = 256; e.latencyFrames = 2400; e.devicePPM = 150; e.duration = 25
    e.rateScalarErrorPPM = 40; e.schedule = [(0, 0.250, 0)]
    scenarios.append(e)

    var f = SimScenario(name: "receiver: write(at:), retransmits, setMapping refinements, FLUSH")
    f.receiverMode = true; f.schedule = [(0, 0, 0)]; f.sourcePPM = 50; f.duration = 30
    f.retransmitEvery = 37; f.flushAt = 15
    f.expectedRelocks = 1    // the FLUSH epoch
    scenarios.append(f)

    print("        scenario                                                     acquire  trace rms/max µs  pulse rms/max µs (n)  ppm (expected)     relocks holds")
    for sc in scenarios {
        let r = runSimulation(sc)
        print(String(format: "        %-60@ %5.0f ms  %6.2f / %6.2f   %6.2f / %6.2f (%3d)  %+7.2f (%+7.2f)   %d  %d (%.3f s held)",
                     sc.name as NSString, r.acquisition * 1000, r.steadyRMS * 1e6, r.steadyMax * 1e6,
                     r.pulseRMS * 1e6, r.pulseMax * 1e6, r.pulseCount, r.finalPPM, r.expectedPPM, r.relocks, r.holds, r.heldSeconds))
        for t in r.transitions { Probe.note("  \(t)") }
        let traceAllowance = sc.halJitter * 1.5 + (sc.receiverMode ? 80e-6 : 0)
        let pulseAllowance = sc.halJitter * 0.3 + (sc.receiverMode ? 35e-6 : 0)
        let tag = "[\(sc.name)]"
        Probe.check(r.acquisition.isFinite && r.acquisition < 1.0, "\(tag) locks within 1 s (\(String(format: "%.0f", r.acquisition * 1000)) ms)")
        Probe.check(r.steadyMax < 20e-6 + traceAllowance, "\(tag) steady-state lock error max \(String(format: "%.1f", r.steadyMax * 1e6)) µs")
        Probe.check(r.pulseCount > Int(sc.duration * 1.5) && r.pulseMax < 25e-6 + pulseAllowance,
                    "\(tag) delivered pulse timing vs true schedule: max \(String(format: "%.1f", r.pulseMax * 1e6)) µs over \(r.pulseCount) pulses")
        Probe.check(abs(r.finalPPM - r.expectedPPM) < 3 + sc.halJitter * 5e4 + (sc.receiverMode ? 5 : 0),
                    "\(tag) tracked rate \(String(format: "%+.2f", r.finalPPM)) ppm ≈ expected \(String(format: "%+.2f", r.expectedPPM))")
        Probe.check(r.relocks == sc.expectedRelocks && r.holds == sc.expectedHolds,
                    "\(tag) re-locks \(r.relocks) == \(sc.expectedRelocks), backward re-locks held silent \(r.holds) == \(sc.expectedHolds)")
        Probe.check(r.underruns == sc.expectedUnderruns, "\(tag) underruns \(r.underruns) == \(sc.expectedUnderruns)")
        Probe.check(r.replayCount == 0, String(format: "%@ no programme replayed within an epoch (%d replays, %.2f s)", tag, r.replayCount, r.replaySeconds))
        for (what, ok) in r.stallChecks { Probe.check(ok, "\(tag) \(what)") }
    }

    // Before/after for the monotonic rule: scenario 1 with the guard off is what the previous
    // renderer did (re-lock straight to the target).
    var old = a
    old.tuning.preventReplay = false
    let r = runSimulation(old)
    Probe.note("same scenario with the replay guard off (previous behaviour):")
    for t in r.transitions { Probe.note("  \(t)") }
    Probe.note(String(format: "  → %d replays, %.2f s of programme heard twice; with the guard: 0 replays, %.3f s held silent instead",
                      r.replayCount, r.replaySeconds, runSimulation(a).heldSeconds))
    Probe.check(r.replayCount > 0, "comparison run reproduces the old replay (so the replay detector works)")
}
