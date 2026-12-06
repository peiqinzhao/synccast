import CoreAudio
import Foundation
import LocalOutputKit
import SyncCastCore

// MARK: - Helpers

final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

/// Runs an async closure to completion from synchronous probe code.
func blocking<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    let box = Box<Result<T, Error>?>(nil)
    Task.detached {
        do { box.value = .success(try await body()) } catch { box.value = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try box.value!.get()
}

func sleepUntil(_ hostTime: Double) {
    let now = HostClock.now()
    if hostTime > now { usleep(useconds_t(min(10, hostTime - now) * 1e6)) }
}

func findDevice(_ query: String) -> OutputDevice? {
    let devices = OutputDeviceCatalog().devices()
    return devices.first { $0.uid == query } ?? devices.first { $0.name == query }
        ?? devices.first { $0.name.localizedCaseInsensitiveContains(query) }
}

/// Mimics a capture source: appends 512-frame chunks as they "complete" in real time, from a
/// clock running `ppm` off the host clock, with ±20 µs timestamp jitter. Marker pulses are laid
/// on the timeline frames the chunk will occupy (`appendPosition`), and every block is recorded
/// in a `TruthModel` (frame ↔ nominal timestamp), so bridged stalls and re-anchors stay exact.
final class SyntheticCapture: @unchecked Sendable {
    let timeline: AudioTimeline
    let srcRate: Double
    let amplitude: Float
    let chunk = 512
    private let lock = NSLock()
    private var running = false
    private var stallRequest = 0.0
    private var jumpRequest = 0.0
    private var resetRequest = false
    private var model: TruthModel
    private(set) var t0 = 0.0
    private let done = DispatchSemaphore(value: 0)

    init(timeline: AudioTimeline, ppm: Double, amplitude: Float) {
        self.timeline = timeline
        srcRate = timeline.sampleRate * (1 + ppm * 1e-6)
        self.amplitude = amplitude
        model = TruthModel(rate: srcRate)
    }

    var truth: TruthModel { lock.lock(); defer { lock.unlock() }; return model }

    func start() {
        t0 = HostClock.now() + 0.005
        running = true
        let t = Thread { [unowned self] in self.loop() }
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() {
        lock.lock(); let was = running; running = false; lock.unlock()
        if was { done.wait() }
    }

    /// Capture stops delivering for `seconds` (≤ 5 s: the timeline bridges it, mapping kept).
    func requestStall(seconds: Double) { lock.lock(); stallRequest += seconds; lock.unlock() }
    /// Reported timestamps jump by `seconds` (negative = backwards: a true discontinuity).
    func requestTimestampJump(seconds: Double) { lock.lock(); jumpRequest += seconds; lock.unlock() }
    /// The writer resets the timeline (new epoch on the next append).
    func requestReset() { lock.lock(); resetRequest = true; lock.unlock() }

    private func loop() {
        var buf = [Float](repeating: 0, count: chunk * 2)
        var produced: Int64 = 0
        var stall = 0.0, shift = 0.0
        var rng = SystemRandomNumberGenerator()
        while true {
            lock.lock()
            let keep = running
            stall += stallRequest; stallRequest = 0
            shift += jumpRequest; jumpRequest = 0
            let doReset = resetRequest; resetRequest = false
            lock.unlock()
            if !keep { break }
            if doReset { timeline.reset() }
            let start = t0 + Double(produced) / srcRate + stall       // true capture time of the chunk
            sleepUntil(start + Double(chunk) / srcRate + 0.0005)
            let stamp = start + shift
            let ts = stamp + Double.random(in: -20e-6...20e-6, using: &rng)
            let at = timeline.appendPosition(forHostTime: ts)
            fillPulses(&buf, start: at, count: chunk, amplitude: amplitude)
            let landed = buf.withUnsafeBufferPointer { timeline.append($0.baseAddress!, frameCount: chunk, hostTime: ts) }
            lock.lock(); model.wrote(frame: landed, count: chunk, time: stamp); lock.unlock()
            produced += Int64(chunk)
        }
        done.signal()
    }
}

/// Mimics ReceiverKit: RAOP-sized packets written with `write(at:)` about 1 s before they are
/// due; every `retransmitEvery`-th packet is "lost" and arrives 0.3 s later (behind the head,
/// ahead of the read position); a "must be heard at" mapping refreshed every second (nominal
/// rate, sender clock +ppm, ±20 µs clock-sync noise); `requestFlush()` starts a new epoch with
/// frame indexes 1 000 000 lower.
final class SyntheticReceiver: @unchecked Sendable {
    let timeline: AudioTimeline
    let srcRate: Double
    let amplitude: Float
    let retransmitEvery: Int
    let base: Int64 = 7_000_000
    private(set) var h0 = 0.0
    private var running = false
    private var flushRequest = false
    private var model: TruthModel
    private(set) var retransmitted = 0
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)

    init(timeline: AudioTimeline, ppm: Double, amplitude: Float, retransmitEvery: Int = 0) {
        self.timeline = timeline
        srcRate = timeline.sampleRate * (1 + ppm * 1e-6)
        self.amplitude = amplitude
        self.retransmitEvery = retransmitEvery
        model = TruthModel(rate: srcRate)
    }

    var truth: TruthModel { lock.lock(); defer { lock.unlock() }; return model }

    func start() {
        h0 = HostClock.now() + 1.2
        running = true
        let t = Thread { [unowned self] in self.loop() }
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() {
        lock.lock(); let was = running; running = false; lock.unlock()
        if was { done.wait() }
    }

    func requestFlush() { lock.lock(); flushRequest = true; lock.unlock() }

    private func loop() {
        let packet = 352
        var buf = [Float](repeating: 0, count: packet * 2)
        var produced: Int64 = 0
        var shift: Int64 = 0
        var lastSync = -10.0
        var discontinuity = true
        var pending: [(due: Double, frame: Int64)] = []
        var n = 0
        var rng = SystemRandomNumberGenerator()
        while true {
            lock.lock()
            let keep = running
            if flushRequest { flushRequest = false; shift -= 1_000_000; discontinuity = true; lastSync = -10 }
            lock.unlock()
            if !keep { break }
            let heard = h0 + Double(produced) / srcRate
            let nextDue = heard - 1.0
            if let p = pending.first, p.due <= nextDue {
                sleepUntil(p.due)
                pending.removeFirst()
                fillPulses(&buf, start: p.frame, count: packet, amplitude: amplitude)
                buf.withUnsafeBufferPointer { timeline.write(at: p.frame, $0.baseAddress!, frameCount: packet) }
                lock.lock(); retransmitted += 1; lock.unlock()
                continue
            }
            sleepUntil(nextDue)
            let frame = base + produced + shift
            lock.lock(); model.wrote(frame: frame, count: packet, time: heard); lock.unlock()
            n += 1
            if retransmitEvery > 0 && n % retransmitEvery == 0 {
                pending.append((nextDue + 0.3, frame))
            } else {
                fillPulses(&buf, start: frame, count: packet, amplitude: amplitude)
                buf.withUnsafeBufferPointer { timeline.write(at: frame, $0.baseAddress!, frameCount: packet) }
            }
            let now = HostClock.now()
            if now - lastSync >= 1.0 {
                let noise = Double.random(in: -20e-6...20e-6, using: &rng)
                timeline.setMapping(anchorFrame: Double(frame), anchorHostTime: heard + noise, framesPerSecond: nil, discontinuity: discontinuity)
                discontinuity = false
                lastSync = now
            }
            produced += Int64(packet)
        }
        done.signal()
    }
}

// MARK: - Analysis

/// Detects marker pulses in a sink's tap; `expect(audible)` names the pulse heard at that time
/// and when it should have been audible.
func detectHits(tap: OutputTap, amplitude: Float, deviceRate: Double,
                expect: (Double) -> (center: Int64, audible: Double)?) -> [Hit] {
    let samples = tap.samples()
    let blocks = tap.blocks()
    let spacing = Int(Double(Pulse.spacing) * deviceRate / 44_100 * 0.8)
    var hits: [Hit] = []
    for c in Pulse.detect(samples, threshold: amplitude * 0.3, minSpacing: spacing) {
        guard let audible = tap.audibleTime(ofSample: c, blocks: blocks), let e = expect(audible) else { continue }
        let err = audible - e.audible
        if abs(err) < 0.02 { hits.append(Hit(center: e.center, audible: audible, error: err)) }
    }
    return hits
}

func printDeviceHeader(_ d: OutputDevice) {
    let lat = d.queryLatency()
    Probe.note(String(format: "%@ [%@] %.0f Hz, %d ch, latency dev %u + stream %u frames, safety %u, buffer %u",
                      d.name, d.transport.displayName, d.nominalSampleRate, d.outputChannels,
                      lat?.deviceFrames ?? 0, lat?.streamFrames ?? 0, lat?.safetyOffsetFrames ?? 0, lat?.bufferFrames ?? 0))
}

/// LG-style display endpoints drop out for ~0.6 s every ~26 s while the display sleeps. A sink
/// failing (or restarting) on such a device is an environment condition: report, don't score.
func dropoutNote(_ sink: LocalOutputSink, failed: Bool, statistics: String) -> String? {
    let t = sink.device.transport
    guard t == .displayPort || t == .hdmi else { return nil }
    if failed { return "\(sink.device.name) dropped its audio endpoint during the run (\(statistics)) — environment condition, run not scored" }
    return nil
}

func sinkFailed(_ sink: LocalOutputSink) -> Bool { if case .failed = sink.state { return true }; return false }

// MARK: - --list

func runList() {
    Probe.section("Output devices")
    let devices = OutputDeviceCatalog().devices()
    print("        name                           transport    code  rate    ch  default  dev+stream lat  safety  buffer  present ms  io lead ms  requiredDelay")
    for d in devices {
        let lat = d.queryLatency()
        let sink = LocalOutputSink(device: d)
        print(String(format: "        %-30@ %-12@ %@  %6.0f  %2d  %@     %4u + %-5u     %5u   %5u   %8.2f    %8.2f    %6.1f ms",
                     d.name as NSString, d.transport.displayName as NSString, d.rawTransportCode as NSString, d.nominalSampleRate,
                     d.outputChannels, d.isDefaultOutput ? "yes" : " no", lat?.deviceFrames ?? 0, lat?.streamFrames ?? 0,
                     lat?.safetyOffsetFrames ?? 0, lat?.bufferFrames ?? 0, (lat?.presentationSeconds ?? 0) * 1000,
                     (lat?.ioLeadSeconds ?? 0) * 1000, sink.requiredDelay * 1000))
    }
    // Whatever devices this Mac has: each one with a definite transport code lands in its class,
    // and well-known software devices — whose HAL plug-ins often leave the transport unset —
    // come out as virtual.
    let byCode: [String: OutputDevice.Transport] = [
        "bltn": .builtIn, "usb ": .usb, "blue": .bluetooth, "blea": .bluetooth, "hdmi": .hdmi, "dprt": .displayPort,
        "airp": .airplay, "virt": .virtual, "grup": .aggregate, "fgrp": .aggregate,
    ]
    let knownVirtual: Set<String> = ["Loopback Audio", "Background Music", "Background Music (UI Sounds)",
                                     "BlackHole 2ch", "BlackHole 16ch", "BlackHole 64ch", "Soundflower (2ch)", "Soundflower (64ch)"]
    for d in devices {
        if let expected = byCode[d.rawTransportCode] ?? (knownVirtual.contains(d.name) ? .virtual : nil) {
            Probe.check(d.transport == expected, "\(d.name) classified as \(expected.displayName) (got \(d.transport.displayName))")
        }
    }
    for d in devices where d.transport == .bluetooth {
        Probe.note("Bluetooth device present: \(d.name) — latency as reported above")
    }
    Probe.check(!devices.contains { $0.uid.lowercased().contains("synccast") }, "no SyncCast private aggregate devices listed")
    Probe.check(devices.filter(\.isDefaultOutput).count <= 1, "at most one default output")
}

// MARK: - Sender-mode sink test

/// Sender mode on a real device: synthetic capture → timeline → LocalOutputSink, with delay and
/// offset increases (must pause, never replay), a sub-ms offset change (slewed), a bridged
/// capture stall (no re-lock, nothing lost), a delay decrease (skips) and a true discontinuity
/// (backward timestamp jump → epoch re-lock).
func runSinkTest(_ device: OutputDevice, audible: Bool) {
    Probe.section("Sink (sender mode) on \(device.name)" + (audible ? " — −40 dBFS pulses" : " — silent output (volume 0), timing from the pre-gain tap"))
    printDeviceHeader(device)
    let timeline = AudioTimeline()
    let sink = LocalOutputSink(device: device)
    let base = max(0.080, sink.requiredDelay)
    let context = PlaybackContext(timeline: timeline, presentationDelay: base)
    let amplitude: Float = 0.01      // −40 dBFS
    let capture = SyntheticCapture(timeline: timeline, ppm: 35, amplitude: amplitude)
    let tap = OutputTap(seconds: 21, sampleRate: device.nominalSampleRate)
    let trace = RenderTrace()
    sink.outputTap = tap
    sink.trace = trace
    sink.volume = audible ? 1 : 0

    capture.start()
    usleep(150_000)
    let started = HostClock.now()
    do { try blocking { try await sink.start(context: context) } } catch {
        Probe.check(false, "start on \(device.name): \(error)")
        capture.stop()
        return
    }
    Probe.check(sink.state == .playing, "state .playing after start")

    // Schedule (s after start) → (delay, offset) in force after each event.
    let tDelayUp = 3.0, tOffsetUp = 5.5, tSmall = 8.0, tStall = 11.0, tDelayDown = 13.0, tJump = 15.0, tEnd = 17.5
    let schedule: [(Double, Double, Double)] = [
        (0, base, 0), (tDelayUp, base + 0.150, 0), (tOffsetUp, base + 0.150, 0.020), (tSmall, base + 0.150, 0.0203),
        (tDelayDown, base + 0.080, 0.0203),
    ]
    var stats: [String] = []
    var statusAtLock: String? = nil
    while HostClock.now() < started + 1.0 {
        // The first statistics lines must not present reset values as a measurement.
        let s = sink.statistics
        if statusAtLock == nil, sink.lockStatus?.isLocked == true { statusAtLock = s }
        if s.contains("±0 µs (peak 0 µs)") || (s.contains("rate +0.0 ppm") && sink.lockStatus?.isLocked != true) { statusAtLock = "BAD: \(s)" }
        usleep(5_000)
    }
    sleepUntil(started + 2.0); stats.append(sink.statistics)
    sleepUntil(started + tDelayUp); context.presentationDelay = base + 0.150
    sleepUntil(started + tDelayUp + 0.08); let midHold = sink.statistics
    sleepUntil(started + tOffsetUp); sink.syncOffset = 0.020
    sleepUntil(started + tSmall); sink.syncOffset = 0.0203
    sleepUntil(started + tStall - 0.2); stats.append(sink.statistics)
    sleepUntil(started + tStall); capture.requestStall(seconds: 0.12)
    sleepUntil(started + tDelayDown); context.presentationDelay = base + 0.080
    // −100 ms: beyond the timeline's 60 ms threshold, so it re-anchors (new epoch). Smaller steps
    // are absorbed by the timeline's DLL as a slew, not a discontinuity.
    sleepUntil(started + tJump); capture.requestTimestampJump(seconds: -0.10)
    sleepUntil(started + tEnd)
    stats.append(sink.statistics)
    let cpu = sink.ioThreadLoad ?? 0
    let ioLead = sink.measuredIOLeadFrames ?? 0
    let lat = sink.latency
    let ioLeadExpected = Double((lat?.bufferFrames ?? 0) + (lat?.safetyOffsetFrames ?? 0))
    let st = sink.lockStatus
    let failed = sinkFailed(sink)
    try? blocking { await sink.stop() }
    capture.stop()
    Probe.check(sink.state == .idle, "state .idle after stop")
    for s in stats { Probe.note("statistics: \(s)") }
    Probe.note("statistics 80 ms into the hold after delay +150 ms: \(midHold)")
    if let note = dropoutNote(sink, failed: failed, statistics: stats.last ?? "") { Probe.note(note); return }

    let truth = capture.truth
    let entries = trace.snapshot()
    let renderLead = lat?.totalSeconds ?? 0.02
    func params(atRender rel: Double) -> (Double, Double) {
        var d = schedule[0].1, o = schedule[0].2
        for (t, dd, oo) in schedule where t <= rel { d = dd; o = oo }
        return (d, o)
    }
    let events = [tDelayUp, tOffsetUp, tSmall, tStall, tDelayDown, tJump]
    func nearEvent(_ rel: Double) -> Bool {
        events.contains { e in rel > e - 0.05 && rel < e + (e == tSmall ? 3.0 : 0.8) }
    }
    let hits = detectHits(tap: tap, amplitude: amplitude, deviceRate: device.nominalSampleRate) { a in
        let (d, o) = params(atRender: a - started - renderLead)
        guard let p = truth.pulse(near: a - d - o) else { return nil }
        return (p.center, p.time + d + o)
    }

    // Lock acquisition: first rendered audio → |error| < 50 µs held for 1 s.
    let firstAudio = entries.first { $0.mode != DriftLockedRenderer.Mode.silent.rawValue }?.outputHostTime
    var streak: Double? = nil
    for e in entries {
        if e.mode == DriftLockedRenderer.Mode.locked.rawValue && abs(e.errorSeconds) < 50e-6 {
            if streak == nil { streak = e.outputHostTime }
            if e.outputHostTime - streak! >= 1 { break }
        } else { streak = nil }
    }
    let acquisition = (streak != nil && firstAudio != nil) ? streak! - firstAudio! : .nan

    let steady = entries.filter { e in
        let rel = e.outputHostTime - started
        return rel > 1 && e.mode == DriftLockedRenderer.Mode.locked.rawValue && !nearEvent(rel)
    }
    let es = Stats(steady.map(\.errorSeconds))
    let good = hits.filter { h in let rel = h.audible - started - renderLead; return rel > 1 && !nearEvent(rel) }
    let ps = Stats(good.map(\.error))
    let ppm = Stats(steady.filter { $0.outputHostTime - started > tJump + 1 || $0.outputHostTime - started < tDelayUp }.map(\.ratePPM)).mean
    Probe.note(String(format: "steady phases: lock error mean %+.2f µs, rms %.2f µs, max %.2f µs; markers rms %.2f µs, max %.2f µs (n=%d); rate %+.1f ppm (source +35 ppm)",
                      es.mean * 1e6, es.rms * 1e6, es.maxAbs * 1e6, ps.rms * 1e6, ps.maxAbs * 1e6, ps.count, ppm))

    // Programme continuity at each re-positioning event.
    for (t, label) in [(tDelayUp, "delay +150 ms"), (tOffsetUp, "syncOffset +20 ms"), (tDelayDown, "delay −70 ms")] {
        let tEv = started + t + renderLead
        guard let before = hits.last(where: { $0.audible < tEv - 0.01 }), let after = hits.first(where: { $0.audible > tEv }) else {
            Probe.check(false, "\(label): markers around the event"); continue
        }
        let step = Int((after.center - before.center) / Pulse.spacing)
        let desc = step == 1 ? "continuous" : (step > 1 ? "skips \(step - 1) marker(s)" : "REPLAYS \(1 - step) marker(s)")
        let gap = after.audible - before.audible
        if t == tDelayDown {
            Probe.check(step >= 1, String(format: "%@: programme %@ (forward skip allowed), %.0f ms between markers", label, desc, gap * 1000))
        } else {
            Probe.check(step >= 1 && step <= 2, String(format: "%@: programme %@ — pauses instead of replaying (%.0f ms between markers)", label, desc, gap * 1000))
        }
    }
    let (rc, rs) = replays(hits, rate: 44_100, epochBreaks: [started + tJump + renderLead])
    Probe.check(rc == 0, String(format: "no marker heard twice within an epoch (%d replays, %.2f s)", rc, rs))
    if let st {
        Probe.check(st.holds == 2 && abs(st.heldSeconds - 0.170) < 0.015,
                    String(format: "backward re-locks held silent: %d (%.3f s of programme not replayed; expected 2, 0.170 s)", st.holds, st.heldSeconds))
    }

    // Bridged stall: audio captured just before it still plays on time; audio after it too.
    let (d0, o0) = params(atRender: tStall)
    let segAfterStall = truth.segments.first { $0.time > started + tStall }
    let stallTime = started + tStall
    let pre = hits.filter { h in
        guard let wt = truth.time(ofFrame: h.center, at: h.audible - d0 - o0) else { return false }
        return wt > stallTime - d0 - o0 + 0.05 && wt < stallTime - 0.02 && h.audible < stallTime + 0.5
    }
    let preExpected = Int(((d0 + o0 - 0.07) * 10).rounded(.down))
    Probe.check(pre.count >= preExpected - 1 && Stats(pre.map(\.error)).maxAbs < 100e-6,
                String(format: "bridged 120 ms stall: %d/%d markers captured just before it still played on time (max %.1f µs); timeline index %@",
                       pre.count, preExpected, Stats(pre.map(\.error)).maxAbs * 1e6,
                       (segAfterStall != nil ? "skipped ahead (bridged)" : "did not jump?") as NSString))
    let post = hits.filter { $0.audible > stallTime + 0.12 + d0 + o0 + 0.05 && $0.audible < started + tDelayDown }
    Probe.check(post.count >= 5 && Stats(post.map(\.error)).maxAbs < 100e-6,
                String(format: "bridged stall: markers after it on time (n=%d, max %.1f µs), no re-lock for it", post.count, Stats(post.map(\.error)).maxAbs * 1e6))
    let afterJump = hits.filter { $0.audible > started + tJump + 0.8 }
    Probe.check(afterJump.count >= 10 && Stats(afterJump.map(\.error)).maxAbs < 100e-6,
                String(format: "true discontinuity (timestamps −100 ms): epoch re-lock, markers after it on time (n=%d, max %.1f µs)",
                       afterJump.count, Stats(afterJump.map(\.error)).maxAbs * 1e6))

    Probe.note(String(format: "IOProc outputTime − now = %.1f frames (buffer + safety offset = %.0f) → output timestamp = hardware consumption time", ioLead, ioLeadExpected))
    Probe.note(String(format: "IO thread load for this sink: %.3f %% of one core", cpu * 100))
    Probe.check(statusAtLock.map { !$0.hasPrefix("BAD") } ?? true, "statistics show 'locking…' until measured (first locked line: \(statusAtLock ?? "-"))")
    Probe.check(acquisition.isFinite && acquisition < 1.0, String(format: "locks within 1 s of first audio (%.0f ms)", acquisition * 1000))
    Probe.check(es.count > 100 && es.maxAbs < 100e-6, String(format: "steady-state lock error rms %.1f µs, max %.1f µs (< 100 µs)", es.rms * 1e6, es.maxAbs * 1e6))
    Probe.check(ps.count > 50 && ps.maxAbs < 100e-6, String(format: "delivered marker timing vs true capture schedule: rms %.1f µs, max %.1f µs over %d markers", ps.rms * 1e6, ps.maxAbs * 1e6, ps.count))
    Probe.check(st?.relocks == 4, "re-locks == 4 (delay ↑, offset ↑, delay ↓, epoch; 0.3 ms change slewed, bridged stall none) — got \(st?.relocks ?? -1)")
    Probe.check(st?.underruns == 0, "no underruns (\(st?.underruns ?? -1))")
    Probe.check(abs(ioLead - ioLeadExpected) < max(48, ioLeadExpected * 0.15), "IOProc lead matches buffer + safety offset (latency model evidence)")
}

// MARK: - Receiver mode

func runReceiverTest(_ device: OutputDevice, audible: Bool) {
    Probe.section("Sink (receiver mode: write(at:) + retransmits + setMapping, delay 0, FLUSH) on \(device.name)" + (audible ? " — −40 dBFS" : " — silent"))
    printDeviceHeader(device)
    let timeline = AudioTimeline()
    let context = PlaybackContext(timeline: timeline, presentationDelay: 0)
    let amplitude: Float = 0.01
    let rx = SyntheticReceiver(timeline: timeline, ppm: 50, amplitude: amplitude, retransmitEvery: 23)
    let sink = LocalOutputSink(device: device)
    let tap = OutputTap(seconds: 14, sampleRate: device.nominalSampleRate)
    let trace = RenderTrace()
    sink.outputTap = tap
    sink.trace = trace
    sink.volume = audible ? 1 : 0
    rx.start()
    let started = HostClock.now()
    do { try blocking { try await sink.start(context: context) } } catch {
        Probe.check(false, "start: \(error)"); rx.stop(); return
    }
    sleepUntil(started + 7)
    rx.requestFlush()
    let flushHeard = rx.h0 + (HostClock.now() + 1.0 - rx.h0)   // packets are written ≈1 s ahead
    sleepUntil(started + 12)
    let stat = sink.statistics
    let st = sink.lockStatus
    let failed = sinkFailed(sink)
    try? blocking { await sink.stop() }
    rx.stop()
    Probe.note("statistics: \(stat); retransmitted packets: \(rx.retransmitted)")
    if let note = dropoutNote(sink, failed: failed, statistics: stat) { Probe.note(note); return }
    let truth = rx.truth
    let entries = trace.snapshot().filter { e in
        e.mode == DriftLockedRenderer.Mode.locked.rawValue && e.outputHostTime > rx.h0 + 3 && abs(e.outputHostTime - flushHeard) > 2.5
    }
    let es = Stats(entries.map { $0.errorSeconds })
    let hits = detectHits(tap: tap, amplitude: amplitude, deviceRate: device.nominalSampleRate) { a in
        guard let p = truth.pulse(near: a) else { return nil }
        return (p.center, p.time)
    }
    let late = hits.filter { $0.audible > rx.h0 + 3 }
    let ps = Stats(late.map { $0.error })
    let afterFlush = hits.filter { $0.audible > flushHeard + 0.3 }
    let (rc, _) = replays(hits, rate: 44_100, epochBreaks: [flushHeard])
    let modes = Set(trace.snapshot().map(\.mode))
    Probe.note(String(format: "rate %+.1f ppm (sender clock +50 ppm vs nominal mapping; device crystal adds its own)", st?.ratePPM ?? 0))
    Probe.check(es.count > 100 && es.maxAbs < 150e-6, String(format: "lock error vs 1 Hz staircase mapping: rms %.1f µs, max %.1f µs", es.rms * 1e6, es.maxAbs * 1e6))
    Probe.check(ps.count > 60 && ps.maxAbs < 100e-6, String(format: "markers heard at their 'must be heard at' time: mean %+.1f µs, rms %.1f µs, max %.1f µs (n=%d, incl. retransmitted packets)",
                                                          ps.mean * 1e6, ps.rms * 1e6, ps.maxAbs * 1e6, ps.count))
    Probe.check(afterFlush.count >= 25 && Stats(afterFlush.map(\.error)).maxAbs < 100e-6,
                String(format: "after FLUSH (new epoch, frame indexes 1 000 000 lower): plays on, markers on time (n=%d) — mark reset, no hold", afterFlush.count))
    Probe.check(st?.relocks == 1 && st?.holds == 0 && st?.underruns == 0 && !modes.contains(DriftLockedRenderer.Mode.holding.rawValue),
                "receiver mode: 1 re-lock (FLUSH), 0 holds, 0 underruns — late packets and mapping refinements never trip the replay guard (relocks \(st?.relocks ?? -1), holds \(st?.holds ?? -1), underruns \(st?.underruns ?? -1))")
    Probe.check(rc == 0, "no marker replayed")
}

// MARK: - Two sinks at once

func runDualTest(_ a: OutputDevice, _ b: OutputDevice, audibleA: Bool, audibleB: Bool) {
    Probe.section("Two sinks at once: \(a.name) + \(b.name)")
    printDeviceHeader(a); printDeviceHeader(b)
    let timeline = AudioTimeline()
    let sa = LocalOutputSink(device: a), sb = LocalOutputSink(device: b)
    let delay = max(0.080, sa.requiredDelay, sb.requiredDelay)
    let context = PlaybackContext(timeline: timeline, presentationDelay: delay)
    let amplitude: Float = 0.01
    let capture = SyntheticCapture(timeline: timeline, ppm: -18, amplitude: amplitude)
    let ta = OutputTap(seconds: 12, sampleRate: a.nominalSampleRate), tb = OutputTap(seconds: 12, sampleRate: b.nominalSampleRate)
    sa.outputTap = ta; sb.outputTap = tb
    sa.volume = audibleA ? 1 : 0; sb.volume = audibleB ? 1 : 0
    capture.start()
    usleep(150_000)
    let started = HostClock.now()
    do {
        try blocking { try await sa.start(context: context) }
        try blocking { try await sb.start(context: context) }
    } catch {
        Probe.check(false, "start: \(error)"); capture.stop(); return
    }
    sleepUntil(started + 9)
    let statA = sa.statistics, statB = sb.statistics
    let cpuA = sa.ioThreadLoad ?? 0, cpuB = sb.ioThreadLoad ?? 0
    let failA = sinkFailed(sa), failB = sinkFailed(sb)
    try? blocking { await sa.stop() }
    try? blocking { await sb.stop() }
    capture.stop()
    Probe.note("\(a.name): \(statA)")
    Probe.note("\(b.name): \(statB)")
    Probe.note(String(format: "IO load: %.3f %% / %.3f %% of one core", cpuA * 100, cpuB * 100))
    for (s, f, st) in [(sa, failA, statA), (sb, failB, statB)] { if let n = dropoutNote(s, failed: f, statistics: st) { Probe.note(n); return } }
    let truth = capture.truth
    func hits(_ tap: OutputTap, _ d: OutputDevice) -> [Int64: Double] {
        var out: [Int64: Double] = [:]
        for h in detectHits(tap: tap, amplitude: amplitude, deviceRate: d.nominalSampleRate, expect: { a in
            guard let p = truth.pulse(near: a - delay) else { return nil }
            return (p.center, p.time + delay)
        }) where h.audible > started + 2 { out[h.center] = h.audible }
        return out
    }
    let ha = hits(ta, a), hb = hits(tb, b)
    let common = Set(ha.keys).intersection(hb.keys).sorted()
    let expected: (Int64) -> Double = { f in (truth.time(ofFrame: f, at: ha[f]! - delay) ?? 0) + delay }
    let ds = Stats(common.map { ha[$0]! - hb[$0]! })
    let ea = Stats(common.map { ha[$0]! - expected($0) })
    let eb = Stats(common.map { hb[$0]! - expected($0) })
    Probe.note(String(format: "%@ vs schedule: mean %+.1f µs, rms %.1f µs;  %@ vs schedule: mean %+.1f µs, rms %.1f µs",
                      a.name, ea.mean * 1e6, ea.rms * 1e6, b.name, eb.mean * 1e6, eb.rms * 1e6))
    Probe.check(common.count > 40 && ds.maxAbs < 100e-6,
                String(format: "relative alignment (%@ − %@): mean %+.1f µs, std %.1f µs, max |Δ| %.1f µs over %d markers (given each device's reported latency)",
                       a.name, b.name, ds.mean * 1e6, ds.std * 1e6, ds.maxAbs * 1e6, common.count))
}

// MARK: - Failure path

func runFailureTests() {
    Probe.section("Failure handling")
    let bogus = OutputDevice(uid: "no-such-device-uid", deviceID: 999_999, name: "Nonexistent", transport: .other,
                             isDefaultOutput: false, nominalSampleRate: 48_000, outputChannels: 2)
    let sink = LocalOutputSink(device: bogus)
    let states = Box<[SinkState]>([])
    sink.onStateChange = { s in states.value.append(s) }
    let ctx = PlaybackContext(timeline: AudioTimeline(), presentationDelay: 0.1)
    var threw = false
    do { try blocking { try await sink.start(context: ctx) } } catch { threw = true }
    if case .failed = sink.state { Probe.check(threw, "start on a missing device throws and reports .failed (\(sink.statistics))") }
    else { Probe.check(false, "missing device should fail, state \(sink.state)") }
    try? blocking { await sink.stop() }
    try? blocking { await sink.stop() }
    Probe.check(sink.state == .idle, "stop() is safe in any state (twice after a failure)")
    Probe.check(LocalOutputSink(deviceUID: "no-such-device-uid") == nil, "init?(deviceUID:) returns nil for unknown UID")
}

// MARK: - Device disappearance (private aggregate) and nominal-rate changes

private func createPrivateAggregate(subUID: String) -> (id: AudioObjectID, uid: String)? {
    let uid = "app.synccast.output-probe.agg.\(getpid())"
    let desc: [String: Any] = [
        kAudioAggregateDeviceUIDKey: uid,
        kAudioAggregateDeviceNameKey: "SyncCast output-probe aggregate",
        kAudioAggregateDeviceIsPrivateKey: 1,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: subUID]],
        kAudioAggregateDeviceMainSubDeviceKey: subUID,
    ]
    var id = AudioObjectID(0)
    let status = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id)
    guard status == noErr, id != 0 else { return nil }
    return (id, uid)
}

