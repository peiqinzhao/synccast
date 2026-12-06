import AppKit
import CaptureKit
import CoreAudio
import Foundation
import SyncCastCore

// capture-probe — exercises CaptureKit on the real system and prints measured numbers.
// System-audio / microphone capture needs TCC: run inside the signed bundle made by
// make-bundle.sh and launch with `open -n -W --stdout … --stderr … build/dev/CaptureProbe.app --args …`.

setvbuf(stdout, nil, _IOLBF, 0)
Log.alsoPrintToStderr = true

let usage = """
usage: capture-probe <mode> [options]
  --list                              apps (+audio state), audio processes, devices, authorization
  --auth [--request] [--wait S]       show TCC state; --request prompts (system audio + microphone)
  --selftest                          offline converter / gate checks
  --capture system|app:<bundleID>|input:<uid>
        [--seconds N] [--wav PATH] [--no-mute] [--clock tapOnly|outputDevice] [--clock-device UID]
        [--rebuild-every S] [--lose-device-at S] [--test-clock-wrapping UID --lose-clock-at S]
  --test system|app                   known-signal test: child tone+clicks, afplay tone, own tone
        [--no-mute] [--clock …] [--rebuild-every S] [--switch-device UID] [--duration S] [--silent] [--wav PATH]
  --test mute --loopback <uid>        verify muting through a loopback device's input (needs mic grant)
  --test input-sim                    .inputDevice path on a private virtual input: unplug / replug
  --test suppress [--device UID]      muting at the device (no microphone): suppressor, exclusion, mute original
  --test exclusion                    system-wide capture never includes SyncCast Satellite (stand-in child)
  --feedback-live [--host NAME]       read-only: Screen Sharing's audio processes, their peers, match against NAME
  --verify-all [--loopback UID]       run every test above in sequence and summarise (after the TCC grant)
  --make-bundle [OUT.app]             wrap this binary into signed build/dev/CaptureProbe.app
  --play …                            (internal) child signal player
"""

struct Args {
    private var list: [String]
    init(_ a: [String]) { list = a }
    func has(_ flag: String) -> Bool { list.contains(flag) }
    func value(_ flag: String) -> String? {
        guard let i = list.firstIndex(of: flag), i + 1 < list.count else { return nil }
        return list[i + 1]
    }
    func double(_ flag: String, _ def: Double) -> Double { value(flag).flatMap(Double.init) ?? def }
}

nonisolated(unsafe) var args = Args(Array(CommandLine.arguments.dropFirst()))

func out(_ s: String) { print(s) }
func dB(_ v: Float) -> String { v.isFinite ? String(format: "%.1f dBFS", v) : "-inf" }
func authString(_ a: CaptureAuthorization) -> String {
    switch a { case .authorized: return "authorized"; case .denied: return "denied"; case .undetermined: return "undetermined" }
}
func sleepSeconds(_ s: Double) { Thread.sleep(forTimeInterval: s) }

// MARK: - list / auth

func runList() -> Int32 {
    let t0 = HostClock.now()
    let apps = CaptureCatalog.runningApplications()
    let dt = HostClock.now() - t0
    out("== running applications (\(apps.count), enumerated in \(String(format: "%.1f", dt * 1000)) ms)")
    for a in apps {
        let owner = CaptureCatalog.audioOwner(ofBundleID: a.bundleID)
        out(String(format: "  %@ %-28@ %-50@ pid %6d%@", a.isPlayingAudio ? "♪" : " ", a.name as NSString, a.bundleID as NSString, a.pid,
                   owner != a.bundleID ? " → audio from \(owner)" : ""))
    }
    out("== Core Audio client processes")
    for p in CaptureCatalog.audioProcesses() {
        out(String(format: "  pid %6d out:%@ in:%@ %-36@ %-28@ → %@", p.pid, p.isRunningOutput ? "Y" : "-", p.isRunningInput ? "Y" : "-",
                   (p.bundleID.isEmpty ? "(no bundle id)" : p.bundleID) as NSString, p.executable as NSString,
                   p.attributedTo.joined(separator: ", ")))
    }
    out("== input devices")
    for d in CaptureCatalog.inputDevices() {
        out(String(format: "  %@ %-34@ %3d ch %6.0f Hz  uid=%@", d.isDefault ? "*" : " ", d.name as NSString, d.channelCount, d.nominalSampleRate, d.uid))
    }
    out("== output devices")
    let def = CA2.defaultOutput()
    for d in CA2.devices() where CA2.outputChannels(d) > 0 {
        out(String(format: "  %@ %-34@ %3d ch %6.0f Hz  uid=%@", d == def ? "*" : " ", CA2.name(d) as NSString, CA2.outputChannels(d), CA2.nominalRate(d), CA2.uid(d)))
    }
    out("== authorization (as seen by this process; bundle id \(Bundle.main.bundleIdentifier ?? "none — attributed to the terminal"))")
    out("  system audio: \(authString(CaptureAuthorization.systemAudioStatus()))   microphone: \(authString(CaptureAuthorization.microphoneStatus()))")
    return 0
}

