import Foundation
import SyncCastCore

// Headless checks for SyncCastCore. Exit code 0 = all passed.

var failures = 0
func check(_ condition: @autoclosure () -> Bool, _ what: String, file: StaticString = #file, line: UInt = #line) {
    if condition() {
        print("  ok    \(what)")
    } else {
        failures += 1
        print("  FAIL  \(what)  (\(file):\(line))")
    }
}

func ramp(start: Int64, count: Int) -> [Float] {
    // Left channel = frame index, right channel = -frame index: makes misplaced frames obvious.
    var out = [Float](repeating: 0, count: count * 2)
    for i in 0..<count {
        out[i * 2] = Float(start + Int64(i))
        out[i * 2 + 1] = -Float(start + Int64(i))
    }
    return out
}

print("AudioTimeline: append / read")
do {
    let tl = AudioTimeline(sampleRate: 44_100, minimumCapacitySeconds: 1)
    check(tl.capacityFrames == 65_536, "capacity rounds up to a power of two")
    check(!tl.mapping.isValid, "mapping starts invalid")

    var t = 100.0
    var frame: Int64 = 0
    let chunk = 441
    for _ in 0..<300 { // 3 s: wraps the 1.49 s ring twice
        let data = ramp(start: frame, count: chunk)
        let assigned = data.withUnsafeBufferPointer { tl.append($0.baseAddress!, frameCount: chunk, hostTime: t) }
        if assigned != frame { failures += 1; print("  FAIL  append returned \(assigned), expected \(frame)") }
        frame += Int64(chunk)
        t += Double(chunk) / 44_100
    }
    check(tl.head == frame, "head advances by appended frames")

    var out = [Float](repeating: 9, count: 2000 * 2)
    let start = frame - 1500
    let valid = out.withUnsafeMutableBufferPointer { tl.read(from: start, into: $0.baseAddress!, frameCount: 2000) }
    check(valid == 1500, "read reports only frames below head as valid")
    check(out[0] == Float(start) && out[1] == -Float(start), "first frame intact across ring wrap")
    check(out[1499 * 2] == Float(frame - 1), "last written frame intact")
    check(out[1500 * 2] == 0 && out[1999 * 2 + 1] == 0, "frames beyond head read as silence")

    let old = out.withUnsafeMutableBufferPointer { tl.read(from: 0, into: $0.baseAddress!, frameCount: 100) }
    check(old == 0 && out[0] == 0, "overwritten frames read as silence")

    let m = tl.mapping
    check(m.isValid, "mapping valid after append")
    let predicted = m.hostTime(atFrame: Double(frame))
    check(abs(predicted - t) < 20e-6, "mapping tracks a clean clock within 20 µs (err \(Int((predicted - t) * 1e6)) µs)")
    check(abs(m.frame(atHostTime: t) - Double(frame)) < 1.0, "inverse mapping consistent")
}

print("AudioTimeline: drift and jitter tracking")
do {
    let tl = AudioTimeline()
    // Source clock runs +200 ppm fast relative to the host clock, timestamps jitter ±30 µs.
    let trueRate = 44_100 * 1.0002
    var frame: Int64 = 0
    var maxErr = 0.0
    var rng = SystemRandomNumberGenerator()
    let silence = [Float](repeating: 0, count: 512 * 2)
    for i in 0..<4000 { // ≈46 s
        let trueTime = 50.0 + Double(frame) / trueRate
        let jitter = Double.random(in: -30e-6...30e-6, using: &rng)
        silence.withUnsafeBufferPointer { _ = tl.append($0.baseAddress!, frameCount: 512, hostTime: trueTime + jitter) }
        if i > 2000 {
            let err = abs(tl.mapping.hostTime(atFrame: Double(frame)) - trueTime)
            maxErr = max(maxErr, err)
        }
        frame += 512
    }
    let ppm = (tl.mapping.framesPerSecond / 44_100 - 1) * 1e6
    check(abs(ppm - 200) < 25, "rate estimate converges to +200 ppm (got \(String(format: "%.1f", ppm)))")
    check(maxErr < 25e-6, "steady-state mapping error < 25 µs with ±30 µs jitter (max \(Int(maxErr * 1e6)) µs)")
}

print("AudioTimeline: capture stall is bridged with silence")
do {
    let tl = AudioTimeline()
    let data = ramp(start: 1, count: 4410)
    data.withUnsafeBufferPointer { _ = tl.append($0.baseAddress!, frameCount: 4410, hostTime: 10.0) }
    let epochBefore = tl.mapping.epoch
    // 0.1 s of audio captured at t = 10.0, then capture stalls for 0.5 s and resumes at 10.6.
    let resumed = data.withUnsafeBufferPointer { tl.append($0.baseAddress!, frameCount: 4410, hostTime: 10.6) }
    check(tl.mapping.epoch == epochBefore, "a short stall keeps the mapping epoch")
    check(resumed == 4410 + 22_050, "head skips the stalled 0.5 s (resumed at frame \(resumed))")
    check(abs(tl.mapping.hostTime(atFrame: Double(resumed)) - 10.6) < 12e-6, "resumed audio sits at its capture time")
    check(abs(tl.mapping.hostTime(atFrame: 0) - 10.0) < 1e-9, "pre-stall audio keeps its capture time")
    var out = [Float](repeating: 9, count: 200)
    out.withUnsafeMutableBufferPointer { _ = tl.read(from: 4000, into: $0.baseAddress!, frameCount: 100) }
    check(out[0] == 4001 && out[1] == -4001, "pre-stall audio is still there to be played")
    out.withUnsafeMutableBufferPointer { _ = tl.read(from: 4410 + 10_000, into: $0.baseAddress!, frameCount: 100) }
    check(out.allSatisfy { $0 == 0 }, "the stall itself reads as silence")
    out.withUnsafeMutableBufferPointer { _ = tl.read(from: resumed, into: $0.baseAddress!, frameCount: 100) }
    check(out[0] == 1 && out[1] == -1, "resumed audio follows the gap")

    // The loop keeps tracking normally after a bridge.
    var t = 10.7, maxErr = 0.0
    for _ in 0..<200 {
        data.withUnsafeBufferPointer { _ = tl.append($0.baseAddress!, frameCount: 4410, hostTime: t) }
        t += 0.1
        maxErr = max(maxErr, abs(tl.mapping.hostTime(atFrame: Double(tl.head)) - t))
    }
    check(maxErr < 20e-6 && tl.mapping.epoch == epochBefore, "mapping stays locked after the bridge (max \(Int(maxErr * 1e6)) µs)")
}