private func waitFor(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let end = HostClock.now() + seconds
    while HostClock.now() < end {
        if condition() { return true }
        usleep(20_000)
    }
    return condition()
}

/// A private aggregate wrapping a real device is created, played (silently) and destroyed while
/// playing: the sink must go to .failed and release cleanly. Touches no real device setting.
func runDisappearTest(_ sub: OutputDevice) {
    Probe.section("Device disappears while playing (private aggregate around \(sub.name), silent)")
    guard let agg = createPrivateAggregate(subUID: sub.uid) else {
        Probe.check(false, "could not create a private aggregate device"); return
    }
    var destroyed = false
    defer { if !destroyed { AudioHardwareDestroyAggregateDevice(agg.id) } }
    _ = waitFor(1.0) { OutputDevice.lookup(uid: agg.uid) != nil }
    Probe.check(!OutputDeviceCatalog().devices().contains { $0.uid == agg.uid }, "catalog hides SyncCast's private aggregate devices")
    let device = OutputDevice(uid: agg.uid, deviceID: agg.id, name: "probe aggregate", transport: .aggregate,
                              isDefaultOutput: false, nominalSampleRate: sub.nominalSampleRate, outputChannels: 2)
    let sink = LocalOutputSink(device: device)
    sink.volume = 0
    let states = Box<[String]>([])
    sink.onStateChange = { s in states.value.append("\(s)") }
    let timeline = AudioTimeline()
    let capture = SyntheticCapture(timeline: timeline, ppm: 0, amplitude: 0.01)
    capture.start()
    let ctx = PlaybackContext(timeline: timeline, presentationDelay: 0.1)
    do { try blocking { try await sink.start(context: ctx) } } catch {
        Probe.check(false, "start on aggregate: \(error)"); capture.stop(); return
    }
    let running = waitFor(2.0) { (sink.lockStatus?.callbacks ?? 0) > 50 && sink.lockStatus?.isLocked == true }
    Probe.check(running, "sink runs and locks on the aggregate (\(sink.statistics))")
    AudioHardwareDestroyAggregateDevice(agg.id)
    destroyed = true
    let t0 = HostClock.now()
    let failed = waitFor(5.0) { if case .failed = sink.state { return true }; return false }
    Probe.check(failed, String(format: "sink reports .failed after the device vanished (%.0f ms): %@", (HostClock.now() - t0) * 1000, sink.statistics))
    try? blocking { await sink.stop() }
    capture.stop()
    Probe.check(sink.state == .idle, "stop() after failure → .idle; transitions: \(states.value.joined(separator: " → "))")
}