func runAuth() -> Int32 {
    out("bundle id: \(Bundle.main.bundleIdentifier ?? "none")")
    out("system audio: \(authString(CaptureAuthorization.systemAudioStatus()))   microphone: \(authString(CaptureAuthorization.microphoneStatus()))")
    guard args.has("--request") else { return 0 }
    let wait = args.double("--wait", 300)
    CaptureAuthorization.requestSystemAudio { r in print("requestSystemAudio → \(authString(r))") }
    if !args.has("--no-mic") {
        CaptureAuthorization.requestMicrophone { r in print("requestMicrophone → \(authString(r))") }
    }
    let t0 = HostClock.now()
    while HostClock.now() - t0 < wait {
        sleepSeconds(5)
        let s = CaptureAuthorization.systemAudioStatus(), m = CaptureAuthorization.microphoneStatus()
        out(String(format: "t=%3.0fs system audio: %@  microphone: %@", HostClock.now() - t0, authString(s), authString(m)))
        if s != .undetermined && (m != .undetermined || args.has("--no-mic")) { break }
    }
    return 0
}

// MARK: - capture

func parseSpec(_ s: String) -> CaptureSourceSpec? {
    if s == "system" { return .systemWide }
    if s.hasPrefix("app:") { return .application(bundleID: String(s.dropFirst(4))) }
    if s.hasPrefix("input:") { return .inputDevice(uid: String(s.dropFirst(6))) }
    return nil
}

final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ s: String) { lock.lock(); entries.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return entries }
}

func printStats(_ s: CaptureStatistics) {
    out("  graph: \(s.graph)")
    out(String(format: "  source counters: delivered %lld, synthesized silence %lld, gap fills %lld (%lld frames), trims %lld frames, discontinuities %lld, rebuilds %d",
               s.deliveredFrames, s.synthesizedFrames, s.gapFills, s.gapFillFrames, s.trimmedFrames, s.discontinuities, s.rebuilds))
    out(String(format: "  IO: %lld cycles, %lld input frames @ %.0f Hz × %d ch, buffer %d frames, sample-time gaps %lld, overloads %lld, max ts error within tol %.1f µs, signal seen: %@",
               s.ioCycles, s.inputFrames, s.nativeSampleRate, s.nativeChannels, s.ioBufferFrames, s.sampleTimeGaps, s.overloads,
               s.maxTimestampError * 1e6, s.hasSeenSignal ? "yes" : "NO (all zeros)"))
    out("  tapped / excluded pids: \(s.tappedPIDs)")
}

func makeSource(_ spec: CaptureSourceSpec, mute: Bool, states: StateLog) -> CaptureSource {
    let src = CaptureSource(spec: spec, muteOriginal: mute)
    if let c = args.value("--clock"), let mode = CaptureClockMode(rawValue: c) { src.clockMode = mode }
    src.clockDeviceUID = args.value("--clock-device")
    let t0 = HostClock.now()
    src.onStateChange = { st in states.add(String(format: "t=%.3f %@", HostClock.now() - t0, "\(st)")) }
    src.onFailure = { e in states.add("FAILURE: \(e)") }
    return src
}

func reportTiming(_ rec: Recorder) {
    for l in Analysis.timing(rec, skipSeconds: 0.5).lines { out("  " + l) }
    let lv = Analysis.levels(rec)
    out("  level: L peak \(dB(lv.left.peakDB)) rms \(dB(lv.left.rmsDB)); R peak \(dB(lv.right.peakDB)) rms \(dB(lv.right.rmsDB))")
}

/// Private aggregate wrapping one device, used as a disposable clock device to simulate a clock
/// device disappearing (destroyed mid-capture with --lose-clock-at).
func makeTestClockDevice(wrapping uid: String) -> (AudioObjectID, String)? {
    let aggUID = "app.synccast.probe.testclock.\(UUID().uuidString)"
    let dict: [String: Any] = [
        kAudioAggregateDeviceNameKey: "SyncCast Probe Test Clock",
        kAudioAggregateDeviceUIDKey: aggUID,
        kAudioAggregateDeviceIsPrivateKey: 1,
        kAudioAggregateDeviceMainSubDeviceKey: uid,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
    ]
    var id = AudioObjectID(0)
    let st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &id)
    guard st == noErr else { out("test clock device: create failed \(st)"); return nil }
    return (id, aggUID)
}

