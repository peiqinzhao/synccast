import AirPlayKit
import Darwin
import Foundation
import SyncCastCore

// `--ap2 <name|id>`: a real AirPlay 2 receiver (approved test peers only), digital silence at
// muted AirPlay volume. Pairs (or verifies stored pairing), streams, prints what was negotiated
// and measured, tears down. SIGINT / SIGTERM / SIGHUP end the run with a clean teardown.

/// Code dialogs shown so far, per device, across runs (budget from the brief).
struct DialogBudget {
    /// Per-device dialog budget from the local approval list (never in the source).
    static var limits: [String: Int] { approvedDevices }
    let url: URL

    init() {
        url = URL(fileURLWithPath: value("--dialog-ledger") ?? (workdir.path + "/ap2-dialogs.json"))
    }

    func used(_ id: String) -> Int {
        guard let d = try? Data(contentsOf: url), let m = try? JSONDecoder().decode([String: Int].self, from: d) else { return 0 }
        return m[id] ?? 0
    }

    func record(_ id: String) {
        var m = (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: url))) ?? [:]
        m[id, default: 0] += 1
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(m).write(to: url)
    }
}

/// Shows ONE dialog asking for the code; returns the digits typed, or nil (cancel / gave up).
func askForPairingCode(_ device: AirPlayDevice) -> String? {
    let where_: String
    switch device.kind {
    case .appleTV:
        where_ = "SyncCast AirPlay 2 配对测试：请看电视屏幕 (Apple TV)，输入电视上显示的代码 (enter the code shown on the TV by \(device.name))"
    default:
        where_ = "SyncCast AirPlay 2 配对测试：请输入 \(device.name) 屏幕上显示的代码 (enter the code shown on \(device.name))"
    }
    // `activate` brings the dialog to the front (no other app is scripted, so no extra permission).
    let script = "activate\ndisplay dialog \"\(where_)\" with title \"SyncCast\" default answer \"\" giving up after 180"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { print("  dialog failed to start: \(error)"); return nil }
    while p.isRunning {
        if interruption.isSet { p.terminate() }
        usleep(100_000)
    }
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    print("  dialog result: \(text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: #"text returned:\d+"#, with: "text returned:<code>", options: .regularExpression))")
    guard p.terminationStatus == 0, !text.contains("gave up:true"),
          let r = text.range(of: "text returned:") else { return nil }
    let rest = text[r.upperBound...]
    let code = String(rest.prefix { $0 != "," && $0 != "\n" }).filter(\.isNumber)
    return code.isEmpty ? nil : code
}

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

let interruption = StopFlag()
var signalSources: [DispatchSourceSignal] = []

func installSignalHandlers() {
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler {
            print("  [signal \(sig)] stopping cleanly…")
            interruption.set()
        }
        src.resume()
        signalSources.append(src)
    }
}

