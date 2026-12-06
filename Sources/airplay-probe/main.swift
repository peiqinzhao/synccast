import AirPlayKit
import Darwin
import Foundation
import SyncCastCore

// airplay-probe — headless proof for AirPlayKit. Exit code 0 = every assertion passed.
//
//   --selftest                     offline checks (codec framing, cipher, timing arithmetic, classification)
//   --browse [--seconds 5]         Bonjour discovery with classification
//   --shairport [--seconds 44]     full scenario against a spawned shairport-sync (silent stdout backend)
//   --delay-sweep                  lowest workable presentation delay against shairport-sync
//   --multi                        two sinks (plain + encrypted) on one timeline → two shairport-sync instances
//   --failover                     receiver crash → reconnect → permanent loss → .failed; password errors
//   --stream <name|id|host:port>   short, quiet session against a real receiver (tone ≤ −40 dBFS, volume ≈ −30 dB)
//   --ap2-transient <name|id>      AirPlay 2: GET /info + transient pair-setup attempt only (approved test receivers)
//   --ap2 <name|id> [--seconds 35] [--dialog] [--pairing-store <file>] [--plain]
//                                  AirPlay 2 session: digital silence, muted volume; pairs (one code dialog
//                                  at most, only with --dialog) or verifies the stored pairing; prints results
//   --ap2-oracle --python <py>     AirPlay 2 sender vs pyatv's accessory-side pairing + HAP channel (loopback)
// Common: --encrypt  --uncompressed  --password <pw>  --workdir <dir>  --shairport-path <exe>  --verbose

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
func flag(_ name: String) -> Bool { arguments.contains(name) }
func value(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}
Log.alsoPrintToStderr = flag("--verbose")

let workdir = URL(fileURLWithPath: value("--workdir") ?? (NSTemporaryDirectory() + "synccast-airplay-probe"))
let shairportPath = value("--shairport-path") ?? "/opt/homebrew/opt/shairport-sync/bin/shairport-sync"

/// Real receivers the AirPlay 2 modes may connect to (user-approved test peers, digital silence
/// at muted volume only) and how many pairing-code dialogs each may cost. Never in the source:
/// read from an untracked local file or the environment — see `ApprovedTestDevices`. Without
/// it, the AirPlay 2 modes refuse every real device. The classic `--stream` mode never streams
/// to these either.
let approvedDevices = ApprovedTestDevices.load()
let protectedIDs: Set<String> = Set(approvedDevices.keys)
let airPlay2TestIDs: Set<String> = Set(approvedDevices.keys)

/// `~/Library/Application Support/SyncCast/airplay-probe-approved.json`:
///     {"approved": {"0123456789AB": {"maxDialogs": 3}, "ABCDEF012345": {"maxDialogs": 2}}}
/// (keys: the 12-hex device ids `--browse` prints), or the environment variable
/// `SYNCCAST_AP2_APPROVED="0123456789AB:3,ABCDEF012345:2"` (id:maxDialogs), which takes precedence.
enum ApprovedTestDevices {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SyncCast/airplay-probe-approved.json")
    }

    static func load() -> [String: Int] {
        if let env = ProcessInfo.processInfo.environment["SYNCCAST_AP2_APPROVED"], !env.isEmpty {
            var out: [String: Int] = [:]
            for item in env.split(separator: ",") {
                let parts = item.split(separator: ":")
                guard let id = parts.first?.trimmingCharacters(in: .whitespaces).uppercased(), id.count == 12 else { continue }
                out[id] = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            }
            return out
        }
        struct File: Decodable { struct Entry: Decodable { var maxDialogs: Int? }; var approved: [String: Entry] }
        guard let data = try? Data(contentsOf: fileURL), let f = try? JSONDecoder().decode(File.self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: f.approved.map { ($0.key.uppercased(), $0.value.maxDialogs ?? 0) })
    }
}

var sinkOptions = AirPlaySinkOptions()
if flag("--encrypt") { sinkOptions.encryption = .rsa }
if flag("--uncompressed") { sinkOptions.codec = .alacUncompressed }
if flag("--pcm") { sinkOptions.codec = .pcm }
if let r = value("--first-rtp") { sinkOptions.initialRTPTime = UInt32(r) }

