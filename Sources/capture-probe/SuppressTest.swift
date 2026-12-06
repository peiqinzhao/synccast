import AppKit
import CaptureKit
import CoreAudio
import Foundation
import SyncCastCore

// `--test suppress`: the suppressor (muted tap), dynamic exclusion and mute original on one
// child tone process, watched by three observers:
//   * device view  — a tap on the device's output stream ("all processes destined for this device
//                    stream"), read through a private aggregate as an input device. Measured on
//                    macOS 15.7: it still contains a muted process — device-stream taps see audio
//                    before muting, like process taps — so silence AT the hardware cannot be
//                    observed without an input path (microphone / loopback driver); it is reported,
//                    not asserted;
//   * process view — a global tap restricted to our children (what a capture would get);
//   * the muting capture itself in the mute-original phase.
// Every process the user runs is excluded from every tap (nothing of theirs is captured or muted).
// The tone is −80 dBFS on a non-default output device; audible phases are ≤ 2.2 s each.

/// Private tap wrapped in a private aggregate device, readable as an input device.
@available(macOS 14.2, *)
final class TapDevice {
    let tap: AudioObjectID
    let aggregate: AudioObjectID
    let uid: String

    init?(_ desc: CATapDescription, name: String) {
        var tap = AudioObjectID(0)
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { return nil }
        let uid = "app.synccast.probe.tapdevice.\(UUID().uuidString)"
        let dict: [String: Any] = [kAudioAggregateDeviceNameKey: name, kAudioAggregateDeviceUIDKey: uid,
                                   kAudioAggregateDeviceIsPrivateKey: 1,
                                   kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString]]]
        var agg = AudioObjectID(0)
        guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg) == noErr else {
            AudioHardwareDestroyProcessTap(tap)
            return nil
        }
        self.tap = tap
        self.aggregate = agg
        self.uid = uid
    }

    func destroy() {
        AudioHardwareDestroyAggregateDevice(aggregate)
        AudioHardwareDestroyProcessTap(tap)
    }
}

/// Level (dBFS, sine amplitude) of `hz` in [t0, t1) of a recording, by a Hann-windowed DFT bin.
func toneLevel(_ r: Recorder, hz: Double, from t0: Double, to t1: Double) -> Double {
    guard let f0 = r.frame(atHostTime: t0), let f1 = r.frame(atHostTime: t1) else { return -.infinity }
    let a = max(0, Int(f0)), b = min(r.audioFrames, Int(f1))
    guard b - a > 4410 else { return -.infinity }
    let n = b - a
    var re = 0.0, im = 0.0, wsum = 0.0
    let w = 2 * Double.pi * hz / MasterFormat.sampleRate
    for i in 0..<n {
        let win = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
        let x = Double(r.audio[(a + i) * 2]) * win
        re += x * cos(w * Double(a + i)); im += x * sin(w * Double(a + i))
        wsum += win
    }
    let amp = 2 * (re * re + im * im).squareRoot() / wsum
    return 20 * log10(amp + 1e-30)
}