func airPlay2Live(_ target: String) -> Int32 {
    installSignalHandlers()
    let checks = Checks()
    guard let device = findAirPlay2TestDevice(target) else { return 2 }
    let seconds = min(max(Double(value("--seconds") ?? "35") ?? 35, 5), 600)
    let allowDialog = flag("--dialog")
    print("AirPlay 2 session with \(device.name) [\(device.id)] \(device.hostName):\(device.airPlay2ControlPort) — \(device.classification)")
    print("Digital silence, AirPlay volume muted (−144), \(Int(seconds)) s. Code dialog \(allowDialog ? "allowed if needed" : "NOT allowed (--dialog)")")

    let store: AirPlayPairingStore = value("--pairing-store").map { AirPlayFilePairingStore(url: URL(fileURLWithPath: $0)) }
        ?? AirPlaySink.defaultPairingStore
    if let f = store as? AirPlayFilePairingStore { print("pairing store: \(f.url.path)") }
    let paired = store.receiver(deviceID: device.id)
    print("stored pairing for this receiver: \(paired.map { "yes (paired \($0.pairedAt))" } ?? "none")")

    // --required-delay R: what the app sets (presentation delay = R + 60 ms capture allowance).
    let requiredOverride = value("--required-delay").flatMap(Double.init)
    let delay = requiredOverride.map { $0 + 0.06 } ?? (Double(value("--delay") ?? "2.0") ?? 2.0)
    var opts = sinkOptions
    opts.protocolPreference = .airPlay2Only
    if flag("--no-dacp") { opts.airPlay2SendsDACPHeaders = false; print("variant: no DACP-ID / Active-Remote / Client-Instance headers") }
    if let t = value("--setup-timeout").flatMap(Double.init) { AirPlayTuning.airPlay2SetupTimeout = t; print("variant: SETUP timeout \(t) s") }
    // SETUP-latency study: when and how did our previous session with this receiver end?
    let ledgerURL = URL(fileURLWithPath: value("--session-ledger") ?? (workdir.path + "/ap2-sessions.json"))
    struct LedgerEntry: Codable { var endedAt: Date; var clean: Bool; var setupSeconds: Double? }
    var ledger = (try? JSONDecoder().decode([String: LedgerEntry].self, from: Data(contentsOf: ledgerURL))) ?? [:]
    if let prev = ledger[device.id] {
        print(String(format: "previous session with this receiver ended %.0f s ago, %@", Date().timeIntervalSince(prev.endedAt),
                     prev.clean ? "cleanly" : "by a failed / timed-out attempt"))
    } else {
        print("previous session with this receiver: none recorded")
    }
    func recordEnd(clean: Bool, setup: Double?) {
        ledger[device.id] = LedgerEntry(endedAt: Date(), clean: clean, setupSeconds: setup)
        try? FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(ledger).write(to: ledgerURL)
    }
    func printSetupStudy() {
        guard let d = run.sink.lastConnectDiagnostics else { return }
        let first = d.setupSessionSentAt.flatMap { s in d.timingRequestTimes.first(where: { $0 >= s }).map { $0 - s } }
        print(String(format: "SETUP study: connect %@; pair-verify → session SETUP answer %@; receiver timing requests during the wait: %d%@; before SETUP sent: %d",
                     d.succeeded ? "ok" : "failed",
                     d.setupSessionSeconds.map { String(format: "%.0f ms", $0 * 1000) } ?? "none",
                     d.timingRequestsDuringSetup, first.map { String(format: " (first after %.0f ms)", $0 * 1000) } ?? "",
                     d.setupSessionSentAt.map { s in d.timingRequestTimes.filter { $0 < s }.count } ?? 0))
    }
    let run = StreamRun(device: device, password: value("--password"), signal: .tone(amplitude: 0), ppm: 0, delay: delay, options: opts)
    let sink = run.sink
    sink.pairingStore = store
    sink.volume = 0
    sink.pairingCodeTimeout = 200
    // Without --dialog the receiver must never be asked to show a code.
    sink.allowsPairingPrompt = allowDialog
    if let r = requiredOverride { sink.timingProfile.requiredDelay = r }
    print(String(format: "requiredDelay %.2f s (floor %.2f, recommended %.2f), presentationDelay %.2f s",
                 sink.requiredDelay, sink.minimumRequiredDelay, sink.recommendedRequiredDelay, delay))
    run.source.start()
    pumpMain(for: 0.3)

    var startError: Error?
    let t0 = HostClock.now()
    run.mark("start sink")
    do { try run.startSink() } catch { startError = error }
    if (startError as? SinkError) == .authenticationRequired, sink.requestedCredential == .onScreenCode {
        print("  receiver asks for its on-screen code (pairing log: \(sink.pairingLog.joined(separator: " | ")))")
        let budget = DialogBudget()
        let used = budget.used(device.id), limit = DialogBudget.limits[device.id] ?? 0
        if !allowDialog {
            print("  not showing a dialog (--dialog not given); cancelling the pending pairing")
        } else if used >= limit {
            print("  dialog budget for \(device.name) used up (\(used)/\(limit)); cancelling the pending pairing")
        } else if interruption.isSet {
            print("  interrupted")
        } else {
            budget.record(device.id)
            print("  showing code dialog \(used + 1)/\(limit) on this Mac")
            if let code = askForPairingCode(device), !interruption.isSet {
                print("  code entered (\(code.count) digits); continuing the parked pairing")
                sink.pairingCode = code
                startError = nil
                run.mark("start sink with the code")
                do { try run.startSink() } catch { startError = error }
            } else {
                print("  no code entered (cancelled or gave up after 180 s)")
            }
        }
        if startError != nil { AirPlaySink.cancelPendingPairing(deviceID: device.id) }
    }
    printSetupStudy()
    print("Pairing")
    for l in sink.pairingLog { checks.info(l) }
    checks.info("method: \(sink.pairingMethod.isEmpty ? "-" : sink.pairingMethod)")
    checks.info("network path: \(sink.networkPath)")
    if let startError {
        checks.check(false, "session start: \(startError) — \((startError as? LocalizedError)?.errorDescription ?? "")")
        if let last = sink.lastError { checks.info("lastError: \(last)") }
        run.stopSink()
        run.source.stop()
        recordEnd(clean: false, setup: run.sink.lastConnectDiagnostics?.setupSessionSeconds)
        print("FAILED: \(checks.failures) check(s)")
        return 1
    }
    checks.check(sink.state == .playing, String(format: "connected and streaming %.0f ms after start (%@)", (HostClock.now() - t0) * 1000, sink.protocolDialect))
    print("Negotiated")
    for n in sink.sessionNotes { checks.info(n) }
    for d in sink.airPlay2Details { checks.info(d) }
    checks.info("receiver-stated latency: arrivalToRender \(sink.receiverArrivalToRenderLatency.map { String(format: "%.0f ms", $0 * 1000) } ?? "-"), "
                + "Audio-Latency \(sink.receiverAudioLatencyFrames.map { "\($0) frames" } ?? "-")")
    checks.info(String(format: "requiredDelay %.2f s, presentationDelay %.2f s, timing profile K=%d E=%.3f s", sink.requiredDelay,
                       run.context.presentationDelay, sink.timingProfile.renderOffsetFrames, sink.timingProfile.outputLatency))

    // Streaming phase with a few events (all silent, volume stays muted).
    let context = run.context
    var events: [ScenarioEvent] = []
    if !flag("--plain") {
        events = [
            ScenarioEvent(at: min(10, seconds * 0.3), name: "packet loss: withhold 3 packets (receiver should ask for resends)") { sink.simulatePacketLoss(count: 3) },
            ScenarioEvent(at: min(16, seconds * 0.45), name: "presentationDelay +0.25 s (FLUSH + re-anchor)") { context.presentationDelay = delay + 0.25 },
            ScenarioEvent(at: min(19, seconds * 0.52), name: "presentationDelay back (FLUSH + re-anchor)") { context.presentationDelay = delay },
            ScenarioEvent(at: min(22, seconds * 0.6), name: "syncOffset +20 ms (FLUSH + re-anchor)") { sink.syncOffset = 0.020 },
            ScenarioEvent(at: min(26, seconds * 0.75), name: "volume set to 0 again (stays muted)") { sink.volume = 0 },
        ]
    }
    let tStream = HostClock.now()
    var pending = events.sorted { $0.at < $1.at }
    var lastStatus = tStream
    var droppedOut = false
    while HostClock.now() - tStream < seconds && !interruption.isSet {
        let now = HostClock.now() - tStream
        while let e = pending.first, e.at <= now { pending.removeFirst(); run.mark(e.name); e.action() }
        if HostClock.now() - lastStatus >= 5 {
            lastStatus = HostClock.now()
            print(String(format: "  [%6.2f s] %@ · %@", run.elapsed, sink.statistics, "\(sink.state)"))
        }
        if case .failed = sink.state { droppedOut = true; break }
        pumpMain(for: 0.05)
    }
    let streamed = HostClock.now() - tStream
    let timingRecords = sink.recentTimingRequests()
    let keep = sink.keepAliveStatistics
    let events2 = sink.receiverEvents
    run.mark("stop (FLUSH, TEARDOWN stream + session)")
    run.stopSink()
    run.source.stop()
    recordEnd(clean: !droppedOut, setup: run.sink.lastConnectDiagnostics?.setupSessionSeconds)

    print("Results")
    let t = run.totals
    checks.info(String(format: "streamed %.1f s; state %@", streamed, "\(sink.state)"))
    checks.info("states: " + run.states.map { String(format: "%.2fs %@", $0.0, "\($0.1)") }.joined(separator: " → "))
    checks.info("audio packets sent \(t.packetsSent), sync packets \(t.syncPackets), re-anchors \(t.reanchors), late-filled \(t.lateFillPackets), send errors \(t.sendErrors)")
    let last = run.statsLog.last ?? AirPlayStreamStatistics()
    checks.info("withheld \(t.packetsSimulatedLost); receiver resend requests \(t.resendRequests) naming \(last.resendPacketsRequested) packets, resent \(t.packetsResent), too late to resend \(last.resendsTooLate), unrecoverable \(t.resendMisses), suppressed repeats \(t.resendsSuppressed)")
    checks.info(String(format: "send-ahead %.0f ms, declared latency %d frames", last.sendAhead * 1000, last.declaredLatencyFrames))
    checks.info(String(format: "pacing p99 %.0f µs, max %.0f µs, max gap %.1f ms", t.pacingP99 * 1e6, t.pacingMax * 1e6, t.maxPacketGap * 1e3))
    checks.info("keep-alive (POST /feedback): \(keep.ok) ok, \(keep.failed) failed, " + String(format: "RTT last %.1f ms, max %.1f ms", keep.lastRTT * 1e3, keep.maxRTT * 1e3))
    checks.info("event channel requests from the receiver: \(events2.count) \(events2)")
    // Timing exchange as seen from here: the receiver asks, we answer from HostClock. Its
    // transmit stamps against our kernel receive stamps give offset + one-way delay; the
    // spread of that series bounds the delay jitter, its slope is the clock-rate difference.
    checks.info("timing requests answered: \(t.timingRequests)")
    for r in Array(timingRecords.prefix(3)) + Array(timingRecords.suffix(3)) {
        checks.info(String(format: "  timing request: receiver transmit stamp 0x%016llx (%.6f s on the NTP scale), our receive %.6f s",
                           r.receiverTransmitNTP, NTPClock.hostSeconds(ntp: r.receiverTransmitNTP), r.receivedAt))
    }
    if timingRecords.count >= 3 {
        let pts = timingRecords.map { (x: $0.receivedAt, y: $0.receivedAt - NTPClock.hostSeconds(ntp: $0.receiverTransmitNTP)) }
        let n = Double(pts.count)
        let mx = pts.map(\.x).reduce(0, +) / n, my = pts.map(\.y).reduce(0, +) / n
        let sxx = pts.map { ($0.x - mx) * ($0.x - mx) }.reduce(0, +)
        let slope = sxx > 0 ? pts.map { ($0.x - mx) * ($0.y - my) }.reduce(0, +) / sxx : 0
        let resid = pts.map { $0.y - (my + slope * ($0.x - mx)) }
        let rms = (resid.map { $0 * $0 }.reduce(0, +) / n).squareRoot()
        let intervals = zip(pts.dropFirst(), pts).map { $0.x - $1.x }.sorted()
        // Robust to the receiver switching clocks: consecutive pairs only.
        var pairDiffs: [Double] = []
        var jumps = 0
        for (a, b) in zip(timingRecords, timingRecords.dropFirst()) {
            let d = (NTPClock.hostSeconds(ntp: b.receiverTransmitNTP) - NTPClock.hostSeconds(ntp: a.receiverTransmitNTP)) - (b.receivedAt - a.receivedAt)
            if abs(d) < 0.5 { pairDiffs.append(d) } else { jumps += 1 }
        }
        let sorted = pairDiffs.map(abs).sorted()
        if !sorted.isEmpty {
            let rate = pairDiffs.reduce(0, +) / max(1e-9, zip(timingRecords, timingRecords.dropFirst()).map { $1.receivedAt - $0.receivedAt }.reduce(0, +))
            checks.info(String(format: "consecutive timing requests: %d pairs, |Δtheirs − Δours| median %.0f µs, p95 %.0f µs, max %.0f µs (one-way delay jitter + clock drift); "
                               + "%d clock jump(s) in the receiver's stamps; mean rate difference ≈ %+.1f ppm",
                               sorted.count, sorted[sorted.count / 2] * 1e6, sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))] * 1e6,
                               sorted.last! * 1e6, jumps, rate * 1e6))
        }
        // Once the receiver has locked its NTP clock to ours its transmit stamps are on our clock:
        // our receive time − its stamp = one-way delay (it → us) + its clock-offset error.
        let locked = timingRecords.map { $0.receivedAt - NTPClock.hostSeconds(ntp: $0.receiverTransmitNTP) }.filter { abs($0) < 0.5 }.sorted()
        if locked.count >= 3 {
            checks.info(String(format: "requests stamped on our clock (receiver locked): %d; our receive − its stamp min %.2f / median %.2f / max %.2f ms",
                               locked.count, locked.first! * 1e3, locked[locked.count / 2] * 1e3, locked.last! * 1e3))
        }
        if abs(slope) < 1e-3 {
            checks.info(String(format: "receiver clock vs ours over %d requests: rate difference %+.1f ppm, residual jitter rms %.0f µs, max %.0f µs; request interval median %.2f s",
                               pts.count, slope * 1e6, rms * 1e6, (resid.map(abs).max() ?? 0) * 1e6, intervals[intervals.count / 2]))
        } else {
            checks.info(String(format: "receiver transmit stamps are not one steady clock (fit slope %.3g) — not analysable; request interval median %.2f s",
                               slope, intervals[intervals.count / 2]))
        }
    }
    for l in run.notes { _ = l }
    checks.check(!droppedOut && streamed >= seconds - 1 || interruption.isSet, "stream ran for the requested time without dropping out")
    checks.check(t.packetsSent > Int(streamed * 100), "audio packets were sent (\(t.packetsSent))")
    checks.check(t.timingRequests > 0, "the receiver used the NTP timing exchange (\(t.timingRequests) requests)")
    checks.check(t.sendErrors == 0, "no UDP send errors")
    checks.check(keep.failed == 0 && keep.ok > 0, "keep-alives answered")
    if t.packetsSimulatedLost > 0 {
        checks.check(t.resendRequests > 0 && t.packetsResent >= t.packetsSimulatedLost,
                     "receiver requested the withheld packets (\(t.packetsResent)/\(t.packetsSimulatedLost) resent) — evidence it decrypts and sequences our audio")
    }
    checks.check(run.states.last?.1 == .idle, "torn down cleanly (state idle)")
    print(checks.failures == 0 ? "PASS" : "FAILED: \(checks.failures) check(s)")
    return checks.failures == 0 ? 0 : 1
}
