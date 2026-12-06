import Darwin
import Foundation
import ReceiverKit
import SyncCastCore

/// `receiver-probe run`: a receiver with a virtual (measuring or WAV-recording) sink, printing
/// events and statistics — e.g. to try an iPhone: pick the advertised name in Control Center.
func runReceiver() -> Int32 {
    let name = option("--name") ?? "SyncCast Test"
    let port = UInt16(option("--port") ?? "0") ?? 0
    let seconds = Double(option("--seconds") ?? "0") ?? 0
    let sinkSpec = option("--sink") ?? "measure"
    var cfg = ReceiverConfiguration(name: name, port: port, password: option("--password"), deviceID: option("--device-id"))
    if let spec = option("--impair") {
        guard let imp = NetworkImpairment(spec: spec) else { print("bad --impair spec"); return 2 }
        cfg.impairment = imp
    }
    if flag("--preempt") { cfg.sessionPolicy = .preempt }

    var sinks: [MeasuringSink] = []
    var sessionCount = 0
    let receiver = RAOPReceiver(configuration: cfg) {
        sessionCount += 1
        let s = MeasuringSink(name: "probe sink \(sessionCount)")
        if sinkSpec.hasPrefix("wav:") {
            let path = String(sinkSpec.dropFirst(4))
            s.recordURL = URL(fileURLWithPath: sessionCount == 1 ? path : path.replacingOccurrences(of: ".wav", with: "-\(sessionCount).wav"))
        }
        DispatchQueue.main.async { sinks.append(s) }
        return s
    }
    receiver.onSessionChange = { s in
        print(s.map { "[event] session: \($0.senderName) @ \($0.senderAddress)" } ?? "[event] session ended")
    }
    receiver.onTrackInfoChange = { t in
        print("[event] track: \(t.title ?? "-") / \(t.artist ?? "-") / \(t.album ?? "-") artwork \(t.artwork?.count ?? 0) B")
    }
    receiver.onVolumeChange = { v in print(String(format: "[event] volume %.3f", v)) }
    receiver.onProgressChange = { a, b, c in print("[event] progress \(a)/\(b)/\(c) (\(String(format: "%.1f", Double(c &- a) / 44_100)) s)") }

    do { try receiver.start() } catch {
        print("start failed: \(error)")
        return 1
    }
    print("advertising \"\(receiver.serviceName)\" on port \(receiver.port)\(seconds > 0 ? " for \(Int(seconds)) s" : " until Ctrl-C")")

    var stop = false
    signal(SIGINT, SIG_IGN)
    let sigSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigSrc.setEventHandler { stop = true }
    sigSrc.resume()

    let start = HostClock.now()
    var nextReport = start + 5
    while !stop && (seconds <= 0 || HostClock.now() - start < seconds) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        if HostClock.now() >= nextReport {
            nextReport += 5
            let st = receiver.streamStatistics
            print("[stats] \(receiver.statistics)")
            if let st { print(String(format: "        latency %d frames (%.3f s), sync rate %+.2f ppm, sync re-anchors %d, clock steps %d, drops %d",
                                     st.latencyFrames, Double(st.latencyFrames) / 44_100, st.syncRatePPM, st.syncReanchors, st.clockSteps, st.dropped)) }
            if let s = sinks.last { print("[sink]  \(s.statistics)  \(stabilitySummary(s.results))") }
        }
    }
    receiver.stop()
    // Let the sinks' stop tasks finish (WAV header) before exiting.
    spin(until: HostClock.now() + 0.5)
    for s in sinks { print("[sink] \(s.descriptor.name): \(s.statistics)  \(stabilitySummary(s.results))") }
    Log.flush()
    return 0
}

/// Anchor stability from the sink's 1 Hz log: how much hostTime(fixed frame) wanders around
/// its linear trend within the last epoch, plus the mapping's rate.
func stabilitySummary(_ r: MeasuringSink.Results) -> String {
    guard let lastEpoch = r.anchorLog.last?.epoch else { return "" }
    let pts = r.anchorLog.filter { $0.epoch == lastEpoch }
    guard pts.count >= 3 else { return "" }
    let xs = pts.map { $0.time }, ys = pts.map { $0.hostOfRef }
    let mx = xs.mean, my = ys.mean
    var sxx = 0.0, sxy = 0.0
    for (x, y) in zip(xs, ys) { sxx += (x - mx) * (x - mx); sxy += (x - mx) * (y - my) }
    let slope = sxx > 0 ? sxy / sxx : 0
    let resid = zip(xs, ys).map { $0.1 - (my + slope * ($0.0 - mx)) }
    let fps = pts.last!.fps
    return String(format: "anchor wander %.1f µs rms / %.1f µs max over %d s (trend %+.2f µs/s), fps %.4f (%+.2f ppm)",
                  resid.rms * 1e6, resid.maxAbs * 1e6, pts.count, slope * 1e6, fps, (fps / 44_100 - 1) * 1e6)
}

/// `receiver-probe sender`: stream the test signal with the Swift test sender to a receiver.
func runSenderOnly() -> Int32 {
    guard let port = UInt16(option("--port") ?? "") else { print("--port required"); return 2 }
    var o = TestSender.Options()
    o.host = option("--host") ?? "127.0.0.1"
    o.port = port
    o.codec = TestSender.Codec(rawValue: option("--codec") ?? "alac") ?? .alac
    o.encrypt = !flag("--plain")
    o.password = option("--password")
    if let id = option("--device-id"), id.count == 12 {
        o.receiverDeviceID = stride(from: 0, to: 12, by: 2).map { UInt8(id[id.index(id.startIndex, offsetBy: $0)..<id.index(id.startIndex, offsetBy: $0 + 2)], radix: 16) ?? 0 }
    }
    let seconds = Double(option("--seconds") ?? "10") ?? 10
    let sender = TestSender(o)
    do { try sender.run(source: TestSignal.make(seconds: seconds).samples) } catch {
        print("sender failed: \(error)")
        return 1
    }
    print("statuses: \(sender.statusCodes)  Apple-Response verified: \(sender.appleResponseVerified)  resends \(sender.resentPackets)/\(sender.resendRequests)")
    return 0
}