func runSuppressTest() -> Int32 {
    guard #available(macOS 14.2, *) else { out("needs macOS 14.2"); return 2 }
    guard CaptureAuthorization.systemAudioStatus() == .authorized else {
        out("system-audio permission is \(authString(CaptureAuthorization.systemAudioStatus())) for this process — no tap is started")
        return 2
    }
    let deviceUID = args.value("--device") ?? "BuiltInSpeakerDevice"
    guard let device = CA2.device(uid: deviceUID), CA2.outputChannels(device) > 0 else { out("no output device \(deviceUID)"); return 2 }
    if device == CA2.defaultOutput() { out("refusing to test on the default output device"); return 2 }
    let me = getpid()
    let foreign = ProcessInspector.audioClients().filter { $0.pid != me }
    out("== suppression / muting at the device: \(CA2.name(device)) (\(deviceUID)); \(foreign.count) foreign audio clients excluded from every tap")

    // Device view: everything destined for the device's stream 0, except every process that
    // existed before the test (the user's) and this process.
    let excluded = foreign.map(\.objectID) + (ProcessInspector.audioClients().first { $0.pid == me }.map { [$0.objectID] } ?? [])
    let deviceDesc = CATapDescription(excludingProcesses: excluded, deviceUID: deviceUID, stream: 0)
    deviceDesc.isPrivate = true
    deviceDesc.muteBehavior = .unmuted
    guard let deviceTap = TapDevice(deviceDesc, name: "SyncCast Probe Device View") else { out("device-view tap failed"); return 2 }
    defer { deviceTap.destroy() }

    let deviceRec = Recorder(seconds: 20), processRec = Recorder(seconds: 20), muteRec = Recorder(seconds: 20)
    let states = StateLog()
    let deviceView = CaptureSource(spec: .inputDevice(uid: deviceTap.uid), muteOriginal: false)
    let processView = CaptureSource(spec: .systemWide, muteOriginal: false)
    processView.processFilter = { ProcessInspector.isDescendant($0, of: me) }
    do {
        try deviceView.start(deliver: deviceRec.handler)
        try processView.start(deliver: processRec.handler)
    } catch { out("observer start failed: \(error)"); return 2 }
    sleepSeconds(1.2)

    let toneDB = -80.0
    let reportPath = (scratchDir() as NSString).appendingPathComponent("suppress-\(me).json")
    try? FileManager.default.removeItem(atPath: reportPath)
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    guard let child = try? launch(exe, ["--play", "--device", deviceUID, "--freq", "1000", "--dbfs", "\(toneDB)",
                                        "--start-delay", "0.3", "--duration", "10.4", "--report", reportPath]) else {
        out("child launch failed"); return 2
    }
    let childPID = child.processIdentifier
    let t = HostClock.now() + 0.3                      // tone start (approx.; refined from the report)
    func waitUntil(_ at: Double) { while HostClock.now() < at { sleepSeconds(0.01) } }

    let suppressor = AudioSuppressor()
    var stamps: [String: Double] = [:]
    func mute(_ readsTap: Bool) -> AudioSuppressor.Status {
        suppressor.readsTap = readsTap
        let done = DispatchSemaphore(value: 0)
        let t0 = HostClock.now()
        nonisolated(unsafe) var result = AudioSuppressor.Status()
        suppressor.update(ProcessSelection(pids: [childPID])) { st in result = st; done.signal() }
        done.wait()
        out(String(format: "  suppressor (reads tap: %@) → muting %@ in %.1f ms%@", readsTap ? "yes" : "no", "\(result.mutedPIDs)",
                   (HostClock.now() - t0) * 1000, result.problem.map { " — problem: \($0)" } ?? ""))
        return result
    }
    func release() {
        let done = DispatchSemaphore(value: 0)
        suppressor.update(.none) { _ in done.signal() }
        done.wait()
    }

    waitUntil(t + 2.2); let muted1 = mute(false); stamps["B"] = HostClock.now()
    waitUntil(t + 4.2); release()
    waitUntil(t + 5.4); let muted2 = mute(true)
    processView.setExclusions(ProcessSelection(pids: [childPID]))
    waitUntil(t + 7.4); release()
    // Mute-original: a capture of the child with mute on (what SyncCast does once a speaker plays).
    let muting = CaptureSource(spec: .systemWide, muteOriginal: true)
    muting.processFilter = { ProcessInspector.isDescendant($0, of: me) }
    do { try muting.start(deliver: muteRec.handler) } catch { out("muting capture failed: \(error)") }
    waitUntil(t + 9.6)
    let muteStats = muting.statistics()
    muting.stop()
    child.waitUntilExit()
    sleepSeconds(0.2)
    let processStats = processView.statistics()
    deviceView.stop(); processView.stop()
    suppressor.stop()
    _ = states

    let report = (FileManager.default.contents(atPath: reportPath)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    let start = report["startHost"] as? Double ?? t
    out("  child pid \(childPID) on \(report["devices"] ?? "?"), tone \(toneDB) dBFS; device view: \(deviceTap.uid.suffix(8)) @ \(Int(CA2.nominalRate(device))) Hz")
    out("  muting capture: \(muteStats.graph)")
    out("  muting capture tapped \(muteStats.tappedPIDs.count) excluded pids (all but our children); process view excluded \(processStats.tappedPIDs.count)")
    let phases: [(String, Double, Double, String)] = [
        ("A unmuted", 0.5, 2.0, "dev ✓ proc ✓"),
        ("B suppressor, no IO", 2.6, 4.0, "dev ✗ proc ✓ (pre-mute view)"),
        ("C released", 4.5, 5.3, "dev ✓ proc ✓"),
        ("D suppressor + IO; child excluded from process view", 5.8, 7.2, "dev ✗ proc ✗"),
        ("F capture with mute original", 8.0, 9.4, "dev ✗ proc ✗ mute-capture ✓"),
        ("G released", 9.8, 10.3, "dev ✓"),
    ]
    var levels: [String: (Double, Double, Double)] = [:]
    for (name, a, b, expect) in phases {
        let d = toneLevel(deviceRec, hz: 1000, from: start + a, to: start + b)
        let p = toneLevel(processRec, hz: 1000, from: start + a, to: start + b)
        let m = toneLevel(muteRec, hz: 1000, from: start + a, to: start + b)
        levels[String(name.prefix(1))] = (d, p, m)
        out(String(format: "  %-52@ device %7.1f  process %7.1f  mute-capture %7.1f dBFS   (expect %@)",
                   name as NSString, d, p, m, expect))
    }
    func present(_ v: Double) -> Bool { v > toneDB - 10 }
    func absent(_ v: Double) -> Bool { v < toneDB - 40 }
    let lA = levels["A"]!, lB = levels["B"]!, lC = levels["C"]!, lD = levels["D"]!, lF = levels["F"]!, lG = levels["G"]!
    var ok = true
    func verdict(_ cond: Bool, _ s: String) { out("  \(cond ? "PASS" : "FAIL") \(s)"); if !cond { ok = false } }
    verdict(present(lA.0) && present(lC.0) && present(lG.0), "device view sees the child whenever nothing mutes it")
    verdict(muted1.mutedPIDs == [childPID] && muted1.problem == nil, "suppressor (no IO) holds a muted tap on the child")
    verdict(muted2.mutedPIDs == [childPID] && muted2.problem == nil, "suppressor (IO on the tap) holds a muted tap on the child")
    verdict(present(lB.1), "a muted process is still captured by other taps (taps see audio before muting)")
    verdict(absent(lD.1), "exclusion: the child leaves the process view at once")
    verdict(present(lF.2), "mute original: the muting capture gets the child")
    out(String(format: "  INFO device-stream tap while muted: %.1f dBFS (B), %.1f (D), %.1f (F) vs %.1f unmuted — %@", lB.0, lD.0, lF.0, lA.0,
               absent(lB.0) || absent(lD.0) || absent(lF.0) ? "this tap reflects muting" : "pre-mute view: hardware silence not observable here"))
    _ = stamps
    return ok ? 0 : 1
}

/// `--feedback-live [--host NAME]` (read-only): the processes that carry Screen Sharing audio,
/// their network peers, and whether they match `NAME`'s addresses. Connects to nothing.
func runFeedbackLive() -> Int32 {
    let apps: Set<String> = ["com.apple.ScreenSharing"]
    let helpers = Set(ProcessInspector.mediaHelpers(of: "com.apple.ScreenSharing"))
    var times: [Double] = []
    var found: [InspectedProcess] = []
    for _ in 0..<5 {
        let t0 = HostClock.now()
        found = ProcessInspector.inspect(apps: apps, helpers: helpers)
        times.append(HostClock.now() - t0)
    }
    out("== processes of Screen Sharing and its media helpers (inspection: " + times.map { String(format: "%.1f", $0 * 1000) }.joined(separator: ", ") + " ms; first is cold)")
    for p in found {
        out("  pid \(p.pid) \(p.bundleID)\(p.isHelper ? " (helper)" : "") audio client: \(p.isAudioClient ? "yes" : "no") peers: \(p.remoteAddresses.sorted().map(\.description))")
    }
    for c in ProcessInspector.audioClients() where found.contains(where: { $0.pid == c.pid }) {
        out("  Core Audio: pid \(c.pid) running output: \(c.isRunningOutput ? "yes" : "no")")
    }
    if args.has("--profile") {
        func time(_ label: String, _ body: () -> Void) {
            let t0 = HostClock.now(); for _ in 0..<5 { body() }
            out(String(format: "  %@: %.2f ms", label, (HostClock.now() - t0) / 5 * 1000))
        }
        time("Core Audio client list") { _ = ProcessInspector.audioClients() }
        time("inspect(no apps, avconferenced)") { _ = ProcessInspector.inspect(apps: [], helpers: helpers) }
        time("inspect(Screen Sharing, none)") { _ = ProcessInspector.inspect(apps: apps, helpers: []) }
        time("NSRunningApplication lookup") { _ = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.ScreenSharing") }
    }
    guard let host = args.value("--host") else { return 0 }
    let r0 = HostClock.now()
    let addresses = Set(ProcessNetwork.resolve(host: host))
    out(String(format: "== %@ resolves to %@ (%.0f ms)", host, "\(addresses.sorted().map(\.description))", (HostClock.now() - r0) * 1000))
    let linkedApp = found.filter { !$0.isHelper && !$0.remoteAddresses.isDisjoint(with: addresses) }
    let linkedHelpers = found.filter { $0.isHelper && !$0.remoteAddresses.isDisjoint(with: addresses) }
    out("  Screen Sharing connected to it: \(linkedApp.isEmpty ? "no" : "yes, pid \(linkedApp.map(\.pid))")")
    out("  media helpers exchanging traffic with it: \(linkedHelpers.map { "pid \($0.pid) \($0.bundleID)" })")
    return 0
}

/// `--test exclusion`: system-wide capture keeps SyncCast Satellite out (the receiver on this Mac
/// would otherwise feed back). A stand-in child with the Satellite's bundle id (a copy of this
/// executable in its own ad-hoc-signed bundle, never registered with LaunchServices) plays 1700 Hz,
/// an ordinary child plays 1000 Hz; only the latter may be captured. Children only, −80 dBFS, 2.5 s.
func runExclusionTest() -> Int32 {
    guard CaptureAuthorization.systemAudioStatus() == .authorized else { out("no system-audio permission — no tap started"); return 2 }
    let dir = (scratchDir() as NSString).appendingPathComponent("SatelliteStandIn.app")
    let macos = (dir as NSString).appendingPathComponent("Contents/MacOS")
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let standIn = (macos as NSString).appendingPathComponent("capture-probe")
    try? FileManager.default.removeItem(atPath: dir)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    do {
        try FileManager.default.createDirectory(atPath: macos, withIntermediateDirectories: true)
        // Read + write, not a clone (cloning out of an iCloud-synced folder can block for minutes).
        try Data(contentsOf: URL(fileURLWithPath: exe)).write(to: URL(fileURLWithPath: standIn))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
        let plist: [String: Any] = ["CFBundleIdentifier": "app.synccast.Satellite", "CFBundleExecutable": "capture-probe",
                                    "CFBundlePackageType": "APPL", "LSUIElement": true]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent("Contents/Info.plist")))
    } catch { out("stand-in: \(error)"); return 2 }
    let sign = try? launch("/usr/bin/codesign", ["-f", "-s", "-", dir])
    sign?.waitUntilExit()

    let me = getpid()
    let rec = Recorder(seconds: 12)
    let src = CaptureSource(spec: .systemWide, muteOriginal: true)
    src.processFilter = { ProcessInspector.isDescendant($0, of: me) }
    do { try src.start(deliver: rec.handler) } catch { out("start failed: \(error)"); return 2 }
    sleepSeconds(1.0)
    let common = ["--play", "--dbfs", "-80", "--start-delay", "0.3", "--duration", "2.5"]
    guard let plain = try? launch(exe, common + ["--freq", "1000"]),
          let satellite = try? launch(standIn, common + ["--freq", "1700"]) else { out("launch failed"); src.stop(); return 2 }
    let t0 = HostClock.now()
    var excludedDuring = Set<pid_t>()
    while plain.isRunning || satellite.isRunning {
        sleepSeconds(0.05)
        if HostClock.now() - t0 > 1.0 && HostClock.now() - t0 < 2.4 { excludedDuring.formUnion(src.statistics().tappedPIDs) }
    }
    let stats = src.statistics()
    src.stop()
    let plainLevel = toneLevel(rec, hz: 1000, from: t0 + 0.8, to: t0 + 2.6)
    let satLevel = toneLevel(rec, hz: 1700, from: t0 + 0.8, to: t0 + 2.6)
    out("== system-wide exclusion of SyncCast Satellite (stand-in pid \(satellite.processIdentifier), plain child pid \(plain.processIdentifier))")
    out("  graph: \(stats.graph)")
    out(String(format: "  plain child 1000 Hz: %.1f dBFS; Satellite stand-in 1700 Hz: %.1f dBFS", plainLevel, satLevel))
    out("  stand-in in the tap's exclusion list while it played: \(excludedDuring.contains(satellite.processIdentifier) ? "yes" : "no")")
    let ok = plainLevel > -90 && satLevel < -120 && excludedDuring.contains(satellite.processIdentifier)
    out(ok ? "PASS SyncCast Satellite is never captured by System-Wide Audio" : "FAIL Satellite exclusion")
    return ok ? 0 : 1
}