func runCapture(_ spec: CaptureSourceSpec) -> Int32 {
    let seconds = args.double("--seconds", 10)
    var testClock: (AudioObjectID, String)?
    if let wrap = args.value("--test-clock-wrapping") {
        testClock = makeTestClockDevice(wrapping: wrap)
        out("test clock device: \(testClock.map { "\($0.0) \($0.1)" } ?? "none")")
    }
    let mute = !args.has("--no-mute")
    let rec = Recorder(seconds: min(seconds + 3, 900))
    let states = StateLog()
    let src = makeSource(spec, mute: mute, states: states)
    if let tc = testClock { src.clockMode = .outputDevice; src.clockDeviceUID = tc.1 }
    out("capturing '\(src.displayName)' for \(seconds) s, mute original: \(mute), clock: \(src.clockMode.rawValue)")
    out("authorization: system audio \(authString(CaptureAuthorization.systemAudioStatus())), microphone \(authString(CaptureAuthorization.microphoneStatus()))")
    let tStart = HostClock.now()
    do { try src.start(deliver: rec.handler) } catch { out("start failed: \(error)"); return 2 }
    out(String(format: "start() returned after %.1f ms", (HostClock.now() - tStart) * 1000))
    let rebuildEvery = args.double("--rebuild-every", 0)
    var nextRebuild = tStart + rebuildEvery
    var loseAt = args.value("--lose-device-at").flatMap(Double.init).map { tStart + $0 }
    var loseClockAt = args.value("--lose-clock-at").flatMap(Double.init).map { tStart + $0 }
    var lastPrint = tStart
    while HostClock.now() - tStart < seconds {
        sleepSeconds(0.05)
        let now = HostClock.now()
        if rebuildEvery > 0 && now >= nextRebuild { src.simulateDeviceChange(); nextRebuild += rebuildEvery }
        if let t = loseAt, now >= t { out("  >>> destroying the capture device behind the source's back"); src.simulateDeviceLoss(); loseAt = nil }
        if let t = loseClockAt, now >= t, let tc = testClock {
            out(String(format: "  >>> t=%.2f destroying the clock device %u", now - tStart, tc.0))
            AudioHardwareDestroyAggregateDevice(tc.0); loseClockAt = nil; testClock = nil
        }
        if now - lastPrint >= 2 {
            lastPrint = now
            let s = src.statistics()
            out(String(format: "  t=%4.1fs delivered %lld (%.3f s of audio) cycles %lld signal %@ pids %@", now - tStart, s.deliveredFrames,
                       Double(s.deliveredFrames) / 44_100, s.ioCycles, s.hasSeenSignal ? "yes" : "no", "\(s.tappedPIDs)"))
        }
    }
    let stats = src.statistics()
    src.stop()
    if let tc = testClock { AudioHardwareDestroyAggregateDevice(tc.0) }
    out("== result")
    printStats(stats)
    reportTiming(rec)
    if let f = Analysis.dominantFrequency(rec, from: max(0, rec.audioFrames / 2 - 32_768)) {
        out(String(format: "  dominant frequency (mid-capture): %.2f Hz at %.1f dBFS", f.hz, f.dB))
    }
    out("  states: " + states.all.joined(separator: " | "))
    if let wav = args.value("--wav") {
        do { try rec.writeWAV(to: wav); out("  wrote \(wav)") } catch { out("  wav failed: \(error)") }
    }
    if args.has("--dump-start") { dumpStartResiduals(rec) }
    return 0
}

/// Residual of each early call's hostTime against the line fitted to calls after 1.5 s.
func dumpStartResiduals(_ r: Recorder) {
    var xs: [Double] = [], ys: [Double] = []
    for i in 0..<r.calls where Double(r.callStart[i]) > 1.5 * 44_100 { xs.append(Double(r.callStart[i])); ys.append(r.callHost[i]) }
    guard xs.count > 10 else { return }
    let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
    var sxx = 0.0, sxy = 0.0
    for j in 0..<xs.count { sxx += (xs[j] - mx) * (xs[j] - mx); sxy += (xs[j] - mx) * (ys[j] - my) }
    let slope = sxy / sxx
    var line = "  early residuals (µs) vs later line:"
    for i in 0..<min(r.calls, 120) {
        let res = r.callHost[i] - (my + (Double(r.callStart[i]) - mx) * slope)
        line += String(format: " %.0f", res * 1e6)
    }
    out(line)
}