/// Opt-in: switches DEV's nominal sample rate to 44.1 kHz and back while a sink plays silently.
/// Restores the original rate even on failure.
func runRateChangeTest(_ device: OutputDevice) {
    Probe.section("Nominal sample-rate change while playing on \(device.name) (silent; restored afterwards)")
    let original = device.nominalSampleRate
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(device.deviceID, &addr, 0, nil, &size)
    var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
    AudioObjectGetPropertyData(device.deviceID, &addr, 0, nil, &size, &ranges)
    let candidates: [Double] = [44_100, 96_000, 88_200, 32_000].filter { r in r != original && ranges.contains { $0.mMinimum <= r && r <= $0.mMaximum } }
    guard let other = candidates.first else { Probe.note("device offers no other nominal rate; skipped"); return }

    func setRate(_ r: Double) -> OSStatus {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = Float64(r)
        return AudioObjectSetPropertyData(device.deviceID, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &v)
    }
    defer { _ = setRate(original) }

    let timeline = AudioTimeline()
    let capture = SyntheticCapture(timeline: timeline, ppm: 20, amplitude: 0.01)
    capture.start()
    let sink = LocalOutputSink(device: device)
    sink.volume = 0
    let ctx = PlaybackContext(timeline: timeline, presentationDelay: 0.1)
    do { try blocking { try await sink.start(context: ctx) } } catch {
        Probe.check(false, "start: \(error)"); capture.stop(); return
    }
    _ = waitFor(2.0) { sink.lockStatus?.isLocked == true }
    Probe.note("before: \(sink.statistics)")
    let st1 = setRate(other)
    let switched = waitFor(4.0) { sink.deviceSampleRate == other && sink.lockStatus?.isLocked == true && (sink.lockStatus?.callbacks ?? 0) > 50 }
    Probe.check(st1 == noErr && switched && sink.state == .playing,
                String(format: "follows %.0f → %.0f Hz: %@", original, other, sink.statistics))
    let st2 = setRate(original)
    let back = waitFor(4.0) { sink.deviceSampleRate == original && sink.lockStatus?.isLocked == true && (sink.lockStatus?.callbacks ?? 0) > 50 }
    Probe.check(st2 == noErr && back && sink.state == .playing,
                String(format: "follows %.0f → %.0f Hz: %@", other, original, sink.statistics))
    try? blocking { await sink.stop() }
    capture.stop()
    let now = OutputDevice.lookup(uid: device.uid)?.nominalSampleRate ?? 0
    Probe.check(now == original, String(format: "device rate restored to %.0f Hz", now))
}