func browse(seconds: Double, quiet: Bool = false) -> [AirPlayDevice] {
    let browser = AirPlayBrowser()
    browser.start()
    pumpMain(for: seconds)
    let list = browser.devices
    browser.stop()
    if !quiet {
        print("Discovered \(list.count) AirPlay receiver(s):")
        for d in list {
            print("  \(d.name)  [\(d.id)]  \(d.hostName):\(d.port)")
            print("      \(d.classification) · kind \(d.kind.rawValue) · model \(d.model ?? "-") · thisMac \(d.isThisMac)"
                  + " · AirPlay2 \(d.isAirPlay2) · classic \(d.supportsClassicRAOP) · password \(d.requiresPassword)")
            print("      et=\(d.encryptionTypes) cn=\(d.codecs) features=0x\(String(d.features, radix: 16)) · UI: \"\(d.detail)\"")
            print("      AirPlay 2 audio \(d.supportsAirPlay2Audio) · pairing \(d.airPlay2Pairing.rawValue) · sf=0x\(String(d.statusFlags, radix: 16))"
                  + " · _airplay port \(d.airplayPort.map(String.init) ?? "-")")
            print("      addresses (mDNS, all interfaces): \(d.networkAddresses.isEmpty ? "-" : d.networkAddresses.joined(separator: ", "))")
        }
    }
    return list
}

func findDevice(_ target: String) -> AirPlayDevice? {
    if let colon = target.lastIndex(of: ":"), let port = Int(target[target.index(after: colon)...]) {
        return AirPlayDevice.manual(host: String(target[..<colon]), port: port)
    }
    let list = browse(seconds: 4, quiet: true)
    return list.first { $0.id.caseInsensitiveCompare(target) == .orderedSame }
        ?? list.first { $0.name.caseInsensitiveCompare(target) == .orderedSame }
}

// MARK: - shairport-sync scenario

func epochNsToHost(_ ns: UInt64) -> Double {
    Double(Int64(bitPattern: ns) - 2_208_988_800 * 1_000_000_000) / 1e9
}