// MARK: - child player

func runPlayer() -> Int32 {
    var cfg = TonePlayer.Config()
    cfg.deviceUID = args.value("--device")
    cfg.frequency = args.double("--freq", 1000)
    cfg.amplitude = Float(pow(10, args.double("--dbfs", -50) / 20))
    cfg.clickAmplitude = Float(pow(10, args.double("--click-dbfs", -40) / 20))
    let startDelay = args.double("--start-delay", 0.3)
    let duration = args.double("--duration", 4)
    let now = HostClock.now()
    cfg.startHost = now + startDelay
    cfg.endHost = cfg.startHost + duration
    let clicks = (args.value("--clicks") ?? "").split(separator: ",").compactMap { Double($0) }
    cfg.clickHostTimes = clicks.map { cfg.startHost + $0 }
    let switchUID = args.value("--switch-device")
    let switchAt = args.double("--switch-at", duration / 2)
    var report: [String: Any] = [:]
    do {
        let a = try TonePlayer(cfg)
        try a.start()
        var players = [a]
        if let switchUID {
            sleepSeconds(startDelay + switchAt)
            var cfgB = cfg
            cfgB.deviceUID = switchUID
            let b = try TonePlayer(cfgB)
            try b.start()       // start B before stopping A (both muted by the tap if captured)
            a.stop()
            players.append(b)
            report["switchedAt"] = HostClock.now()
        }
        while HostClock.now() < cfg.endHost + 0.3 { sleepSeconds(0.05) }
        players.forEach { $0.stop() }
        var played = [Double](repeating: 0, count: clicks.count)
        for p in players { for (i, t) in p.playedClicks.enumerated() where t != 0 { played[i] = t } }
        report["clicks"] = played
        report["devices"] = players.map { $0.deviceName }
        report["rates"] = players.map { $0.sampleRate }
        report["measuredRates"] = players.map { $0.measuredDeviceRate ?? 0 }
        report["latencyFrames"] = players.map { $0.outputLatencyFrames }
        report["startHost"] = cfg.startHost
        report["endHost"] = cfg.endHost
        report["pid"] = Int(getpid())
    } catch {
        report["error"] = "\(error)"
    }
    let data = try? JSONSerialization.data(withJSONObject: report)
    if let path = args.value("--report"), let data {
        try? data.write(to: URL(fileURLWithPath: path))
    } else if let data, let s = String(data: data, encoding: .utf8) {
        print(s)
    }
    return report["error"] == nil ? 0 : 1
}

// MARK: - signal tests

func scratchDir() -> String {
    let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("synccast-capture-probe")
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

/// 32-bit float mono WAV of a sine (for afplay).
func writeToneWAV(path: String, hz: Double, dbfs: Double, seconds: Double, rate: Int = 48_000) throws {
    let n = Int(Double(rate) * seconds)
    let amp = pow(10, dbfs / 20)
    var samples = [Float](repeating: 0, count: n)
    let fade = Double(rate) * 0.01
    for i in 0..<n {
        let g = min(1, Double(i) / fade, Double(n - i) / fade)
        samples[i] = Float(sin(2 * Double.pi * hz * Double(i) / Double(rate)) * amp * g)
    }
    var data = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + n * 4)); data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(3); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 4)); u16(4); u16(32)
    data.append(contentsOf: Array("data".utf8)); u32(UInt32(n * 4))
    samples.withUnsafeBufferPointer { data.append($0) }
    try data.write(to: URL(fileURLWithPath: path))
}

func launch(_ path: String, _ arguments: [String]) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = arguments
    try p.run()
    return p
}

struct ToneCheck { let label: String; let hz: Double; let expectPresent: Bool }

