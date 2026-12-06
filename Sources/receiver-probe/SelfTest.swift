import Darwin
import Foundation
import ReceiverKit
import SyncCastCore

/// One receiver instance plus what its callbacks reported.
final class Harness {
    let receiver: RAOPReceiver
    private let lock = NSLock()
    private var _sinks: [MeasuringSink] = []
    private(set) var sessions: [ReceiverSession?] = []
    private(set) var tracks: [TrackInfo] = []
    private(set) var volumes: [Float] = []
    private(set) var progress: [(UInt32, UInt32, UInt32)] = []
    var configureSink: ((MeasuringSink) -> Void)?

    var sinks: [MeasuringSink] { lock.lock(); defer { lock.unlock() }; return _sinks }

    init(_ cfg: ReceiverConfiguration) {
        var holder: Harness?
        receiver = RAOPReceiver(configuration: cfg) {
            let s = MeasuringSink()
            holder?.configureSink?(s)
            holder?.lock.lock(); holder?._sinks.append(s); holder?.lock.unlock()
            return s
        }
        holder = self
        receiver.onSessionChange = { [unowned self] in sessions.append($0) }
        receiver.onTrackInfoChange = { [unowned self] in tracks.append($0) }
        receiver.onVolumeChange = { [unowned self] in volumes.append($0) }
        receiver.onProgressChange = { [unowned self] in progress.append(($0, $1, $2)) }
    }

    var deviceIDBytes: [UInt8] {
        let h = receiver.deviceIDString
        return stride(from: 0, to: 12, by: 2).map { UInt8(h[h.index(h.startIndex, offsetBy: $0)..<h.index(h.startIndex, offsetBy: $0 + 2)], radix: 16)! }
    }
}

struct ScenarioReport {
    var name: String
    var lines: [String] = []
}

var reports: [ScenarioReport] = []

func testConfig(_ suffix: String, advertise: Bool = false) -> ReceiverConfiguration {
    var c = ReceiverConfiguration(name: "SyncCast Test", port: 0, deviceID: "02AB5E7E57" + suffix)
    c.advertise = advertise
    return c
}