// MARK: - Channel layouts

/// Pure test of the buffer-list writer for the layouts devices present: interleaved stereo,
/// interleaved multichannel with a preferred pair, non-interleaved, mixed streams, mono.
func runChannelMapperTests() {
    Probe.section("Output channel mapping (buffer layouts)")
    let n = 64
    let left = UnsafeMutablePointer<Float>.allocate(capacity: n), right = UnsafeMutablePointer<Float>.allocate(capacity: n)
    defer { left.deallocate(); right.deallocate() }
    struct Case { var name: String; var buffers: [Int]; var l: Int; var r: Int; var mono: Bool }
    let cases = [
        Case(name: "1 buffer × 2 ch (interleaved stereo)", buffers: [2], l: 0, r: 1, mono: false),
        Case(name: "1 buffer × 8 ch, preferred pair 3/4", buffers: [8], l: 2, r: 3, mono: false),
        Case(name: "2 buffers × 1 ch (non-interleaved)", buffers: [1, 1], l: 0, r: 1, mono: false),
        Case(name: "streams [1, 2, 1] ch, pair 2/3 spans stream 2", buffers: [1, 2, 1], l: 1, r: 2, mono: false),
        Case(name: "4 buffers × 1 ch, pair 1/2", buffers: [1, 1, 1, 1], l: 0, r: 1, mono: false),
        Case(name: "mono device (1 ch) gets (L+R)/2", buffers: [1], l: 0, r: 0, mono: true),
    ]
    for c in cases {
        for i in 0..<n { left[i] = Float(i + 1); right[i] = -Float(i + 1) * 0.5 }
        let abl = AudioBufferList.allocate(maximumBuffers: c.buffers.count)
        var storage: [UnsafeMutablePointer<Float>] = []
        for (b, ch) in c.buffers.enumerated() {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n * ch)
            p.initialize(repeating: 0, count: n * ch)
            storage.append(p)
            abl[b] = AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(n * ch * 4), mData: UnsafeMutableRawPointer(p))
        }
        OutputChannelMapper.write(left: left, right: right, frames: n, into: abl, frameOffset: 0,
                                  leftChannel: c.l, rightChannel: c.r, mono: c.mono, gainStart: 0.5, gainEnd: 0.5)
        var ok = true
        var global = 0
        for (b, ch) in c.buffers.enumerated() {
            for k in 0..<ch {
                for i in 0..<n {
                    let v = storage[b][i * ch + k]
                    let L = Float(i + 1), R = -Float(i + 1) * 0.5
                    let expect: Float = c.mono ? (global == 0 ? 0.5 * (L + R) * 0.5 : 0)
                        : (global == c.l ? L * 0.5 : (global == c.r ? R * 0.5 : 0))
                    if abs(v - expect) > 1e-6 { ok = false }
                }
                global += 1
            }
        }
        Probe.check(ok, c.name)
        storage.forEach { $0.deallocate() }
        free(abl.unsafeMutablePointer)
    }
    // Gain ramp across a block: 0 → 1.
    let abl = AudioBufferList.allocate(maximumBuffers: 1)
    let p = UnsafeMutablePointer<Float>.allocate(capacity: n * 2); p.initialize(repeating: 0, count: n * 2)
    abl[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(n * 8), mData: UnsafeMutableRawPointer(p))
    for i in 0..<n { left[i] = 1; right[i] = 1 }
    OutputChannelMapper.write(left: left, right: right, frames: n, into: abl, frameOffset: 0, leftChannel: 0, rightChannel: 1,
                              mono: false, gainStart: 0, gainEnd: 1)
    let monotonic = (1..<n).allSatisfy { p[2 * $0] > p[2 * ($0 - 1)] } && p[0] == 0 && abs(p[2 * (n - 1)] - Float(n - 1) / Float(n)) < 1e-6
    Probe.check(monotonic, "gain ramps linearly across the block (0 → \(p[2 * (n - 1)]))")
    p.deallocate(); free(abl.unsafeMutablePointer)
}