func runSignalTest(kind: String) -> Int32 {
    let mute = !args.has("--no-mute")
    let spec: CaptureSourceSpec
    if kind == "system" {
        spec = .systemWide
    } else {
        guard let id = Bundle.main.bundleIdentifier else { out("app test needs the .app bundle (own bundle id is the target)"); return 2 }
        spec = .application(bundleID: id)
    }
    let childFreq = 1000.0, afplayFreq = 1700.0, ownFreq = 2500.0
    let duration = args.double("--duration", 4.5)
    let clickStep = duration > 10 ? 2.0 : 0.5
    let clickOffsets = Array(stride(from: 1.0, through: duration - 1.0, by: clickStep))
    let rec = Recorder(seconds: duration + 15)
    let states = StateLog()
    let src = makeSource(spec, mute: mute, states: states)
    // Only our own children are ever captured (and muted): nothing the user plays is touched.
    let me = getpid()
    src.processFilter = { ProcessInspector.isDescendant($0, of: me) }
    out("== known-signal test: \(src.displayName), mute original: \(mute), clock: \(src.clockMode.rawValue), capturing only this probe's children")
    out("authorization: system audio \(authString(CaptureAuthorization.systemAudioStatus()))")
    let t0 = HostClock.now()
    do { try src.start(deliver: rec.handler) } catch { out("start failed: \(error)"); return 2 }
    sleepSeconds(1.0)
    let startStats = src.statistics()
    out("  after 1 s (before the test processes start): tapping/excluding pids \(startStats.tappedPIDs), state \(src.state)")

    // Own in-process tone: must NOT be captured (system: own process excluded; app: never ours).
    var own: TonePlayer?
    var ownCfg = TonePlayer.Config()
    ownCfg.frequency = ownFreq
    // Captured children are muted; the own tone is not captured and therefore heard: keep it at
    // −90 dBFS and ≤ 2.5 s. Taps deliver float audio and only our children are captured, so
    // these levels are measured without any noise floor. --silent: everything at −110 dBFS.
    let toneDB = args.has("--silent") ? -110.0 : -80.0, clickDB = args.has("--silent") ? -110.0 : -60.0
    let ownDB = args.has("--silent") ? -110.0 : -90.0
    ownCfg.amplitude = Float(pow(10, ownDB / 20))
    ownCfg.startHost = HostClock.now() + 0.2
    ownCfg.endHost = ownCfg.startHost + min(duration, 2.5)
    do { own = try TonePlayer(ownCfg); try own?.start() } catch { out("  own tone failed: \(error)") }

    // Child: same executable (bundle id = ours in the .app), tone + clicks with recorded play times.
    let reportPath = (scratchDir() as NSString).appendingPathComponent("child-\(getpid()).json")
    try? FileManager.default.removeItem(atPath: reportPath)
    var childArgs = ["--play", "--freq", "\(childFreq)", "--dbfs", "\(toneDB)", "--click-dbfs", "\(clickDB)", "--start-delay", "0.3",
                     "--duration", "\(duration)", "--clicks", clickOffsets.map { "\($0)" }.joined(separator: ","), "--report", reportPath]
    if let sw = args.value("--switch-device") { childArgs += ["--switch-device", sw, "--switch-at", "\(duration / 2)"] }
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let child: Process
    do { child = try launch(exe, childArgs) } catch { out("  child launch failed: \(error)"); src.stop(); return 2 }

    // afplay: an unbundled helper whose only link to us is the parent / responsible process.
    let wavPath = (scratchDir() as NSString).appendingPathComponent("tone1700.wav")
    var afplay: Process?
    do {
        try writeToneWAV(path: wavPath, hz: afplayFreq, dbfs: toneDB, seconds: duration - 0.5)
        sleepSeconds(0.2)
        afplay = try launch("/usr/bin/afplay", [wavPath])
    } catch { out("  afplay failed: \(error)") }

    let rebuildEvery = args.double("--rebuild-every", 0)
    var nextRebuild = HostClock.now() + rebuildEvery
    var sawPids = Set<pid_t>()
    while child.isRunning || (afplay?.isRunning ?? false) {
        sleepSeconds(0.05)
        if rebuildEvery > 0 && HostClock.now() >= nextRebuild { src.simulateDeviceChange(); nextRebuild += rebuildEvery }
        sawPids.formUnion(src.statistics().tappedPIDs)
    }
    sleepSeconds(0.5)
    own?.stop()
    let stats = src.statistics()
    src.stop()
    let elapsed = HostClock.now() - t0

    out(String(format: "== result (%.1f s)", elapsed))
    printStats(stats)
    out("  child pid \(child.processIdentifier), afplay pid \(afplay?.processIdentifier ?? -1), own pid \(getpid()); pids tapped during run: \(sawPids.sorted())")
    reportTiming(rec)

    guard let data = FileManager.default.contents(atPath: reportPath),
          let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        out("  no child report"); return 1
    }
    if let e = report["error"] { out("  child error: \(e)"); return 1 }
    let played = report["clicks"] as? [Double] ?? []
    let childStart = report["startHost"] as? Double ?? 0
    out("  child played on \(report["devices"] ?? "?") nominal \(report["rates"] ?? "?") measured \(report["measuredRates"] ?? "?") frames/host-s, output latency \(report["latencyFrames"] ?? "?") frames")

    // Tone presence / frequency over a 1.49 s window in the steady part of the child's tone.
    var pass = true
    if let f0 = rec.frame(atHostTime: childStart + 0.6) {
        let from = Int(f0)
        let checks = [ToneCheck(label: "child tone", hz: childFreq, expectPresent: true),
                      ToneCheck(label: "afplay tone", hz: afplayFreq, expectPresent: true),
                      ToneCheck(label: "own-process tone", hz: ownFreq, expectPresent: false)]
        for c in checks {
            let lvl = Analysis.toneLevel(rec, hz: c.hz, from: from) ?? -.infinity
            let present = lvl > toneDB - 20
            let ok = present == c.expectPresent
            if !ok { pass = false }
            out(String(format: "  %@ %-17@ %6.0f Hz: %6.1f dBFS → %@ (expected %@)", ok ? "PASS" : "FAIL", c.label as NSString, c.hz, lvl,
                       present ? "present" : "absent", c.expectPresent ? "present" : "absent"))
        }
        // Frequency accuracy of the strongest tone (child) — exact ratio means exactly 1000 Hz in 44.1 kHz frames.
        if let f = Analysis.dominantFrequency(rec, from: from) {
            let err = (f.hz / childFreq - 1) * 1e6
            out(String(format: "  dominant frequency %.4f Hz (%+.1f ppm vs %.0f) at %.1f dBFS", f.hz, err, childFreq, f.dB))
        }
        if let toF = rec.frame(atHostTime: childStart + duration - 0.3),
           let p = Analysis.phaseTrack(rec, hz: childFreq, from: from, to: Int(toF)) {
            out(String(format: "  phase track of child tone (%d × 100 ms): content rate %+.3f ppm vs exact 1000 Hz/44100 frames, max deviation %.1f µs, max step %.1f µs",
                       p.blocks, p.ppm, p.maxDevUS, p.maxStepUS))
        }
    }

    // Clicks: captured time vs the host time the child handed the click frame to its device.
    var offsets: [Double] = []
    for (i, t) in played.enumerated() where t > 0 {
        guard let expected = rec.frame(atHostTime: t), let hit = Analysis.findClick(rec, expectedFrame: expected) else {
            out("  click \(i): not found"); continue
        }
        guard let capturedHost = rec.hostTime(ofFrame: hit.frame) else { continue }
        let off = capturedHost - t
        offsets.append(off)
        out(String(format: "  click %d: captured − played = %+.3f ms (peak %.4f, prominence %.1f×)", i, off * 1000, hit.peak, hit.prominence))
    }
    if offsets.count >= 2 {
        let mean = offsets.reduce(0, +) / Double(offsets.count)
        let spread = (offsets.max()! - offsets.min()!)
        out(String(format: "  click timing: mean offset %+.3f ms, spread (max−min) %.3f ms over %d clicks", mean * 1000, spread * 1000, offsets.count))
        // Drift of the offset over the run (µs per s): non-zero means timestamps and content clocks differ.
        let ts = played.filter { $0 > 0 }
        if ts.count == offsets.count, ts.count >= 3 {
            let mt = ts.reduce(0, +) / Double(ts.count), mo = mean
            var sxx = 0.0, sxy = 0.0
            for (t, o) in zip(ts, offsets) { sxx += (t - mt) * (t - mt); sxy += (t - mt) * (o - mo) }
            out(String(format: "  click offset drift: %+.2f µs/s (≈ ppm) over %.1f s", sxy / sxx * 1e6, ts.last! - ts.first!))
        }
    }
    out("  states: " + states.all.joined(separator: " | "))
    if let wav = args.value("--wav") { try? rec.writeWAV(to: wav); out("  wrote \(wav)") }
    return pass ? 0 : 1
}

