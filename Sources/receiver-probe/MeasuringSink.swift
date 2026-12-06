import Foundation
import os
import ReceiverKit
import SyncCastCore

/// A virtual output device for tests: it "plays" the timeline the way a real sink with
/// `presentationDelay == 0` would — frame f at `mapping.hostTime(f)` — on a clock that runs at
/// exactly 44 100 frames per host second, phase-locked to the mapping with a slow servo (like a
/// drift-locked Core Audio sink). Nothing reaches a speaker. It records:
///  * the host time each reference click is scheduled to be heard, vs. the sender's intent;
///  * bit-exact comparison of every played frame against the reference source;
///  * mapping stability (anchor drift, frames-per-second, epochs) and servo error;
///  * optionally a WAV file of what would have been heard.
final class MeasuringSink: AudioSink, @unchecked Sendable {
    let descriptor: SinkDescriptor
    private(set) var state: SinkState = .idle { didSet { onStateChange?(state) } }
    var onStateChange: ((SinkState) -> Void)?
    var syncOffset: Double = 0
    var requiredDelay: Double { 0 }

    private let volumeLock = OSAllocatedUnfairLock(initialState: (Float(1), [Float]()))
    var volume: Float {
        get { volumeLock.withLock { $0.0 } }
        set { volumeLock.withLock { $0.0 = newValue; $0.1.append(newValue) } }
    }
    var volumeHistory: [Float] { volumeLock.withLock { $0.1 } }

    // Configuration (set before audio arrives).
    struct Reference {
        var samples: [Int16]
        var clicks: [Int]
    }
    /// Timeline frames [timelineStart, timelineStart+count) carry source frames [sourceStart, …).
    struct Segment { var timelineStart: Int64; var sourceStart: Int; var count: Int }
    private let configLock = NSLock()
    private var _reference: Reference?
    private var _segments: [Segment] = []
    private var _intended: ((Double) -> Double?)?
    var recordURL: URL?

    func setReference(_ r: Reference, segments: [Segment] = []) {
        configLock.lock(); _reference = r; _segments = segments; configLock.unlock()
    }
    func setSegments(_ s: [Segment]) { configLock.lock(); _segments = s; configLock.unlock() }
    /// Host time at which the sender intends timeline frame f to be heard.
    func setIntended(_ f: @escaping (Double) -> Double?) { configLock.lock(); _intended = f; configLock.unlock() }

    // Results.
    struct Results {
        var framesPlayed = 0
        var framesCompared = 0
        var framesExact = 0
        var framesWrong = 0          // non-silent but different
        var framesMissing = 0        // silent where the source has audio
        var firstProblems: [String] = []
        var clickErrors: [Double] = []          // scheduled − intended (s)
        var clickScheduled: [Double] = []
        var clicksSeen = 0
        var mappingErrors: [(time: Double, error: Double)] = []   // scheduled − intended, sampled
        var mappingFrames: [Double] = []                          // timeline frame of each mapping sample
        var servoErrors: [Double] = []           // device position − mapping (s), after lock
        var relocks = 0
        var slips = 0
        var epochsSeen = 0
        var epochsWhileAudible = 0   // re-anchors that interrupted audible reference audio
        var lastAudible = 0.0
        var firstComparedSource = -1
        var lastComparedSource = -1
        var anchorLog: [(time: Double, hostOfRef: Double, fps: Double, epoch: UInt64)] = []
        var started = false
    }
    private let resultsLock = NSLock()
    private var _results = Results()
    var results: Results { resultsLock.lock(); defer { resultsLock.unlock() }; return _results }

    private var thread: Thread?
    private let running = OSAllocatedUnfairLock(initialState: false)
    private let stopped = DispatchSemaphore(value: 0)
    private var context: PlaybackContext?
    private var wav: WAVWriter?

    init(name: String = "Measuring sink") {
        descriptor = SinkDescriptor(id: "probe.measuring", name: name, kind: .local, detail: "virtual")
    }

    var statistics: String {
        let r = results
        return "played \(r.framesPlayed) exact \(r.framesExact)/\(r.framesCompared) relocks \(r.relocks) slips \(r.slips)"
    }

    func start(context: PlaybackContext) async throws {
        self.context = context
        if let url = recordURL { wav = try WAVWriter(url: url) }
        running.withLock { $0 = true }
        let t = Thread { [unowned self] in self.loop(context.timeline); self.stopped.signal() }
        t.name = "probe.measuring-sink"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
        state = .playing
    }

    func stop() async {
        guard running.withLock({ let r = $0; $0 = false; return r }) else { return }
        waitForThread()
        wav?.close()
        wav = nil
        state = .idle
    }

    private func waitForThread() { _ = stopped.wait(timeout: .now() + 2) }

    private func loop(_ timeline: AudioTimeline) {
        let chunk = 4096
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: chunk * 2)
        defer { buf.deallocate() }
        var locked = false
        var lockEpoch: UInt64 = 0
        var lockTime = 0.0, lockFrame = 0.0
        var played: Int64 = 0
        var lastEpochSeen: UInt64?
        var nextMappingSample = 0.0, nextAnchorLog = 0.0
        var refFixed: Double?