/// A private two-device aggregate presents two output streams (4 channels): the sink must
/// address channels 1/2 across the multi-buffer list and lock as usual.
func runAggregateLayoutTest(_ a: OutputDevice, _ b: OutputDevice) {
    Probe.section("Multi-stream device: private aggregate \(a.name) + \(b.name) (silent)")
    let uid = "app.synccast.output-probe.multi.\(getpid())"
    let desc: [String: Any] = [
        kAudioAggregateDeviceUIDKey: uid,
        kAudioAggregateDeviceNameKey: "SyncCast output-probe multi",
        kAudioAggregateDeviceIsPrivateKey: 1,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: a.uid],
                                                [kAudioSubDeviceUIDKey: b.uid, kAudioSubDeviceDriftCompensationKey: 1]],
        kAudioAggregateDeviceMainSubDeviceKey: a.uid,
    ]
    var id = AudioObjectID(0)
    guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id) == noErr, id != 0 else {
        Probe.check(false, "could not create aggregate"); return
    }
    defer { AudioHardwareDestroyAggregateDevice(id) }
    usleep(200_000)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size)
    let streams = Int(size) / MemoryLayout<AudioStreamID>.size
    let device = OutputDevice(uid: uid, deviceID: id, name: "probe multi", transport: .aggregate, isDefaultOutput: false,
                              nominalSampleRate: a.nominalSampleRate, outputChannels: a.outputChannels + b.outputChannels)
    let timeline = AudioTimeline()
    let capture = SyntheticCapture(timeline: timeline, ppm: 10, amplitude: 0.01)
    capture.start()
    let sink = LocalOutputSink(device: device)
    sink.volume = 0
    do { try blocking { try await sink.start(context: PlaybackContext(timeline: timeline, presentationDelay: 0.1)) } } catch {
        Probe.check(false, "start: \(error)"); capture.stop(); return
    }
    var locked = false
    let end = HostClock.now() + 3
    while HostClock.now() < end { if sink.lockStatus?.isLocked == true && (sink.lockStatus?.callbacks ?? 0) > 100 { locked = true; break }; usleep(50_000) }
    let stat = sink.statistics
    try? blocking { await sink.stop() }
    capture.stop()
    Probe.check(locked, "\(streams) output streams, \(device.outputChannels) channels: plays and locks — \(stat)")
}