/// Muting check through a loopback device: the child plays into the loopback device's output;
/// we read that device's input (what actually reached the device) while app-capturing the child,
/// once with mute off and once with mute on.
func runMuteTest() -> Int32 {
    guard let loop = args.value("--loopback") else { out("--loopback <uid> required"); return 2 }
    guard let id = Bundle.main.bundleIdentifier else { out("needs the .app bundle"); return 2 }
    out("microphone: \(authString(CaptureAuthorization.microphoneStatus())), system audio: \(authString(CaptureAuthorization.systemAudioStatus()))")
    var results: [(Bool, Double, Double)] = []
    for mute in [false, true] {
        let tapRec = Recorder(seconds: 10), loopRec = Recorder(seconds: 10)
        let states = StateLog()
        let tap = makeSource(.application(bundleID: id), mute: mute, states: states)
        let input = CaptureSource(spec: .inputDevice(uid: loop), muteOriginal: false)
        do {
            try input.start(deliver: loopRec.handler)
            try tap.start(deliver: tapRec.handler)
        } catch { out("start failed: \(error)"); return 2 }
        sleepSeconds(0.8)
        let reportPath = (scratchDir() as NSString).appendingPathComponent("mute-\(getpid()).json")
        guard let child = try? launch(Bundle.main.executablePath!, ["--play", "--device", loop, "--freq", "1000", "--dbfs", "-60",
                                                                     "--start-delay", "0.2", "--duration", "2.5", "--report", reportPath]) else { return 2 }
        child.waitUntilExit()
        sleepSeconds(0.3)
        tap.stop(); input.stop()
        let data = FileManager.default.contents(atPath: reportPath)
        let report = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let start = report["startHost"] as? Double ?? 0
        let tapLevel = tapRec.frame(atHostTime: start + 0.5).flatMap { Analysis.toneLevel(tapRec, hz: 1000, from: Int($0)) } ?? -.infinity
        let loopLevel = loopRec.frame(atHostTime: start + 0.5).flatMap { Analysis.toneLevel(loopRec, hz: 1000, from: Int($0)) } ?? -.infinity
        out(String(format: "  mute %@: tap sees 1 kHz at %6.1f dBFS; loopback device input sees %6.1f dBFS", mute ? "ON " : "OFF", tapLevel, loopLevel))
        results.append((mute, tapLevel, loopLevel))
    }
    let off = results[0], on = results[1]
    let pass = off.1 > -75 && on.1 > -75 && off.2 > -75 && on.2 < -95
    out(pass ? "PASS muting: the tapped audio reached the device only with mute off" : "FAIL/INCONCLUSIVE muting check")
    return pass ? 0 : 1
}