        while running.withLock({ $0 }) {
            usleep(2_000)
            let now = HostClock.now()
            let m = timeline.mapping
            guard m.isValid else { locked = false; continue }
            if lastEpochSeen != m.epoch {
                lastEpochSeen = m.epoch
                update { r in
                    r.epochsSeen += 1
                    if now - r.lastAudible < 0.05 { r.epochsWhileAudible += 1 }
                }
            }
            if !locked || m.epoch != lockEpoch {
                lockTime = now
                lockFrame = m.frame(atHostTime: now)
                played = Int64(lockFrame.rounded(.down))
                lockEpoch = m.epoch
                locked = true
                update { $0.relocks += 1 }
                continue
            }
            var device = lockFrame + (now - lockTime) * RAOPPlayout.sampleRate
            let err = device - m.frame(atHostTime: now)
            // Same policy as LocalOutputKit's DriftLockedRenderer: slew below 3 ms, re-lock above.
            if abs(err) > 0.003 * RAOPPlayout.sampleRate {
                update { $0.slips += 1 }
                lockTime = now
                lockFrame = m.frame(atHostTime: now)
                device = lockFrame
                played = Int64(device.rounded(.down))
                continue
            }
            // Servo: rate correction ∝ error (≈1 s time constant), capped at 1500 ppm.
            lockFrame -= max(-0.0015 * 0.002 * RAOPPlayout.sampleRate, min(0.0015 * 0.002 * RAOPPlayout.sampleRate, err * 0.002))
            update { $0.servoErrors.append(err / RAOPPlayout.sampleRate) }

            let target = Int64(device.rounded(.down))
            configLock.lock()
            let ref = _reference, segments = _segments, intended = _intended
            configLock.unlock()

            // Only frames that carry reference audio count: before the first frame nothing is
            // audible and the mapping is allowed to move freely.
            let audible = segments.contains { target >= $0.timelineStart && target < $0.timelineStart + Int64($0.count) }
            if now >= nextMappingSample, audible, let intended {
                nextMappingSample = now + 0.5
                let f = Double(target)
                if let want = intended(f) {
                    let have = m.hostTime(atFrame: f)
                    update { $0.mappingErrors.append((now, have - want)); $0.mappingFrames.append(f) }
                }
            }
            if now >= nextAnchorLog {
                nextAnchorLog = now + 1
                if refFixed == nil { refFixed = Double(target) }
                let r = refFixed!
                update { $0.anchorLog.append((now, m.hostTime(atFrame: r), m.framesPerSecond, m.epoch)) }
            }

            while played < target {
                let n = Int(min(Int64(chunk), target - played))
                timeline.read(from: played, into: buf, frameCount: n)
                analyze(buf, from: played, count: n, mapping: m, ref: ref, segments: segments, intended: intended)
                wav?.append(buf, frames: n)
                played += Int64(n)
            }
        }
    }

    private func update(_ body: (inout Results) -> Void) {
        resultsLock.lock(); body(&_results); resultsLock.unlock()
    }

    private func analyze(_ buf: UnsafeMutablePointer<Float>, from start: Int64, count: Int,
                         mapping m: AudioTimeline.Mapping, ref: Reference?, segments: [Segment],
                         intended: ((Double) -> Double?)?) {
        resultsLock.lock(); defer { resultsLock.unlock() }
        _results.framesPlayed += count
        guard let ref, !segments.isEmpty else { return }
        let end = start + Int64(count)
        for seg in segments {
            let lo = max(start, seg.timelineStart), hi = min(end, seg.timelineStart + Int64(seg.count))
            guard hi > lo else { continue }
            _results.started = true
            _results.lastAudible = HostClock.now()
            for f in lo..<hi {
                let i = Int(f - start)
                let src = seg.sourceStart + Int(f - seg.timelineStart)
                if _results.firstComparedSource < 0 { _results.firstComparedSource = src }
                _results.lastComparedSource = src
                _results.framesCompared += 1
                let l = buf[2 * i], r = buf[2 * i + 1]
                let el = Float(ref.samples[2 * src]) / 32_768, er = Float(ref.samples[2 * src + 1]) / 32_768
                if l == el && r == er {
                    _results.framesExact += 1
                } else if l == 0 && r == 0 {
                    _results.framesMissing += 1
                    if _results.firstProblems.count < 8 { _results.firstProblems.append("missing at src \(src)") }
                } else {
                    _results.framesWrong += 1
                    if _results.firstProblems.count < 8 { _results.firstProblems.append("wrong at src \(src): \(l) vs \(el)") }
                }
            }
            let srcLo = seg.sourceStart + Int(lo - seg.timelineStart), srcHi = srcLo + Int(hi - lo)
            for c in ref.clicks where c >= srcLo && c < srcHi {
                let f = Double(seg.timelineStart + Int64(c - seg.sourceStart))
                let scheduled = m.hostTime(atFrame: f)
                _results.clicksSeen += 1
                _results.clickScheduled.append(scheduled)
                if let want = intended?(f) { _results.clickErrors.append(scheduled - want) }
            }
        }
    }
}

/// Minimal streaming 16-bit stereo WAV writer.
final class WAVWriter {
    private let handle: FileHandle
    private var frames: UInt32 = 0

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        handle.write(Data(count: 44))
    }

    func append(_ buf: UnsafePointer<Float>, frames n: Int) {
        var out = [Int16](repeating: 0, count: n * 2)
        for i in 0..<(n * 2) { out[i] = Int16(clamping: Int((buf[i] * 32_768).rounded())) }
        out.withUnsafeBytes { handle.write(Data($0)) }
        frames += UInt32(n)
    }

    func close() {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = frames * 4
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(2); u32(44_100); u32(44_100 * 4); u16(4); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        handle.seek(toFileOffset: 0)
        handle.write(d)
        try? handle.close()
    }
}