/// Runs `body` on a background thread while spinning the main run loop (callbacks).
func runInBackground(timeout: Double, _ body: @escaping () -> Void) -> Bool {
    let done = DispatchSemaphore(value: 0)
    let t = Thread { body(); done.signal() }
    t.start()
    let deadline = HostClock.now() + timeout
    while HostClock.now() < deadline {
        if done.wait(timeout: .now()) == .success { return true }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    return false
}

/// Common timing / content checks on a measuring sink.
func checkPlayback(_ c: Checks, _ r: MeasuringSink.Results, expectedFrames: Int, report: inout ScenarioReport,
                   maxMappingError: Double, label: String, exclude: ClosedRange<Double>? = nil) {
    // Every audible frame sampled (from the first one), minus a declared transition window.
    let settled = r.mappingErrors.filter { exclude?.contains($0.time) != true }.map { $0.error }
    let clicks = zip(r.clickErrors, r.clickScheduled).filter { exclude?.contains($0.1) != true }.map { $0.0 }
    c.check(r.framesCompared >= expectedFrames, "\(label): played and compared \(r.framesCompared) frames (≥ \(expectedFrames)); source frames \(r.firstComparedSource)…\(r.lastComparedSource)")
    c.check(r.framesWrong == 0 && r.framesMissing == 0,
            "\(label): bit-exact — \(r.framesExact) exact, \(r.framesWrong) wrong, \(r.framesMissing) silent \(r.firstProblems.prefix(3))")
    c.check(!settled.isEmpty && settled.maxAbs < maxMappingError,
            "\(label): mapping vs sender intent: mean \(us(settled.mean)), max |e| \(us(settled.maxAbs)) over \(settled.count) samples")
    c.check(!clicks.isEmpty && clicks.maxAbs < maxMappingError,
            "\(label): \(clicks.count) clicks scheduled vs intent: mean \(us(clicks.mean)), max |e| \(us(clicks.maxAbs))")
    c.check(r.slips == 0 && r.epochsWhileAudible == 0, "\(label): no slips, no re-anchor while audible (relocks \(r.relocks), epochs seen \(r.epochsSeen))")
    let servo = r.servoErrors.dropFirst(1000)
    report.lines.append(String(format: "%@: frames %d exact; mapping err mean %+.1f µs max %.1f µs (n=%d); clicks mean %+.1f µs max %.1f µs (n=%d); servo rms %.1f µs; epochs %d; %@",
                               label, r.framesExact, settled.mean * 1e6, settled.maxAbs * 1e6, settled.count, clicks.mean * 1e6,
                               clicks.maxAbs * 1e6, clicks.count, Array(servo).rms * 1e6, r.epochsSeen, stabilitySummary(r)))
}

// MARK: - Scenarios

func scenarioSender(_ c: Checks) {
    print("\n[sender] Swift test sender: iTunes-style encrypted ALAC, offset clock, loss, metadata, FLUSH/resume")
    var report = ScenarioReport(name: "test sender (AES + ALAC, IPv4)")
    let h = Harness(testConfig("01"))
    do { try h.receiver.start() } catch { c.check(false, "receiver start: \(error)"); return }
    defer { h.receiver.stop() }
    let signal = TestSignal.make(seconds: 14)
    var o = TestSender.Options()
    o.port = h.receiver.port
    o.receiverDeviceID = h.deviceIDBytes
    o.codec = .alac
    o.encrypt = true
    o.clockOffset = 1234.567_891
    o.flushAt = 7.0
    o.trimAt = 2.5
    // ~2.7 % loss incl. a burst: every 37th packet and packets 300–305 are not sent at first.
    o.drop = { k in k % 37 == 5 || (300..<306).contains(k) }
    let sender = TestSender(o)
    let segments = TestSender.plannedSegments(options: o, sourceFrames: signal.frames)
    h.configureSink = { s in
        s.setReference(.init(samples: signal.samples, clicks: signal.clicks), segments: segments)
        s.setIntended { [weak sender] f in sender?.intendedHostTime(frame: f) }
    }
    var failure: Error?
    let finished = runInBackground(timeout: 40) {
        do { try sender.run(source: signal.samples) } catch { failure = error }
    }
    spin(until: HostClock.now() + 0.5)
    c.check(finished && failure == nil, "sender ran to completion \(failure.map { "(\($0))" } ?? "")")
    c.check(sender.statusCodes["OPTIONS"] == 200 && sender.appleResponseVerified, "OPTIONS + Apple-Challenge: Apple-Response verifies with the AirPort public key")
    c.check(["ANNOUNCE", "SETUP", "RECORD", "FLUSH", "TEARDOWN", "SET_PARAMETER dmap", "SET_PARAMETER image", "SET_PARAMETER volume", "SET_PARAMETER progress", "GET_PARAMETER"].allSatisfy { sender.statusCodes[$0] == 200 },
            "all RTSP requests answered 200: \(sender.statusCodes)")
    c.check(sender.audioLatencyHeader == "11025", "RECORD answered with Audio-Latency: 11025")
    c.check(h.sessions.count == 2 && h.sessions.first??.senderName == "Probe Sender" && h.sessions.last! == nil,
            "session callbacks: \(h.sessions.map { $0?.senderName ?? "nil" })")
    let t = h.tracks.last
    c.check(t?.title == "Probe Title" && t?.artist == "Probe Artist" && t?.album == "Probe Album" && t?.artwork?.count == o.artwork?.count,
            "track info + artwork delivered (\(t?.title ?? "-"), \(t?.artwork?.count ?? 0) B)")
    c.check(h.volumes.last == 0.5 && h.sinks.first?.volume == 0.5, "volume −15 dB → 0.5 on callback and sink")
    c.check(h.progress.count == 1, "progress callback")
    let st = h.receiver.streamStatistics
    c.check(sender.droppedOnPurpose > 0 && sender.resentPackets >= sender.droppedOnPurpose && st?.lost == 0 && (st?.resent ?? 0) >= sender.droppedOnPurpose,
            "loss recovered: dropped \(sender.droppedOnPurpose), receiver asked \(st?.resendRequested ?? 0) (\(sender.resendRequests) requests), recovered \(st?.resent ?? 0), lost \(st?.lost ?? -1)")
    c.check((st?.compressedALAC ?? 0) > 1000, "compressed ALAC path used (\(st?.compressedALAC ?? 0) packets)")
    if let s = h.sinks.first {
        let flushedAway = Int(2.0 * 44_100) + 2_000
        let tt = sender.trimHostTime ?? 0
        checkPlayback(c, s.results, expectedFrames: signal.frames - flushedAway, report: &report, maxMappingError: 250e-6, label: "sender",
                      exclude: tt...(tt + 5))
        let after = s.results.mappingErrors.filter { $0.time > tt + 5 && $0.time < tt + 8 }.map { $0.error }
        let during = s.results.mappingErrors.filter { $0.time >= tt && $0.time <= tt + 5 }.map { String(format: "%+.0f", $0.error * 1e6) }
        c.check(sender.trimHostTime != nil && !after.isEmpty && after.maxAbs < 250e-6,
                "sender shifted its sync relation +1.5 ms without FLUSH: followed smoothly (µs error over the next 5 s: \(during.joined(separator: " ")); afterwards max \(us(after.maxAbs)))")
        c.check(s.results.epochsWhileAudible == 0, "no re-anchor while audio was audible (epochs total \(s.results.epochsSeen), flush cleared the mapping in between)")
    } else {
        c.check(false, "a sink was created")
    }
    if let st { report.lines.append("receiver: " + st.summary) }
    reports.append(report)
}

func scenarioIPv6(_ c: Checks) {
    print("\n[ipv6] uncompressed ALAC over IPv6 (::1), unencrypted, password (digest auth)")
    var report = ScenarioReport(name: "test sender (uncompressed ALAC, IPv6, password)")
    var cfg = testConfig("02")
    cfg.password = "s3cret"
    let h = Harness(cfg)
    do { try h.receiver.start() } catch { c.check(false, "receiver start: \(error)"); return }
    defer { h.receiver.stop() }
    let signal = TestSignal.make(seconds: 8, seed: 9)
    var o = TestSender.Options()
    o.host = "::1"
    o.port = h.receiver.port
    o.receiverDeviceID = h.deviceIDBytes
    o.codec = .alacUncompressed
    o.encrypt = false
    o.password = "s3cret"
    o.clockOffset = -98_765.4321
    o.latency = 66_150
    o.initialTimestamp = 12_345
    let sender = TestSender(o)
    h.configureSink = { s in
        s.setReference(.init(samples: signal.samples, clicks: signal.clicks), segments: TestSender.plannedSegments(options: o, sourceFrames: signal.frames))
        s.setIntended { [weak sender] f in sender?.intendedHostTime(frame: f) }
    }
    var failure: Error?
    let finished = runInBackground(timeout: 30) { do { try sender.run(source: signal.samples) } catch { failure = error } }
    spin(until: HostClock.now() + 0.5)
    c.check(finished && failure == nil && sender.statusCodes["RECORD"] == 200, "digest-authenticated session over IPv6 completed: \(sender.statusCodes)")
    c.check(sender.appleResponseVerified, "Apple-Response with 16-byte IPv6 address verifies")
    let st = h.receiver.streamStatistics
    c.check((st?.uncompressedALAC ?? 0) > 900 && st?.compressedALAC == 0, "escape-frame ALAC path used (\(st?.uncompressedALAC ?? 0) packets)")
    if let s = h.sinks.first {
        checkPlayback(c, s.results, expectedFrames: signal.frames - 1000, report: &report, maxMappingError: 250e-6, label: "ipv6")
    } else { c.check(false, "a sink was created") }

    // Wrong password is refused.
    var bad = o
    bad.password = "wrong"
    let s2 = TestSender(bad)
    let status = (try? s2.probeAnnounceWithAuth()) ?? -1
    c.check(status == 401, "wrong password → 401 (got \(status))")
    reports.append(report)
}

func scenarioPolicy(_ c: Checks) {
    print("\n[policy] second sender while busy")
    var report = ScenarioReport(name: "session policy")
    let h = Harness(testConfig("03"))
    do { try h.receiver.start() } catch { c.check(false, "receiver start: \(error)"); return }
    let signal = TestSignal.make(seconds: 12, seed: 3)
    var o = TestSender.Options()
    o.host = "::1"; o.port = h.receiver.port; o.receiverDeviceID = h.deviceIDBytes
    o.codec = .pcm; o.encrypt = false; o.title = nil; o.artwork = nil; o.volumeDB = nil
    o.flushAfterRecord = true          // like pyatv
    o.flushAt = 8; o.pauseSeconds = 7  // then a long pause (no audio)
    let a = TestSender(o)
    let t = Thread { try? a.run(source: signal.samples) }
    t.start()
    // 7 s in: streaming, RTSP quiet for > 5 s since the early FLUSH.
    spin(until: HostClock.now() + 7)
    var other = TestSender.Options()
    other.host = "127.0.0.1"; other.port = h.receiver.port
    let busy = (try? TestSender(other).probeAnnounce()) ?? -1
    c.check(busy == 453, "different sender while streaming (sender did FLUSH-after-RECORD, RTSP quiet 7 s) → 453 (got \(busy))")
    // The refused sender keeps talking: its SET_PARAMETERs must not reach the app.
    let volumesBefore = h.volumes.count, tracksBefore = h.tracks.count, progressBefore = h.progress.count
    var intruderStatus: [Int] = []
    if let fd = rawConnect("127.0.0.1", h.receiver.port) {
        intruderStatus.append(rawRTSP(fd, "SET_PARAMETER", contentType: "text/parameters", body: Array("volume: -7.5\r\nprogress: 1/2/3\r\n".utf8), cseq: 1))
        var mlit = Data()
        for (t, v) in [("minm", "intruder"), ("asar", "intruder")] {
            let b = Array(v.utf8)
            mlit.append(contentsOf: Array(t.utf8)); mlit.append(contentsOf: be32bytes(UInt32(b.count))); mlit.append(contentsOf: b)
        }
        var dmap = Data(Array("mlit".utf8)); dmap.append(contentsOf: be32bytes(UInt32(mlit.count))); dmap.append(mlit)
        intruderStatus.append(rawRTSP(fd, "SET_PARAMETER", contentType: "application/x-dmap-tagged", body: Array(dmap), cseq: 2))
        intruderStatus.append(rawRTSP(fd, "SET_PARAMETER", contentType: "image/jpeg", body: [0xFF, 0xD8, 0xFF, 0xD9], cseq: 3))
        intruderStatus.append(rawRTSP(fd, "FLUSH", contentType: nil, body: [], cseq: 4))
        intruderStatus.append(rawRTSP(fd, "TEARDOWN", contentType: nil, body: [], cseq: 5))
        close(fd)
    }
    spin(until: HostClock.now() + 0.5)
    c.check(intruderStatus.count == 5 && h.volumes.count == volumesBefore && h.tracks.count == tracksBefore && h.progress.count == progressBefore
            && h.sessions.count == 1 && (h.sinks.first?.results.framesPlayed ?? 0) > 0,
            "refused sender's SET_PARAMETER volume/progress/metadata/artwork, FLUSH and TEARDOWN do not touch the session or the app (statuses \(intruderStatus), callbacks: volume \(h.volumes.count - volumesBefore), track \(h.tracks.count - tracksBefore), progress \(h.progress.count - progressBefore), sessions \(h.sessions.count))")
    // Sender pauses at 8 s (FLUSH, no audio); 6.5 s later its session is idle.
    spin(until: HostClock.now() + 7.5)
    let idle = (try? TestSender(other).probeAnnounce()) ?? -1
    spin(until: HostClock.now() + 0.5)
    c.check(idle == 200, "different sender while the session is paused > 5 s → pre-empts, 200 (got \(idle))")
    c.check(h.sessions.count >= 2 && h.sessions.last! == nil, "pre-empted session reported ended: \(h.sessions.map { $0?.senderName ?? "nil" })")
    h.receiver.stop()
    spin(until: HostClock.now() + 0.5)

    // Same address while streaming: a restarted sender takes over its own stale session.
    let h1 = Harness(testConfig("08"))
    do { try h1.receiver.start() } catch { c.check(false, "receiver start: \(error)"); return }
    var o1 = o
    o1.port = h1.receiver.port; o1.flushAt = nil; o1.receiverDeviceID = h1.deviceIDBytes
    let a1 = TestSender(o1)
    Thread { try? a1.run(source: signal.samples) }.start()
    spin(until: HostClock.now() + 3)
    var same = TestSender.Options()
    same.host = "::1"; same.port = h1.receiver.port
    let takeover = (try? TestSender(same).probeAnnounce()) ?? -1
    spin(until: HostClock.now() + 0.5)
    c.check(takeover == 200, "same sender address (restarted sender) pre-empts → 200 (got \(takeover))")
    h1.receiver.stop()
    spin(until: HostClock.now() + 0.3)

    var cfg = testConfig("04")
    cfg.sessionPolicy = .preempt
    let h2 = Harness(cfg)
    do { try h2.receiver.start() } catch { c.check(false, "receiver start: \(error)"); return }
    o.port = h2.receiver.port
    let b = TestSender(o)
    let t2 = Thread { try? b.run(source: signal.samples) }
    t2.start()
    spin(until: HostClock.now() + 3)
    other.port = h2.receiver.port
    let pre = (try? TestSender(other).probeAnnounce()) ?? -1
    c.check(pre == 200, ".preempt policy: newest sender wins → 200 (got \(pre))")
    h2.receiver.stop()
    spin(until: HostClock.now() + 0.3)

    // Restartable start/stop on a fixed port.
    let h3 = Harness(testConfig("05"))
    var restartOK = true
    do {
        try h3.receiver.start()
        let p = h3.receiver.port
        h3.receiver.stop()
        try h3.receiver.start()
        restartOK = h3.receiver.port != 0
        h3.receiver.stop()
        var fixed = testConfig("06"); fixed.port = p
        let h4 = Harness(fixed)
        try h4.receiver.start(); h4.receiver.stop(); try h4.receiver.start(); h4.receiver.stop()
    } catch { restartOK = false; c.note("restart error: \(error)") }
    c.check(restartOK, "start/stop/start/stop, incl. re-binding the same fixed port")
    report.lines.append("busy → \(busy), paused > 5 s → \(idle), same address → \(takeover), preempt policy → \(pre)")

    // A sink that cannot start: the app must hear about it.
    var failures: [String] = []
    let failing = RAOPReceiver(configuration: testConfig("07")) { FailingSink() }
    failing.onSinkStartFailure = { error, sink in failures.append("\(sink.descriptor.name): \(error)") }
    if (try? failing.start()) != nil {
        var of = o
        of.port = failing.port; of.flushAt = nil; of.receiverDeviceID = failing.deviceIDString.isEmpty ? [] : stride(from: 0, to: 12, by: 2).map { UInt8(Array(failing.deviceIDString)[$0...$0 + 1].map(String.init).joined(), radix: 16) ?? 0 }
        let sender = TestSender(of)
        Thread { try? sender.run(source: Array(signal.samples.prefix(44_100 * 2 * 3))) }.start()
        spin(until: HostClock.now() + 4) { !failures.isEmpty }
        failing.stop()
    }
    c.check(failures.count == 1, "sink start failure surfaced through onSinkStartFailure (\(failures))")
    reports.append(report)
}

/// A sink whose `start` always throws (an output device that vanished, …).
final class FailingSink: AudioSink, @unchecked Sendable {
    let descriptor = SinkDescriptor(id: "probe.failing", name: "failing sink", kind: .local)
    var state: SinkState = .idle
    var onStateChange: ((SinkState) -> Void)?
    var volume: Float = 1
    var syncOffset: Double = 0
    var requiredDelay: Double { 0 }
    var statistics: String { "failing" }
    struct Failure: Error, CustomStringConvertible { var description: String { "device gone" } }
    func start(context: PlaybackContext) async throws { state = .failed("device gone"); throw Failure() }
    func stop() async { state = .idle }
}

func scenarioQuirks(_ c: Checks) {
    print("\n[quirks] RTSP parsing tolerance over a raw socket")
    let h = Harness(testConfig("07"))
    do { try h.receiver.start() } catch { c.check(false, "receiver start: \(error)"); return }
    defer { h.receiver.stop() }
    /// Sends raw chunks and collects responses until `expect` status lines arrived (or 3 s).
    func raw(_ chunks: [String], host: String = "127.0.0.1", pause: Double = 0.05, expect: Int = 1) -> String {
        guard let fd = rawConnect(host, h.receiver.port) else { return "" }
        defer { close(fd) }
        for ch in chunks { _ = ch.withCString { send(fd, $0, strlen($0), 0) }; usleep(useconds_t(pause * 1e6)) }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let deadline = HostClock.now() + 3
        func responses() -> Int {
            let t = String(decoding: out, as: UTF8.self)
            return t.components(separatedBy: "RTSP/1.0 ").count - 1 + t.components(separatedBy: "HTTP/1.1 ").count - 1
        }
        while HostClock.now() < deadline && responses() < expect {
            let n = recv(fd, &buf, buf.count, 0)
            if n == 0 { break }
            if n > 0 { out.append(contentsOf: buf[0..<n]) }
        }
        return String(decoding: out, as: UTF8.self)
    }
    let lf = raw(["options * RTSP/1.0\ncseq: 5\nuser-agent: test\n\n"])
    c.check(lf.hasPrefix("RTSP/1.0 200") && lf.contains("CSeq: 5"), "LF-only line endings and lower-case names")
    let piped = raw(["OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\nOPTIONS * RTSP/1.0\r\nCSeq: 2\r\n\r\n"], expect: 2)
    c.check(piped.components(separatedBy: "RTSP/1.0 200").count == 3, "two pipelined requests in one segment → two responses")
    let unknown = raw(["FOO * RTSP/1.0\r\nCSeq: 1\r\n\r\n", "OPTIONS * RTSP/1.0\r\nCSeq: 2\r\n\r\n"], expect: 2)
    c.check(unknown.contains("501") && unknown.contains("CSeq: 2"), "unknown method → 501 and the connection stays usable")
    let split = raw(["SET_PARAMETER rtsp://x/1 RTSP/1.0\r\nCSeq: 3\r\nContent-Type: text/par", "ameters\r\nContent-Length: 15\r\n\r\nvolume: -1", "5.0\r\n"])
    c.check(split.hasPrefix("RTSP/1.0 200"), "request split across segments (header and body)")
    let http = raw(["GET /info HTTP/1.1\r\nCSeq: 4\r\n\r\nPOST /feedback RTSP/1.0\r\nCSeq: 5\r\n\r\n"], expect: 2)
    c.check(http.hasPrefix("HTTP/1.1 404") && http.contains("RTSP/1.0 200"), "GET /info → 404 (HTTP framing), POST /feedback → 200")
    let setupFirst = raw(["SETUP rtsp://x/1 RTSP/1.0\r\nCSeq: 6\r\nTransport: RTP/AVP/UDP;control_port=1;timing_port=2\r\n\r\n"])
    c.check(setupFirst.hasPrefix("RTSP/1.0 455"), "SETUP before ANNOUNCE → 455")
    let v6 = raw(["OPTIONS * RTSP/1.0\r\nCSeq: 7\r\nApple-Challenge: AAAAAAAAAAAAAAAAAAAAAA\r\n\r\n"], host: "::1")
    c.check(v6.contains("Apple-Response:"), "IPv6 connection gets an Apple-Response")
    // Probe-and-disconnect clients, and an abrupt close mid-request.
    _ = raw(["OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n"])
    _ = raw(["ANNOUNCE rtsp://x/1 RTSP/1.0\r\nCSeq: 1\r\nContent-Length: 500\r\n\r\nv=0"], expect: 0)
    let after = raw(["OPTIONS * RTSP/1.0\r\nCSeq: 9\r\n\r\n"])
    c.check(after.contains("CSeq: 9"), "receiver healthy after probe/abort connections")
    let bad = raw(["ANNOUNCE rtsp://x/1 RTSP/1.0\r\nCSeq: 1\r\nContent-Type: application/sdp\r\nContent-Length: 40\r\n\r\nv=0\r\na=rtpmap:96 mpeg4-generic/44100/2\r\n\r\n"])
    c.check(bad.hasPrefix("RTSP/1.0 400"), "unsupported codec ANNOUNCE → 400")

    // A sender that starts a session and then vanishes without closing TCP.
    var cfg = testConfig("09")
    cfg.deadSessionTimeout = 3
    let hd = Harness(cfg)
    do { try hd.receiver.start() } catch { c.check(false, "receiver start: \(error)"); return }
    defer { hd.receiver.stop() }
    guard let fd = rawConnect("127.0.0.1", hd.receiver.port) else { c.check(false, "connect"); return }
    defer { close(fd) }
    let sdp = "v=0\r\nm=audio 0 RTP/AVP 96\r\na=rtpmap:96 L16/44100/2\r\n"
    let reqs = "ANNOUNCE rtsp://x/1 RTSP/1.0\r\nCSeq: 1\r\nContent-Type: application/sdp\r\nContent-Length: \(sdp.utf8.count)\r\n\r\n\(sdp)"
        + "SETUP rtsp://x/1 RTSP/1.0\r\nCSeq: 2\r\nTransport: RTP/AVP/UDP;unicast;mode=record;control_port=9;timing_port=9\r\n\r\n"
        + "RECORD rtsp://x/1 RTSP/1.0\r\nCSeq: 3\r\n\r\n"
    _ = reqs.withCString { send(fd, $0, strlen($0), 0) }
    let start = HostClock.now()
    spin(until: start + 8) { hd.sessions.count >= 2 }
    let ended = HostClock.now() - start
    c.check(hd.sessions.count == 2 && hd.sessions.last! == nil && ended < 6,
            String(format: "silent session (no audio, no RTSP, TCP open) ended by the watchdog after %.1f s (timeout 3 s)", ended))
}

/// One RTSP request on a raw connection; returns the status code (or -1).
func rawRTSP(_ fd: Int32, _ method: String, contentType: String?, body: [UInt8], cseq: Int) -> Int {
    var head = "\(method) rtsp://127.0.0.1/1 RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: Intruder/1.0\r\n"
    if let contentType { head += "Content-Type: \(contentType)\r\n" }
    head += "Content-Length: \(body.count)\r\n\r\n"
    let bytes = Array(head.utf8) + body
    guard bytes.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == bytes.count else { return -1 }
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var buf = [UInt8](repeating: 0, count: 2048)
    let n = recv(fd, &buf, buf.count, 0)
    guard n > 12, let text = String(bytes: buf[0..<n], encoding: .utf8) else { return -1 }
    let parts = text.split(separator: " ")
    return parts.count > 1 ? Int(parts[1]) ?? -1 : -1
}

func rawConnect(_ host: String, _ port: UInt16) -> Int32? {
    var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                         ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { return nil }
    defer { freeaddrinfo(res) }
    let fd = socket(ai.pointee.ai_family, SOCK_STREAM, IPPROTO_TCP)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
    guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { close(fd); return nil }
    return fd
}

/// pyatv as an independent sender (L16 PCM, its own sync packets / timing server).
func scenarioPyATV(_ c: Checks, python: String, impaired: Bool, seconds: Double, label: String, scan: Bool, password: String? = nil) {
    print("\n[\(label)] pyatv → receiver\(impaired ? " with simulated clock offset/drift, delay/jitter/spikes, loss, reordering" : "")")
    var report = ScenarioReport(name: label)
    var cfg = testConfig(impaired ? "11" : (password != nil ? "13" : (seconds > 60 ? "12" : "10")), advertise: scan)
    cfg.password = password
    if impaired {
        cfg.impairment = NetworkImpairment(clockOffset: 12.345_678, clockDriftPPM: 80, delay: 0.002, jitter: 0.003,
                                           spikeProbability: 0.03, spikeDelay: 0.040, loss: 0.03, reorderProbability: 0.03)
    }
    let h = Harness(cfg)
    do { try h.receiver.start() } catch { c.check(false, "receiver start: \(error)"); return }
    defer { h.receiver.stop() }
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("receiver-probe-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let signal = TestSignal.make(seconds: seconds, seed: impaired ? 5 : 4)
    let wav = dir.appendingPathComponent("\(label).wav")
    do { try signal.writeWAV(to: wav) } catch { c.check(false, "write wav: \(error)"); return }

    let run: PyATV.Run
    do {
        run = try PyATV.start(python: python, scriptDir: dir, port: h.receiver.port, deviceID: h.receiver.deviceIDString, wav: wav,
                              volumePercent: 50, password: password, title: "pyatv title", artist: "pyatv artist", album: "pyatv album")
    } catch { c.check(false, "launch pyatv (\(python)): \(error)"); return }
    h.configureSink = { s in
        s.setReference(.init(samples: signal.samples, clicks: signal.clicks), segments: [])
        // The realtime clock pyatv uses is NTP-slewed against the host clock (several ppm), so
        // the true wall/host relation is sampled when the frame is being heard.
        s.setIntended { f in
            let snap = run.snapshot()
            guard let sync = snap.syncs.first else { return nil }
            return PyATV.intendedHostTime(frame: f, sync: sync, ntpMinusHost: WallClock.ntpMinusHost())
        }
    }
    // The reference start is pyatv's first RTP timestamp (its latency), known after its reset.
    var segmentsSet = false
    let deadline = HostClock.now() + seconds + 30
    var wallDrift: [Double] = []
    let ntpMinusHost0 = WallClock.ntpMinusHost()
    var discovery: (port: UInt16, txt: [String: String])?
    let discoveryDone = DispatchSemaphore(value: 0)
    if scan {
        let name = h.receiver.serviceName
        Thread { discovery = resolveWithDNSSD(name); discoveryDone.signal() }.start()
    } else {
        discoveryDone.signal()
    }
    var wallTimes: [Double] = []
    while HostClock.now() < deadline && !run.isFinished {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        if !segmentsSet, let lat = run.snapshot().latency, let s = h.sinks.first {
            s.setSegments([.init(timelineStart: lat, sourceStart: 0, count: signal.frames)])
            segmentsSet = true
        }
        if wallDrift.count < 10_000, Int(HostClock.now() * 20) % 20 == 0 {
            wallDrift.append(WallClock.ntpMinusHost() - ntpMinusHost0)
            wallTimes.append(HostClock.now())
        }
    }
    if !run.isFinished { run.process.terminate() }
    spin(until: HostClock.now() + 0.5)
    _ = discoveryDone.wait(timeout: .now() + 5)
    // Rate of the realtime clock (pyatv's timing clock) against the host clock during the run.
    var wallPPM = 0.0
    if wallTimes.count > 3 {
        let mx = wallTimes.mean, my = wallDrift.mean
        var sxx = 0.0, sxy = 0.0
        for (x, y) in zip(wallTimes, wallDrift) { sxx += (x - mx) * (x - mx); sxy += (x - mx) * (y - my) }
        wallPPM = sxx > 0 ? sxy / sxx * 1e6 : 0
    }
    report.lines.append(String(format: "realtime clock vs host clock during the run: %+.2f ppm (pyatv's NTP clock is the realtime clock)", wallPPM))
    let ok = run.done && run.errors.isEmpty
    c.check(ok, "pyatv streamed the file to completion \(run.errors) \(ok ? "" : String(run.stderrText.suffix(1500)))")
    if scan {
        c.check(h.receiver.isAdvertised, "mDNSResponder confirmed the registration")
        let txt = discovery?.txt ?? [:]
        c.check(discovery?.port == h.receiver.port && txt["et"] == "0,1" && txt["md"] == "0,1,2" && txt["txtvers"] == "1" && txt["tp"] == "UDP",
                "Bonjour: \"\(h.receiver.serviceName)\" resolves (dns-sd) to port \(discovery?.port ?? 0), TXT \(txt.map { "\($0)=\($1)" }.sorted().joined(separator: " "))")
    }
    let st = h.receiver.streamStatistics
    c.check(h.tracks.last?.title == "pyatv title" && h.tracks.last?.artist == "pyatv artist", "pyatv metadata delivered")
    c.check(h.volumes.contains(where: { abs($0 - 0.5) < 0.001 }), "pyatv volume 50 % → 0.5 (\(h.volumes))")
    c.check(h.sessions.count == 2 && h.sessions.last! == nil, "session start/end callbacks (\(h.sessions.map { $0?.senderName ?? "nil" }))")
    if let s = h.sinks.first {
        let r = s.results
        // pyatv tears down when its 66150-frame padding is sent, 11025 frames before the last
        // frame is due under the shairport-sync rule — the stream's last 0.25 s is never heard.
        checkPlayback(c, r, expectedFrames: signal.frames - 11_025 - 2_000, report: &report, maxMappingError: impaired ? 1.5e-3 : 250e-6, label: label)
        // The reference above is pyatv's FIRST sync packet extrapolated at 44100 frames per
        // realtime second. pyatv stamps each sync with the wall time at send against the RTP time
        // of its last sent packet, so single syncs scatter; the first one's own error would bias
        // every sample. The sender's statement of intent is better represented by a least-squares
        // line through all its syncs (what a receiver fitting its syncs converges to).
        let syncs = run.snapshot().syncs
        if syncs.count >= 8, r.mappingFrames.count == r.mappingErrors.count, let t0 = r.mappingErrors.first?.time {
            let base = syncs[0].ntp
            let pts = syncs.map { y -> (Double, Double) in
                let fixed = RAOPPlayout.appliesFixedOffset(syncSequenceField: y.seq, airPlayVersion: 550) ? Double(RAOPPlayout.fixedLatencyOffset) : 0
                let x = Double(y.rtlt)
                return (x, Double(Int64(bitPattern: y.ntp &- base)) / 4_294_967_296.0 - (x - fixed) / RAOPPlayout.sampleRate)
            }
            let mx = pts.map(\.0).mean, my = pts.map(\.1).mean
            var sxx = 0.0, sxy = 0.0
            for (x, y) in pts { sxx += (x - mx) * (x - mx); sxy += (x - mx) * (y - my) }
            let d = sxx > 0 ? sxy / sxx : 0
            let fit: (Double) -> Double = { my + d * ($0 - mx) }
            let resid = pts.map { $0.1 - fit($0.0) }
            let firstDev = pts[0].1 - fit(pts[0].0)
            let lsErrors = zip(r.mappingErrors, r.mappingFrames).map { ($0.0.time, $0.0.error + (pts[0].1 - fit($0.1))) }
            let steadyLS = lsErrors.filter { $0.0 > t0 + 30 }.map(\.1)
            report.lines.append(String(format: "pyatv syncs: n=%d, scatter about their LS line %.0f µs rms / %.0f µs max, first sync %+.0f µs off the line, rate vs its realtime clock %+.2f ppm",
                                       syncs.count, resid.rms * 1e6, resid.maxAbs * 1e6, firstDev * 1e6, -d * RAOPPlayout.sampleRate * 1e6))
            report.lines.append(String(format: "mapping error vs the LS statement of intent: all mean %+.0f µs max %.0f µs; after 30 s mean %+.0f µs rms %.0f µs max %.0f µs",
                                       lsErrors.map(\.1).mean * 1e6, lsErrors.map(\.1).maxAbs * 1e6, steadyLS.mean * 1e6, steadyLS.rms * 1e6, steadyLS.maxAbs * 1e6))
            if impaired { print(String(format: "STAT first_mean=%.1f first_max=%.1f ls_mean=%.1f ls_max=%.1f firstdev=%.1f scatter=%.1f",
                                       r.mappingErrors.filter { $0.time > t0 + 30 }.map(\.error).mean * 1e6,
                                       r.mappingErrors.filter { $0.time > t0 + 30 }.map(\.error).maxAbs * 1e6,
                                       steadyLS.mean * 1e6, steadyLS.maxAbs * 1e6, firstDev * 1e6, resid.rms * 1e6)) }
        }
        if impaired, let t0 = r.mappingErrors.first?.time {
            let steady = r.mappingErrors.filter { $0.time > t0 + 30 }.map { $0.error }
            let early = r.mappingErrors.filter { $0.time <= t0 + 30 }.map { $0.error }
            let first2 = r.mappingErrors.filter { $0.time <= t0 + 2 }.map { String(format: "%+.0f", $0.error * 1e6) }
            report.lines.append("first 2 s of audio (µs): \(first2.joined(separator: " "))")
            // Thresholds from the measured distribution (18 runs on this Mac, original and current
            // ReceiverKit alike): after 30 s the mean ranged −156…+93 µs and the max |e| 78…303 µs —
            // estimator noise of one-way minima under Exp(3 ms) jitter, plus pyatv's user-space
            // timestamps. pyatv's clock is the realtime clock: when macOS slews it (seen at
            // −162 ppm, 10.7 ms in one run) the reference itself moves by ms and says nothing
            // about the receiver.
            let slewed = abs(wallPPM) > 20 || wallDrift.maxAbs > 0.001
            if slewed {
                c.note(String(format: "system realtime clock slewed during the run (%+.0f ppm, moved %.1f ms): pyatv's timing reference is invalid, threshold not applied (mean %+.0f µs, max %.0f µs)",
                              wallPPM, wallDrift.maxAbs * 1e3, steady.mean * 1e6, steady.maxAbs * 1e6))
            } else {
                c.check(!steady.isEmpty && abs(steady.mean) < 250e-6 && steady.maxAbs < 500e-6,
                        "after 30 s of convergence: mapping error mean \(us(steady.mean)), max |e| \(us(steady.maxAbs)) (first 30 s: max \(us(early.maxAbs))); bounds |mean| < 250 µs, max < 500 µs from 18 runs")
            }
            report.lines.append(String(format: "first 30 s: max %.0f µs; after 30 s: mean %+.0f µs rms %.0f µs max %.0f µs (n=%d)",
                                       early.maxAbs * 1e6, steady.mean * 1e6, steady.rms * 1e6, steady.maxAbs * 1e6, steady.count))
        }
        if impaired, let st {
            c.check(st.lost == 0 && st.resent > 0, "all simulated losses recovered by resend (resent \(st.resent), requested \(st.resendRequested), reordered \(st.reordered), lost \(st.lost))")
            let expected = (1 + 80e-6) * (1 + wallPPM * 1e-6) * 1e6 - 1e6
            // Over 18 runs the estimate was within 3.6 ppm of the truth (hull slopes over ≤ 90 s
            // of Exp(3 ms)-jittered samples).
            c.check(abs(st.clockDriftPPM - expected) < 5, String(format: "clock drift estimate %.2f ppm (simulated +80 on top of the real %+.2f → %.2f; bound ±5 ppm)", st.clockDriftPPM, wallPPM, expected))
            c.check(abs(st.mappingFPS / 44_100 - 1) < 20e-6, String(format: "mapping rate stays truthful: %.4f fps (%+.2f ppm)", st.mappingFPS, (st.mappingFPS / 44_100 - 1) * 1e6))
        }
        if seconds > 60 {
            report.lines.append("wall-vs-host clock moved \(us(wallDrift.maxAbs)) during the run (NTP slewing of the realtime clock bounds the reference)")
        }
    } else { c.check(false, "a sink was created") }
    if let st { report.lines.append("receiver: " + st.summary) }
    reports.append(report)
}

/// Resolves a service with Apple's own mDNS stack (the one the AirPlay pickers use).
func resolveWithDNSSD(_ name: String) -> (port: UInt16, txt: [String: String])? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/dns-sd")
    p.arguments = ["-L", name, "_raop._tcp", "local"]
    let out = Pipe()
    p.standardOutput = out
    do { try p.run() } catch { return nil }
    Thread.sleep(forTimeInterval: 2.5)
    p.terminate()
    p.waitUntilExit()
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    var port: UInt16?
    var txt: [String: String] = [:]
    var lines = text.components(separatedBy: "\n").makeIterator()
    while let l = lines.next() {
        if let r = l.range(of: "can be reached at "), port == nil {
            let rest = l[r.upperBound...]
            if let colon = rest.firstIndex(of: ":") {
                port = UInt16(rest[rest.index(after: colon)...].prefix { $0.isNumber })
                if let t = lines.next() {
                    for kv in t.split(separator: " ") {
                        let parts = kv.split(separator: "=", maxSplits: 1)
                        if parts.count == 2 { txt[String(parts[0])] = String(parts[1]) }
                    }
                }
            }
        }
    }
    return port.map { ($0, txt) }
}

// MARK: - Entry

func runSelfTest() -> Int32 {
    let c = Checks()
    let only = Set((option("--only") ?? "unit,sender,ipv6,policy,quirks,pyatv,pyatv-password,impaired").split(separator: ",").map(String.init))
    let python = option("--python") ?? ProcessInfo.processInfo.environment["RECEIVER_PROBE_PYTHON"] ?? "/usr/bin/python3"
    let longSeconds = Double(option("--long") ?? "0") ?? 0
    Log.minimumLevel = flag("--verbose") ? .debug : .warn

    if only.contains("unit") { runUnitTests(c) }
    if only.contains("sender") { scenarioSender(c) }
    if only.contains("ipv6") { scenarioIPv6(c) }
    if only.contains("policy") { scenarioPolicy(c) }
    if only.contains("quirks") { scenarioQuirks(c) }
    if only.contains("pyatv") { scenarioPyATV(c, python: python, impaired: false, seconds: 20, label: "pyatv", scan: true) }
    if only.contains("pyatv-password") { scenarioPyATV(c, python: python, impaired: false, seconds: 8, label: "pyatv-password", scan: false, password: "pa55") }
    if only.contains("impaired") { scenarioPyATV(c, python: python, impaired: true, seconds: 90, label: "pyatv-impaired", scan: false) }
    if longSeconds > 0 { scenarioPyATV(c, python: python, impaired: false, seconds: longSeconds, label: "pyatv-long", scan: false) }

    print("\n==== measurements ====")
    for r in reports {
        print("• \(r.name)")
        for l in r.lines { print("    \(l)") }
    }
    print(c.failures.isEmpty ? "\nALL \(c.passed) CHECKS PASSED" : "\n\(c.failures.count) FAILURE(S):\n  " + c.failures.joined(separator: "\n  "))
    Log.flush()
    return c.failures.isEmpty ? 0 : 1
}