/// `.inputDevice` path without microphone permission: a private tap+aggregate is an input device
/// visible to this process. Unplug (destroy) and replug (recreate with the same UID) it mid-capture.
func runInputSimTest() -> Int32 {
    guard #available(macOS 14.2, *) else { return 2 }
    let uid = "app.synccast.probe.virtual-input.\(getpid())"
    // Everything the user is playing stays out of the virtual input (only its plumbing is tested).
    let foreign = ProcessInspector.audioClients().map(\.objectID)
    func plug() -> (AudioObjectID, AudioObjectID)? {
        let d = CATapDescription(stereoGlobalTapButExcludeProcesses: foreign)
        d.isPrivate = true
        d.muteBehavior = .unmuted
        var tap = AudioObjectID(0)
        guard AudioHardwareCreateProcessTap(d, &tap) == noErr else { return nil }
        let dict: [String: Any] = [kAudioAggregateDeviceNameKey: "SyncCast Probe Virtual Input", kAudioAggregateDeviceUIDKey: uid,
                                   kAudioAggregateDeviceIsPrivateKey: 1,
                                   kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: d.uuid.uuidString]]]
        var agg = AudioObjectID(0)
        guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg) == noErr else { AudioHardwareDestroyProcessTap(tap); return nil }
        return (tap, agg)
    }
    func unplug(_ d: (AudioObjectID, AudioObjectID)) { AudioHardwareDestroyAggregateDevice(d.1); AudioHardwareDestroyProcessTap(d.0) }
    guard var dev = Optional(plug()), dev != nil else { out("could not create virtual input"); return 2 }
    let rec = Recorder(seconds: 12)
    let states = StateLog()
    let src = makeSource(.inputDevice(uid: uid), mute: false, states: states)
    out("== input-device path on a virtual input '\(src.displayName)' (uid \(uid))")
    let t0 = HostClock.now()
    do { try src.start(deliver: rec.handler) } catch { out("start failed: \(error)"); return 2 }
    sleepSeconds(2)
    out(String(format: "  t=%.2f unplug", HostClock.now() - t0)); unplug(dev!); dev = nil
    sleepSeconds(1.5)
    out(String(format: "  t=%.2f state while unplugged: %@", HostClock.now() - t0, "\(src.state)"))
    dev = plug()
    out(String(format: "  t=%.2f replug (%@)", HostClock.now() - t0, dev != nil ? "ok" : "failed"))
    sleepSeconds(1.5)
    if let d = dev {
        var a = CA2.addr(kAudioDevicePropertyNominalSampleRate)
        var rate = 96_000.0
        let st = AudioObjectSetPropertyData(d.1, &a, 0, nil, 8, &rate)
        out(String(format: "  t=%.2f set virtual input rate to 96 kHz → %d (now %.0f Hz)", HostClock.now() - t0, st, CA2.nominalRate(d.1)))
    }
    sleepSeconds(1.5)
    let stats = src.statistics()
    src.stop()
    if let d = dev { unplug(d) }
    out("== result")
    printStats(stats)
    reportTiming(rec)
    out("  states: " + states.all.joined(separator: " | "))
    let ok = states.all.contains { $0.contains("waiting") } && stats.rebuilds >= 1 && stats.ioCycles > 0
    out(ok ? "PASS unplug → waiting (silence keeps flowing) → replug → running" : "FAIL input unplug/replug")
    let rateOK = stats.nativeSampleRate == 96_000 && states.all.contains { $0.contains("sample rate changed") }
    out(rateOK ? "PASS sample-rate change → rebuilt at 96 kHz" : "FAIL/SKIPPED sample-rate change (rate \(stats.nativeSampleRate))")
    return ok ? 0 : 1
}