// MARK: - Catalog monitoring

/// Device-list notifications reach `onChange` on the main queue (a private aggregate is created
/// and destroyed; the main run loop is spun meanwhile).
func runCatalogMonitorTest(_ sub: OutputDevice) {
    Probe.section("OutputDeviceCatalog monitoring")
    let catalog = OutputDeviceCatalog()
    let calls = Box(0)
    let onMain = Box(true)
    catalog.onChange = { calls.value += 1; if !Thread.isMainThread { onMain.value = false } }
    catalog.startMonitoring()
    func spin(_ s: Double, until: () -> Bool) {
        let end = Date().addingTimeInterval(s)
        while Date() < end && !until() { _ = CFRunLoopRunInMode(.defaultMode, 0.05, false) }
    }
    let uid = "app.synccast.output-probe.monitor.\(getpid())"
    let desc: [String: Any] = [kAudioAggregateDeviceUIDKey: uid, kAudioAggregateDeviceNameKey: "probe monitor",
                               kAudioAggregateDeviceIsPrivateKey: 1,
                               kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: sub.uid]]]
    var id = AudioObjectID(0)
    let created = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id) == noErr
    spin(2) { calls.value >= 1 }
    let afterCreate = calls.value
    if created { AudioHardwareDestroyAggregateDevice(id) }
    spin(2) { calls.value > afterCreate }
    catalog.stopMonitoring()
    Probe.check(created && afterCreate >= 1 && calls.value > afterCreate && onMain.value,
                "onChange fired on the main queue for device-list changes (\(calls.value) calls)")
}