func analyseShairport(_ run: StreamRun, _ harness: ShairportHarness, _ checks: Checks, phases: [(t: Double, name: String)]) {
    print("Receiver (shairport-sync) — anchors derived from our sync packets")
    let anchors = harness.anchors
    var matched = 0, kOK = 0
    var worst = 0.0
    var adjustments: [Double] = []
    for a in anchors {
        guard let s = run.syncLog.last(where: { $0.anchorRTP == a.rtp }) else { continue }
        matched += 1
        let err = epochNsToHost(a.networkTimeNs) - (s.audibleAt - run.sink.timingProfile.outputLatency)
        worst = max(worst, abs(err))
        if s.rtpLessLatency &- a.rtp == UInt32(run.sink.timingProfile.renderOffsetFrames) { kOK += 1 }
        if let adj = a.frameAdjustment { adjustments.append(adj) }
    }
    checks.info("anchors logged \(anchors.count), matched to sent sync packets \(matched)")
    checks.check(matched > 0 && matched >= anchors.count - 2, "receiver anchors correspond to our sync packets")
    checks.check(matched > 0 && kOK == matched, "receiver anchored frame rtlt − 11025 (K applied as modelled) in \(kOK)/\(matched)")
    checks.check(matched > 0 && worst < 1e-6, String(format: "receiver anchor time = intended audible time of that frame (worst %.0f ns)", worst * 1e9))
    if !adjustments.isEmpty {
        let s = Summary(adjustments.filter { abs($0) < 1000 })
        checks.info(String(format: "frame adjustment per sync (receiver's view of drift vs nominal 44100): mean %+.2f frames, range %+.1f…%+.1f",
                           s.mean, s.min, s.max))
    }

    print("Receiver output — PCM released by shairport-sync, timestamped on arrival in this process")
    let pcm = harness.pcm
    checks.info("frames \(pcm.totalFrames): pattern \(pcm.patternFrames), silent \(pcm.silentFrames), invalid \(pcm.invalidFrames), "
                + "lost-packet dropouts \(pcm.dropoutFrames), stall gaps bridged with silence \(pcm.bridgedGapFrames), "
                + "sequence discontinuities (re-anchors) \(pcm.discontinuities)")
    checks.check(pcm.patternFrames > 44_100 * 5, "decoded audio received")
    checks.check(pcm.invalidFrames == 0, "every decoded frame bit-exact (no frame that is neither silence nor a valid pattern frame)")
    checks.check(pcm.dropoutFrames == 0, "no audio lost (withheld packets recovered by resends)")

    // Timing: shairport writes a packet to a no-delay backend `releaseLead` before it is due
    // (frame time per its anchor); its player wakes on packet arrival (every 8 ms) so the write
    // lags that instant by 0…8 ms. We compare (arrival + releaseLead) with the intended instant.
    let chunks = harness.chunks
    var errorsByPhase = [[Double]](repeating: [], count: phases.count + 1)
    var all: [Double] = []
    for c in chunks {
        guard let a = run.intendedAudibleTime(frame: c.frame, near: c.readAt + harness.releaseLead) else { continue }
        let e = c.readAt + harness.releaseLead - a
        let idx = phases.lastIndex { $0.t <= c.readAt }.map { $0 + 1 } ?? 0
        errorsByPhase[idx].append(e)
        all.append(e)
    }
    checks.info(Summary(all).ms("receiver due time (pipe arrival + \(harness.releaseLead) s) − intended audible time, all"))
    for (i, errs) in errorsByPhase.enumerated() where !errs.isEmpty {
        let name = i == 0 ? "start" : phases[i - 1].name
        checks.info("  " + Summary(errs).ms("after '\(name)'"))
    }
    // Bracketing: the player wakes when a packet arrives; a packet released at wake w was not yet
    // due at the previous wake w′ (previous packet arrival) and is due at w. So the receiver's due
    // time for the chunk's first frame lies in (send time of the packet before, arrival]. The
    // systematic offset δ between the receiver's schedule and ours must satisfy, for every chunk,
    //   prevSend − ourDue < δ ≤ readAt − ourDue.
    let sends = run.packetLog.map(\.sentAt).sorted()
    var lows: [Double] = [], highs: [Double] = []
    var csv = "readAt,frame,prevSendMinusDue_ms,sendMinusDue_ms,readMinusDue_ms\n"
    for c in chunks {
        guard let a = run.intendedAudibleTime(frame: c.frame, near: c.readAt + harness.releaseLead) else { continue }
        let due = a - harness.releaseLead
        var lo = 0, hi = sends.count
        while lo < hi { let mid = (lo + hi) / 2; if sends[mid] <= c.readAt { lo = mid + 1 } else { hi = mid } }
        let k = lo - 1
        guard k >= 1, c.readAt - sends[k] < 0.004, sends[k] - sends[k - 1] < 0.012 else { continue }
        lows.append(sends[k - 1] - due)
        highs.append(c.readAt - due)
        csv += String(format: "%.6f,%d,%.6f,%.6f,%.6f\n", c.readAt, c.frame, (sends[k - 1] - due) * 1e3, (sends[k] - due) * 1e3, (c.readAt - due) * 1e3)
    }
    try? csv.write(to: workdir.appendingPathComponent("bracket.csv"), atomically: true, encoding: .utf8)
    if lows.count > 50 {
        let l = Summary(lows), h = Summary(highs)
        let lower = lows.sorted()[Int(Double(lows.count - 1) * 0.99)]
        let upper = highs.sorted()[Int(Double(highs.count - 1) * 0.01)]
        checks.info(String(format: "bracketing over %d steady-state chunks: receiver schedule − ours ∈ (%+.3f, %+.3f] ms (p99/p1); strict (%+.3f, %+.3f] ms",
                           lows.count, lower * 1e3, upper * 1e3, l.max * 1e3, h.min * 1e3))
        checks.check(lower < upper && lower > -0.003 && upper < 0.003,
                     "receiver's schedule matches the intended instants within the bracket (|δ| < 3 ms)")
    }
    let s = Summary(highs)
    checks.info(s.ms("steady state (a packet arrived < 4 ms before the release)"))
    checks.check(s.n > 100 && s.p50 > -0.002 && s.p50 < 0.010 && s.p95 < 0.012 && s.p05 > -0.003,
                 "frames released at their intended instants (steady-state median within 0…10 ms; wake-up granularity 8 ms)")

    print("Receiver statistics / diagnostics")
    let maxima = harness.statisticsMaxima()
    if !maxima.isEmpty {
        checks.info("receiver counters (max over its statistics lines): " + maxima.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        checks.check((maxima["Missing"] ?? 0) == 0 && (maxima["Too Late"] ?? 0) == 0,
                     "receiver reports no missing and no too-late packets")
        if let fps = maxima["Nominal FPS"] {
            checks.info(String(format: "receiver's measured source rate (Nominal FPS) %.2f vs true %.2f frames/s", fps, run.source.trueRate))
        }
    }
    let st = harness.statistics
    if let h = st.header { checks.info(h) }
    for l in st.lines.suffix(4) { checks.info(l) }
    for l in harness.latencyLines.suffix(4) { checks.info(l) }
    for l in harness.leadTimes.suffix(6) { checks.info(l) }
    for l in harness.notable.suffix(12) { checks.info(l) }
    checks.info("full receiver log: \(harness.logURL.path)")
}

func shairportScenario(duration: Double) -> Int32 {
    let checks = Checks()
    let password = value("--password")
    let harness = ShairportHarness(executable: shairportPath, workdir: workdir, password: password)
    do { try harness.start() } catch { print("cannot start shairport-sync: \(error)"); return 2 }
    defer { harness.stop() }
    print("shairport-sync listening on :\(harness.port) (stdout backend → this process)")

    // Discovery + classification of the reference receiver itself.
    let found = browse(seconds: 3, quiet: true).first { $0.name == harness.name }
    checks.check(found != nil, "reference receiver discovered via Bonjour (\(found?.classification ?? "not found"))")
    let device = found ?? AirPlayDevice.manual(host: "127.0.0.1", port: harness.port, name: harness.name)
    if let found { checks.check(found.kind == .shairportSync && found.supportsClassicRAOP && found.isThisMac,
                                "classified as shairport-sync, classic RAOP, on this Mac") }

    let ppm = 73.0
    let run = StreamRun(device: device, password: password, signal: .pattern, ppm: ppm, delay: 2.0, options: sinkOptions)
    print(String(format: "Synthetic source at %.3f frames/s (%+.0f ppm), pattern signal; presentation delay 2.0 s", run.source.trueRate, ppm))
    // The sink starts before the source: no mapping yet → it must stream silence and stay connected.
    run.mark("start sink (no source yet)")
    do { try run.startSink() } catch {
        checks.check(false, "session start: \(error)")
        return 1
    }
    let sink = run.sink, context = run.context, source = run.source, timeline = run.timeline
    let s = duration / 44
    var events: [ScenarioEvent] = [
        ScenarioEvent(at: 2 * s, name: "source starts") { source.start() },
        ScenarioEvent(at: 5 * s, name: "volume slider drag (20 steps in 1 s)") {
            for i in 0..<20 {
                DispatchQueue.global().asyncAfter(deadline: .now() + Double(i) * 0.05) { sink.volume = 0.3 + Float(i) * 0.02 }
            }
        },
        ScenarioEvent(at: 8 * s, name: "presentationDelay 2.0 → 2.5 s") { context.presentationDelay = 2.5 },
        ScenarioEvent(at: 12 * s, name: "syncOffset +50 ms") { sink.syncOffset = 0.050 },
        ScenarioEvent(at: 16 * s, name: "capture stall 2.5 s (late-fill silence, timeline bridges the gap)") { source.stall(2.5) },
        ScenarioEvent(at: 21 * s, name: "source silent 2 s") { source.silence(2) },
        ScenarioEvent(at: 24 * s, name: "packet loss: withhold 4 packets") { sink.simulatePacketLoss(count: 4) },
        ScenarioEvent(at: 25.5 * s, name: "packet loss: withhold 1 packet") { sink.simulatePacketLoss(count: 1) },
        ScenarioEvent(at: 28 * s, name: "syncOffset +0.5 ms (absorbed), delay 2.5 → 2.0 s") {
            sink.syncOffset = 0.0005; context.presentationDelay = 2.0
        },
        ScenarioEvent(at: 31 * s, name: "source replaced (stop, timeline.reset, restart 0.5 s later)") {
            source.stop(); timeline.reset()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { source.start() }
        },
    ]
    events.append(ScenarioEvent(at: 35 * s, name: "stop") { run.stopSink() })
    events.append(ScenarioEvent(at: 36.5 * s, name: "start again") {
        do { try run.startSink() } catch { checks.check(false, "restart: \(error)") }
    })
    // Sweep the send phase over one packet interval (timing truth unchanged) so the receiver's
    // packet-arrival wake-ups sample every phase of its schedule — see the bracketing analysis.
    events.append(ScenarioEvent(at: 38 * s, name: "send-phase sweep (sendSlack 40 → 48 ms over 4 s)") {
        for i in 0...80 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.05) {
                AirPlayTuning.sendSlack = 0.040 + 0.008 * Double(i) / 80
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { AirPlayTuning.sendSlack = 0.040 }
    })
    run.run(events: events, duration: 43 * s)
    run.mark("stop")
    run.stopSink()
    run.source.stop()
    pumpMain(for: 0.5)

    printStreamTotals(run, checks, expectLoss: true)
    // Start, delay change, offset change, delay change back, source replacement. The capture
    // stall is bridged by the timeline (mapping kept), so it must NOT re-anchor.
    checks.check(run.totals.reanchors == 5, "timeline start, delay, offset and source changes re-anchored; the capture stall did not (\(run.totals.reanchors))")
    checks.check(run.totals.lateFillPackets > 0 && run.states.filter({ $0.1 == .playing }).count == 2,
                 "capture stall bridged with silence (\(run.totals.lateFillPackets) late-filled packets) without dropping the session")
    checks.check(run.sink.volumeCommandsSent >= 3 && run.sink.volumeCommandsSent <= 14,
                 "volume updates rate-limited (\(run.sink.volumeCommandsSent) SET_PARAMETER for 20 slider moves + 2 initial)")
    let phases = run.executed.map { (t: $0.t, name: $0.name) }
    harness.stop()
    analyseShairport(run, harness, checks, phases: phases)
    print(checks.failures == 0 ? "PASS" : "FAILED: \(checks.failures) check(s)")
    return checks.failures == 0 ? 0 : 1
}

// MARK: - Several speakers on one timeline

func multiReceiverTest() -> Int32 {
    let checks = Checks()
    let harnesses = [ShairportHarness(executable: shairportPath, workdir: workdir, port: 5123, name: "SyncCast-Test-SPS-A"),
                     ShairportHarness(executable: shairportPath, workdir: workdir, port: 5133, name: "SyncCast-Test-SPS-B")]
    for h in harnesses {
        do { try h.start() } catch { print("cannot start shairport-sync: \(error)"); harnesses.forEach { $0.stop() }; return 2 }
    }
    defer { harnesses.forEach { $0.stop() } }
    let timeline = AudioTimeline(sampleRate: 44_100)
    let context = PlaybackContext(timeline: timeline, presentationDelay: 2.0)
    let source = SyntheticSource(timeline: timeline, signal: .pattern, ppm: 73)
    var opts = [sinkOptions, sinkOptions]
    opts[1].encryption = .rsa          // one plain, one encrypted session
    opts[1].codec = .alacUncompressed
    let runs = zip(harnesses, opts).map { h, o in
        StreamRun(device: AirPlayDevice.manual(host: "127.0.0.1", port: h.port, name: h.name), password: nil,
                  options: o, context: context, source: source)
    }
    source.start()
    pumpMain(for: 0.5)
    for r in runs { do { try r.startSink() } catch { checks.check(false, "start \(r.device.name): \(error)") } }
    runs[1].sink.syncOffset = 0   // both at the same target
    runs[0].run(events: [
        ScenarioEvent(at: 6, name: "presentationDelay 2.0 → 2.3 s (both re-anchor)") { context.presentationDelay = 2.3 },
    ], duration: 14)
    for r in runs { r.stopSink() }
    source.stop()
    pumpMain(for: 0.3)
    harnesses.forEach { $0.stop() }

    var releaseByFrame: [[Int64: Double]] = [[:], [:]]
    for (i, (r, h)) in zip(runs, harnesses).enumerated() {
        print("Speaker \(r.device.name): \(r.sink.descriptor.detail)")
        var lows: [Double] = [], highs: [Double] = []
        let sends = r.packetLog.map(\.sentAt).sorted()
        for c in h.chunks {
            guard let a = r.intendedAudibleTime(frame: c.frame, near: c.readAt + h.releaseLead) else { continue }
            releaseByFrame[i][c.frame] = c.readAt
            let due = a - h.releaseLead
            var lo = 0, hi = sends.count
            while lo < hi { let mid = (lo + hi) / 2; if sends[mid] <= c.readAt { lo = mid + 1 } else { hi = mid } }
            let k = lo - 1
            guard k >= 1, c.readAt - sends[k] < 0.004, sends[k] - sends[k - 1] < 0.012 else { continue }
            lows.append(sends[k - 1] - due); highs.append(c.readAt - due)
        }
        let pcm = h.pcm
        checks.check(pcm.invalidFrames == 0 && pcm.patternFrames > 44_100 * 5,
                     "\(r.device.name): \(pcm.patternFrames) frames bit-exact, \(pcm.dropoutFrames) lost")
        checks.info(Summary(highs).ms("release − intended (steady state)"))
        if lows.count > 50 {
            let lower = lows.sorted()[Int(Double(lows.count - 1) * 0.99)]
            let upper = highs.sorted()[Int(Double(highs.count - 1) * 0.01)]
            checks.info(String(format: "bracket: receiver schedule − ours ∈ (%+.3f, %+.3f] ms", lower * 1e3, upper * 1e3))
        }
    }
    // Same frame, two receivers, one clock: B's release of the frame starting each of its chunks
    // vs A's release of that frame (A's chunk containing it, advanced at 44.1 kHz).
    let aChunks = releaseByFrame[0].sorted { $0.key < $1.key }
    var diffs: [Double] = []
    for (fB, tB) in releaseByFrame[1] {
        var lo = 0, hi = aChunks.count
        while lo < hi { let mid = (lo + hi) / 2; if aChunks[mid].key <= fB { lo = mid + 1 } else { hi = mid } }
        guard lo >= 1 else { continue }
        let (fA, tA) = aChunks[lo - 1]
        guard fB - fA < 352 else { continue }
        diffs.append(tB - (tA + Double(fB - fA) / 44_100))
    }
    let d = Summary(diffs)
    checks.info(d.ms("same frame released by B − by A"))
    checks.check(d.n > 200 && abs(d.p50) < 0.009, "both receivers release identical frames at the same instant (median within one 8 ms wake-up)")
    print(checks.failures == 0 ? "PASS" : "FAILED: \(checks.failures) check(s)")
    return checks.failures == 0 ? 0 : 1
}

// MARK: - Delay sweep

func delaySweep() -> Int32 {
    let harness = ShairportHarness(executable: shairportPath, workdir: workdir)
    do { try harness.start() } catch { print("cannot start shairport-sync: \(error)"); return 2 }
    defer { harness.stop() }
    let device = AirPlayDevice.manual(host: "127.0.0.1", port: harness.port, name: harness.name)
    let delays = (value("--delays") ?? "2.0,1.0,0.5,0.3,0.25,0.2,0.15").split(separator: ",").compactMap { Double($0) }
    let seconds = Double(value("--seconds") ?? "12") ?? 12
    print("requiredDelay → presentationDelay = requiredDelay + 60 ms (the engine's capture allowance); \(Int(seconds)) s per step;")
    print("2 + 2 packets withheld at 4 s and 7 s (must be recovered by resends). shairport-sync counters are its own.")
    print("required  sendAhead  late-fill  dropout  discont  release−target med/p95/max ms   tx: req pkts resent too-late lost | rx: Missing Late TooLate ResendReqs MinBuffers  warnings")
    var failures = 0
    for d in delays {
        harness.resetCollected()
        let run = StreamRun(device: device, password: nil, signal: .pattern, ppm: 73, delay: d + 0.06, options: sinkOptions)
        run.source.start()
        pumpMain(for: 0.3)
        do { try run.startSink() } catch { print("  \(d): start failed \(error)"); run.source.stop(); continue }
        let sink = run.sink
        run.run(events: [
            ScenarioEvent(at: 4, name: "withhold 2") { sink.simulatePacketLoss(count: 2) },
            ScenarioEvent(at: 7, name: "withhold 2") { sink.simulatePacketLoss(count: 2) },
        ], duration: seconds)
        let st = sink.streamStatistics ?? AirPlayStreamStatistics()
        run.stopSink()
        run.source.stop()
        pumpMain(for: 0.5)
        let lead = harness.releaseLead
        let errs = harness.chunks.compactMap { c in
            run.intendedAudibleTime(frame: c.frame, near: c.readAt + lead).map { c.readAt + lead - $0 }
        }
        let e = Summary(errs)
        let pcm = harness.pcm
        let mx = harness.statisticsMaxima(), mn = harness.statisticsMinima()
        let warnings = harness.notable.filter { $0.lowercased().contains("underrun") || $0.contains("rror") || $0.lowercased().contains("too late") }
        func v(_ k: String, _ m: [String: Double]) -> String { m[k].map { String(format: "%.0f", $0) } ?? "-" }
        print(String(format: "%5.2f s   %5.0f ms  %8d  %7d  %7d   %+7.2f / %+7.2f / %+7.2f        %4d %4d %5d %8d %4d | %7@ %4@ %7@ %10@ %10@  %d",
                     d, st.sendAhead * 1000, st.lateFillPackets, pcm.dropoutFrames, pcm.discontinuities,
                     e.p50 * 1e3, e.p95 * 1e3, e.max * 1e3, st.resendRequests, st.resendPacketsRequested, st.packetsResent,
                     st.resendsTooLate, st.resendMisses,
                     v("Missing", mx) as NSString, v("Late", mx) as NSString, v("Too Late", mx) as NSString,
                     v("Resend Reqs", mx) as NSString, v("Min Buffers", mn) as NSString, warnings.count))
        for w in warnings.prefix(3) { print("            shairport: \(w)") }
        let onTime = e.n > 50 && abs(e.p50) < 0.010 && pcm.invalidFrames == 0
        let recovered = pcm.dropoutFrames == 0 && (mx["Missing"] ?? 0) == 0 && (mx["Too Late"] ?? 0) == 0 && st.packetsResent >= 4
        let verdict = onTime && recovered ? "clean: on time, every withheld packet recovered"
            : onTime ? "on time, but withheld packets NOT recovered (receiver did not ask) — gaps on any loss"
            : "receiver plays LATE / runs dry"
        // shairport-sync's own floor for loss recovery is 0.5 s (measured); below that this is a finding, not a failure.
        if d >= 0.5 && !(onTime && recovered) { failures += 1 }
        print("            → \(verdict)")
    }
    print(failures == 0 ? "PASS (every step at ≥ 0.5 s clean; lower steps reported)" : "FAILED: \(failures) step(s) at ≥ 0.5 s not clean")
    return failures == 0 ? 0 : 1
}

// MARK: - Failure handling

func waitForState(_ run: StreamRun, timeout: Double, _ pred: (SinkState) -> Bool) -> Double? {
    let t0 = HostClock.now()
    while HostClock.now() - t0 < timeout {
        if pred(run.sink.state) { return HostClock.now() - t0 }
        pumpMain(for: 0.01)
    }
    return nil
}

func failoverTest() -> Int32 {
    let checks = Checks()
    var harness = ShairportHarness(executable: shairportPath, workdir: workdir)
    do { try harness.start() } catch { print("cannot start shairport-sync: \(error)"); return 2 }
    let device = AirPlayDevice.manual(host: "127.0.0.1", port: harness.port, name: harness.name)
    let run = StreamRun(device: device, password: nil, signal: .pattern, ppm: 0, delay: 2.0, options: sinkOptions)
    run.source.start()
    pumpMain(for: 0.3)
    do { try run.startSink() } catch { checks.check(false, "start: \(error)"); harness.stop(); return 1 }
    pumpMain(for: 3)
    run.mark("receiver killed (SIGKILL)")
    harness.kill()
    let detect = waitForState(run, timeout: 5) { $0 != .playing }
    checks.check(detect != nil, String(format: "loss of the receiver detected after %.2f s → %@", detect ?? -1, "\(run.sink.state)"))
    pumpMain(for: 1.0)
    run.mark("receiver restarted")
    harness = ShairportHarness(executable: shairportPath, workdir: workdir)
    do { try harness.start() } catch { checks.check(false, "restart receiver: \(error)") }
    let back = waitForState(run, timeout: 12) { $0 == .playing }
    checks.check(back != nil, String(format: "sink reconnected by itself %.2f s after the receiver came back", back ?? -1))
    pumpMain(for: 3)
    checks.check(harness.pcm.patternFrames > 44_100, "audio flows again after reconnect (\(harness.pcm.patternFrames) frames)")
    run.mark("receiver killed for good")
    harness.kill()
    let failed = waitForState(run, timeout: 25) { if case .failed = $0 { return true } else { return false } }
    checks.check(failed != nil, String(format: "after reconnect attempts the sink reports %@ (%.1f s)", "\(run.sink.state)", failed ?? -1))
    run.stopSink()
    checks.check(run.sink.state == .idle, "stop() after failure leaves the sink idle")
    run.source.stop()
    checks.info("states: " + run.states.map { String(format: "%.2fs %@", $0.0, "\($0.1)") }.joined(separator: " → "))

    // Password handling.
    let locked = ShairportHarness(executable: shairportPath, workdir: workdir, password: "right")
    do { try locked.start() } catch { print("cannot start shairport-sync: \(error)"); return 2 }
    defer { locked.stop() }
    for (pw, expected) in [("wrong", SinkError.authenticationFailed), (nil, SinkError.authenticationRequired)] as [(String?, SinkError)] {
        let expect = expected.errorDescription ?? ""
        let r = StreamRun(device: device, password: pw, signal: .pattern, ppm: 0, delay: 2.0, options: sinkOptions)
        r.source.start()
        pumpMain(for: 0.2)
        var thrown = ""
        do { try r.startSink() } catch { thrown = (error as? SinkError)?.errorDescription ?? "untyped: \(error)" }
        pumpMain(for: 1.5)
        checks.check(thrown == expect && r.sink.state == .failed(expect) && (r.sink.lastError as? SinkError) == expected,
                     "password \(pw ?? "none") → start throws '\(thrown)', state \(r.sink.state), no retry loop")
        r.stopSink()
        r.source.stop()
    }
    print(checks.failures == 0 ? "PASS" : "FAILED: \(checks.failures) check(s)")
    return checks.failures == 0 ? 0 : 1
}

// MARK: - Real receiver (quiet)

func streamToDevice(_ target: String) -> Int32 {
    let checks = Checks()
    guard let device = findDevice(target) else { print("receiver '\(target)' not found"); return 2 }
    guard !protectedIDs.contains(device.id) else {
        print("refusing: \(device.name) [\(device.id)] is not ours to stream to"); return 2
    }
    guard device.supportsClassicRAOP else {
        print("refusing: \(device.name) is \(device.classification)"); return 2
    }
    let duration = min(Double(value("--seconds") ?? "6") ?? 6, 10)
    print("Streaming to \(device.name) [\(device.id)] \(device.hostName):\(device.port) — \(device.classification)")
    print("Quiet test: 440 Hz tone at −40 dBFS, receiver volume ≈ −30 dB, \(Int(duration)) s")
    let delay = Double(value("--delay") ?? "2.0") ?? 2.0
    // --silent: digital silence (then any receiver volume is safe; used to test volume-dependent behaviour).
    let silent = flag("--silent")
    let run = StreamRun(device: device, password: value("--password"), signal: .tone(amplitude: silent ? 0 : 0.01), ppm: -41,
                        delay: delay, options: sinkOptions)
    run.sink.volume = silent ? Float(value("--volume") ?? "0.33") ?? 0.33 : 0.0001  // 0.0001 → −29.997 dB
    if let lead = value("--restart-lead").flatMap(Double.init) { run.sink.timingProfile.restartLead = lead }
    if let k = value("--k").flatMap(Int.init) { run.sink.timingProfile.renderOffsetFrames = k }
    run.source.start()
    pumpMain(for: 0.4)
    run.mark("start sink")
    do { try run.startSink() } catch {
        checks.check(false, "session start: \(error)")
        run.source.stop()
        return 1
    }
    let sink = run.sink, context = run.context
    let f = duration / 6
    run.run(events: flag("--plain") ? [] : [
        ScenarioEvent(at: 1.5 * f, name: "volume step (still ≈ −30 dB)") { sink.volume = 0.0002 },
        ScenarioEvent(at: 2.5 * f, name: "presentationDelay +0.25 s (FLUSH + re-anchor)") { context.presentationDelay = delay + 0.25 },
        ScenarioEvent(at: 3.5 * f, name: "packet loss: withhold 3 packets") { sink.simulatePacketLoss(count: 3) },
        ScenarioEvent(at: 4.5 * f, name: "syncOffset +20 ms") { sink.syncOffset = 0.020 },
    ], duration: duration)
    run.mark("stop")
    run.stopSink()
    run.source.stop()
    printStreamTotals(run, checks, expectLoss: false)
    checks.check(run.states.contains { $0.1 == .playing } && run.states.last?.1 == .idle, "connected, played, stopped cleanly")
    let t = run.totals
    checks.info("receiver resend requests during simulated loss: \(t.resendRequests) (resent \(t.packetsResent))")
    print(checks.failures == 0 ? "PASS" : "FAILED: \(checks.failures) check(s)")
    return checks.failures == 0 ? 0 : 1
}

// MARK: - AirPlay 2 (silent, muted; approved test receivers only)

func findAirPlay2TestDevice(_ target: String) -> AirPlayDevice? {
    let list = browse(seconds: 4, quiet: true)
    let matches = list.filter { $0.id.caseInsensitiveCompare(target) == .orderedSame || $0.name.caseInsensitiveCompare(target) == .orderedSame }
    print("browse: \(list.count) receiver(s), \(matches.count) match '\(target)'" + (matches.count > 1 ? " (NOT de-duplicated!)" : ""))
    guard let d = matches.first else { return nil }
    guard airPlay2TestIDs.contains(d.id) else {
        print("refusing: \(d.name) [\(d.id)] is not an approved AirPlay 2 test receiver"
              + (airPlay2TestIDs.isEmpty ? " (none configured: \(ApprovedTestDevices.fileURL.path) or SYNCCAST_AP2_APPROVED)" : ""))
        return nil
    }
    return d
}

func transientCheck(_ target: String) -> Int32 {
    guard let device = findAirPlay2TestDevice(target) else { return 2 }
    print("Transient pairing check against \(device.name) [\(device.id)] \(device.hostName):\(device.airPlay2ControlPort) — \(device.classification)")
    let report = AirPlay2Diagnostics.probeTransientPairing(device)
    for l in report.lines { print("  \(l)") }
    switch report.accepted {
    case true?: print("RESULT: transient pairing accepted (no code needed)")
    case false?: print("RESULT: transient pairing REFUSED — this receiver needs its on-screen code")
    case nil: print("RESULT: undetermined")
    }
    return report.accepted == nil ? 1 : 0
}

// MARK: - main

var code: Int32 = 0
if flag("--selftest") {
    print("AirPlayKit self-test")
    let failures = AirPlaySelfTest.run()
    print(failures == 0 ? "PASS" : "FAILED: \(failures)")
    code = failures == 0 ? 0 : 1
} else if flag("--browse") {
    let list = browse(seconds: Double(value("--seconds") ?? "5") ?? 5)
    code = list.isEmpty ? 1 : 0
} else if flag("--shairport") {
    code = shairportScenario(duration: Double(value("--seconds") ?? "44") ?? 44)
} else if flag("--multi") {
    code = multiReceiverTest()
} else if flag("--failover") {
    code = failoverTest()
} else if flag("--delay-sweep") {
    code = delaySweep()
} else if flag("--ap2-latency") {
    let checks = Checks()
    let delays = (value("--delays") ?? "2.0,1.0,0.5,0.3,0.25").split(separator: ",").compactMap { Double($0) }
    print("AirPlay 2 latency sweep against the in-process loopback receiver (self-consistency)")
    AirPlay2LoopbackTest.latencySweep(delays: delays, seconds: Double(value("--seconds") ?? "6") ?? 6, { checks.check($0, $1) }, { checks.info($0) })
    print(checks.failures == 0 ? "PASS" : "FAILED: \(checks.failures) check(s)")
    code = checks.failures == 0 ? 0 : 1
} else if flag("--ap2-oracle") {
    guard let py = value("--python") else { print("--ap2-oracle needs --python <pyatv venv python>"); exit(2) }
    code = airPlay2OracleTest(python: py)
} else if let target = value("--ap2") {
    code = airPlay2Live(target)
} else if let target = value("--ap2-transient") {
    code = transientCheck(target)
} else if let target = value("--stream") {
    code = streamToDevice(target)
} else {
    print("usage: airplay-probe --selftest | --browse | --shairport | --delay-sweep | --stream <name|id|host:port> | --ap2-transient <name|id> | --ap2 <name|id> [--dialog]")
    code = 2
}
Log.flush()
exit(code)