print("AudioTimeline: true discontinuities")
do {
    let tl = AudioTimeline()
    let data = ramp(start: 1, count: 4410)
    data.withUnsafeBufferPointer { _ = tl.append($0.baseAddress!, frameCount: 4410, hostTime: 10.0) }
    var epoch = tl.mapping.epoch
    // Capture resumes 30 s later: too long to bridge.
    data.withUnsafeBufferPointer { _ = tl.append($0.baseAddress!, frameCount: 4410, hostTime: 40.1) }
    check(tl.mapping.epoch != epoch, "a long stall bumps the mapping epoch")
    var out = [Float](repeating: 9, count: 200)
    out.withUnsafeMutableBufferPointer { _ = tl.read(from: 4000, into: $0.baseAddress!, frameCount: 100) }
    check(out.allSatisfy { $0 == 0 }, "old audio is cleared, never replayed")
    check(abs(tl.mapping.hostTime(atFrame: 4410) - 40.1) < 1e-9, "mapping re-anchored at the resume time")
    check(tl.head == 8820, "frame indexes continue without a jump")

    epoch = tl.mapping.epoch
    // Timestamps jump backwards by 2 s (source restarted with an earlier clock).
    data.withUnsafeBufferPointer { _ = tl.append($0.baseAddress!, frameCount: 4410, hostTime: 38.2) }
    check(tl.mapping.epoch != epoch, "a backwards jump bumps the mapping epoch")
    check(abs(tl.mapping.hostTime(atFrame: 8820) - 38.2) < 1e-9, "mapping re-anchored after the backwards jump")
}

print("AudioTimeline: random-access write (receiver mode)")
do {
    let tl = AudioTimeline(sampleRate: 44_100, minimumCapacitySeconds: 1)
    let base: Int64 = 1_000_000
    func put(_ start: Int64, _ count: Int) {
        let d = ramp(start: start, count: count)
        d.withUnsafeBufferPointer { tl.write(at: start, $0.baseAddress!, frameCount: count) }
    }
    put(base, 352)
    check(tl.head == base + 352, "first write seeds the head")
    put(base + 704, 352) // packet 2 lost for now
    check(tl.head == base + 1056, "write beyond head advances it")
    var out = [Float](repeating: 9, count: 1056 * 2)
    out.withUnsafeMutableBufferPointer { _ = tl.read(from: base, into: $0.baseAddress!, frameCount: 1056) }
    check(out[352 * 2] == 0 && out[703 * 2] == 0, "missing packet reads as silence")
    put(base + 352, 352) // retransmission arrives
    out.withUnsafeMutableBufferPointer { _ = tl.read(from: base, into: $0.baseAddress!, frameCount: 1056) }
    check(out[352 * 2] == Float(base + 352) && out[1055 * 2] == Float(base + 1055), "late packet fills the gap in place")
    check(tl.head == base + 1056, "late packet does not move the head")
    put(base - 10_000_000, 352)
    check(tl.head == base + 1056, "ancient packet ignored")

    tl.setMapping(anchorFrame: Double(base), anchorHostTime: 500.0)
    check(tl.mapping.isValid && tl.mapping.hostTime(atFrame: Double(base) + 44_100) == 501.0, "explicit mapping")
    let e = tl.mapping.epoch
    tl.setMapping(anchorFrame: Double(base), anchorHostTime: 500.001)
    check(tl.mapping.epoch == e, "refining the mapping keeps the epoch")
    tl.setMapping(anchorFrame: Double(base), anchorHostTime: 900, discontinuity: true)
    check(tl.mapping.epoch == e &+ 1, "discontinuity bumps the epoch")
}

print("HostClock / LevelMeter / PlaybackContext")
do {
    let a = HostClock.now()
    let ticks = HostClock.nowTicks()
    check(abs(HostClock.seconds(ticks) - a) < 0.01, "ticks and seconds agree")
    check(abs(HostClock.seconds(HostClock.ticks(1234.5)) - 1234.5) < 1e-6, "seconds→ticks→seconds round-trips")

    let meter = LevelMeter()
    let buf: [Float] = [0.1, -0.7, 0.5, 0.2]
    buf.withUnsafeBufferPointer { meter.process($0.baseAddress!, frameCount: 2) }
    let p = meter.takePeak()
    check(p.left == 0.5 && p.right == 0.7, "meter holds per-channel peak magnitude")
    check(meter.takePeak().left == 0, "takePeak resets the hold")

    let ctx = PlaybackContext(timeline: AudioTimeline(), presentationDelay: 2.0)
    ctx.presentationDelay = 0.08
    check(ctx.presentationDelay == 0.08, "presentation delay is settable")
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