/// Runs the whole verification suite in one launch (for after the TCC grant):
///   open -n -W --stdout o.txt --stderr e.txt build/dev/CaptureProbe.app --args --verify-all [--loopback UID]
func runVerifyAll() -> Int32 {
    let loopback = args.value("--loopback")
    var results: [(String, Int32)] = []
    func step(_ name: String, _ a: [String], _ body: () -> Int32) {
        out("\n######## \(name)")
        args = Args(a)
        let r = body()
        results.append((name, r))
    }
    step("selftest", []) {
        let r = CaptureSelfTest.run(); r.lines.forEach { out($0) }; return r.passed ? 0 : 1
    }
    out("system audio: \(authString(CaptureAuthorization.systemAudioStatus())), microphone: \(authString(CaptureAuthorization.microphoneStatus()))")
    step("system-wide known signal (outputDevice clock)", ["--test", "system"]) { runSignalTest(kind: "system") }
    step("per-app known signal (child + afplay helper, own tone excluded)", ["--test", "app"]) { runSignalTest(kind: "app") }
    step("system-wide 30 s drift/slip (outputDevice clock)", ["--test", "system", "--duration", "30"]) { runSignalTest(kind: "system") }
    step("system-wide 30 s drift/slip (tapOnly clock)", ["--test", "system", "--duration", "30", "--clock", "tapOnly"]) { runSignalTest(kind: "system") }
    step("per-app with a rebuild every second", ["--test", "app", "--duration", "8", "--rebuild-every", "1"]) { runSignalTest(kind: "app") }
    step("muting at the device: suppressor, exclusion, mute original (device view)", ["--test", "suppress"]) { runSuppressTest() }
    step("system-wide exclusion of SyncCast Satellite (stand-in)", ["--test", "exclusion"]) { runExclusionTest() }
    step("input-device path on a private virtual input", ["--test", "input-sim"]) { runInputSimTest() }
    if let loopback {
        step("muting via loopback input", ["--test", "mute", "--loopback", loopback]) { runMuteTest() }
    }
    out("\n######## summary")
    for (n, r) in results { out(String(format: "  %@  %@", r == 0 ? "PASS" : "FAIL", n)) }
    return results.allSatisfy { $0.1 == 0 } ? 0 : 1
}

// MARK: - dispatch

func main() -> Int32 {
    if args.has("--play") { return runPlayer() }
    if args.has("--make-bundle") {
        let o = args.value("--make-bundle")
        return BundleMaker.run(output: (o?.hasPrefix("--") ?? true) ? nil : o)
    }
    if args.has("--list") { return runList() }
    if args.has("--feedback-live") { return runFeedbackLive() }
    if args.has("--verify-all") { return runVerifyAll() }
    if args.has("--auth") { return runAuth() }
    if args.has("--selftest") {
        let r = CaptureSelfTest.run()
        r.lines.forEach { out($0) }
        out(r.passed ? "selftest PASSED" : "selftest FAILED")
        return r.passed ? 0 : 1
    }
    if let s = args.value("--capture"), let spec = parseSpec(s) { return runCapture(spec) }
    if let t = args.value("--test") {
        if t == "mute" { return runMuteTest() }
        if t == "input-sim" { return runInputSimTest() }
        if t == "suppress" { return runSuppressTest() }
        if t == "exclusion" { return runExclusionTest() }
        return runSignalTest(kind: t)
    }
    out(usage)
    return 2
}

DispatchQueue.global(qos: .userInitiated).async {
    let code = main()
    Log.flush()
    fflush(stdout)
    exit(code)
}
RunLoop.main.run()
