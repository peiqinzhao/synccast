import AirPlayKit
import Foundation
import SyncCastCore

// MARK: - Helpers for driving async API from the probe's main thread

func pumpMain(for seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.01))) }
}

final class ResultBox<T>: @unchecked Sendable { var value: Result<T, Error>? }

func runAsync<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.value = .success(try await body()) } catch { box.value = .failure(error) }
        sem.signal()
    }
    while sem.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    return try box.value!.get()
}

struct Summary {
    var n = 0, mean = 0.0, min = 0.0, max = 0.0, p05 = 0.0, p50 = 0.0, p95 = 0.0
    init(_ xs: [Double]) {
        guard !xs.isEmpty else { return }
        let s = xs.sorted()
        n = s.count
        mean = s.reduce(0, +) / Double(n)
        min = s.first!; max = s.last!
        func q(_ p: Double) -> Double { s[Swift.min(n - 1, Swift.max(0, Int((Double(n - 1) * p).rounded())))] }
        p05 = q(0.05); p50 = q(0.5); p95 = q(0.95)
    }
    func ms(_ label: String) -> String {
        n == 0 ? "\(label): no samples"
            : String(format: "%@: n=%d mean %+.3f ms, median %+.3f, p5 %+.3f, p95 %+.3f, min %+.3f, max %+.3f",
                     label, n, mean * 1e3, p50 * 1e3, p05 * 1e3, p95 * 1e3, min * 1e3, max * 1e3)
    }
}

final class Checks {
    private(set) var failures = 0
    func check(_ ok: Bool, _ what: String) {
        if ok { print("  ok    \(what)") } else { failures += 1; print("  FAIL  \(what)") }
    }
    func info(_ s: String) { print("        \(s)") }
}

// MARK: - Stream run

struct ScenarioEvent {
    let at: Double
    let name: String
    let action: () -> Void
}

final class StreamRun {
    let device: AirPlayDevice
    let sink: AirPlaySink
    let timeline: AudioTimeline
    let context: PlaybackContext
    let source: SyntheticSource
    var states: [(Double, SinkState)] = []
    private(set) var executed: [(t: Double, name: String)] = []
    private let start = HostClock.now()
    private let stateLock = NSLock()
    /// Snapshots of the sink taken right before each stop (the sink forgets its records on stop).
    private(set) var packetLog: [AirPlayPacketRecord] = []
    private(set) var syncLog: [AirPlaySyncRecord] = []
    private(set) var statsLog: [AirPlayStreamStatistics] = []
    private(set) var notes: [String] = []

    convenience init(device: AirPlayDevice, password: String?, signal: SyntheticSource.Signal, ppm: Double,
                     delay: Double, options: AirPlaySinkOptions) {
        let timeline = AudioTimeline(sampleRate: 44_100)
        self.init(device: device, password: password, options: options,
                  context: PlaybackContext(timeline: timeline, presentationDelay: delay),
                  source: SyntheticSource(timeline: timeline, signal: signal, ppm: ppm))
    }

    /// Several runs may share one context/source (several speakers on one timeline).
    init(device: AirPlayDevice, password: String?, options: AirPlaySinkOptions, context: PlaybackContext,
         source: SyntheticSource) {
        self.device = device
        sink = AirPlaySink(device: device, password: password)
        sink.options = options
        timeline = context.timeline
        self.context = context
        self.source = source
        sink.onStateChange = { [weak self] s in
            guard let self else { return }
            self.stateLock.lock(); self.states.append((HostClock.now() - self.start, s)); self.stateLock.unlock()
        }
    }

    var elapsed: Double { HostClock.now() - start }

    func mark(_ name: String) {
        executed.append((HostClock.now(), name))
        print(String(format: "  [%6.2f s] %@", elapsed, name))
    }

    func startSink() throws {
        let sink = self.sink, context = self.context
        try runAsync { try await sink.start(context: context) }
        notes = sink.sessionNotes
    }

    func stopSink() {
        snapshot()
        let sink = self.sink
        _ = try? runAsync { await sink.stop() }
    }

    func snapshot() {
        packetLog += sink.recentPackets()
        syncLog += sink.recentSyncPackets()
        if let st = sink.streamStatistics { statsLog.append(st) }
    }

    /// Runs `events` (relative times, seconds) and returns after `duration`.
    func run(events: [ScenarioEvent], duration: Double) {
        let t0 = HostClock.now()
        var pending = events.sorted { $0.at < $1.at }
        var lastStatus = t0
        while HostClock.now() - t0 < duration {
            let now = HostClock.now() - t0
            while let e = pending.first, e.at <= now {
                pending.removeFirst()
                mark(e.name)
                e.action()
            }
            if HostClock.now() - lastStatus >= 5 {
                lastStatus = HostClock.now()
                print(String(format: "  [%6.2f s] %@", elapsed, sink.statistics))
            }
            pumpMain(for: 0.02)
        }
    }

    /// Combined totals across the sessions of this run.
    var totals: AirPlayStreamStatistics {
        var t = AirPlayStreamStatistics()
        for s in statsLog {
            t.packetsSent += s.packetsSent
            t.packetsSimulatedLost += s.packetsSimulatedLost
            t.resendRequests += s.resendRequests
            t.packetsResent += s.packetsResent
            t.resendMisses += s.resendMisses
            t.resendsSuppressed += s.resendsSuppressed
            t.timingRequests += s.timingRequests
            t.syncPackets += s.syncPackets
            t.lateFillPackets += s.lateFillPackets
            t.reanchors += s.reanchors
            t.catchUpPackets += s.catchUpPackets
            t.dataGatedPackets += s.dataGatedPackets
            t.sendErrors += s.sendErrors
            t.pacingSamples += s.pacingSamples
            t.pacingMean += s.pacingMean * Double(s.pacingSamples)
            t.pacingP99 = max(t.pacingP99, s.pacingP99)
            t.pacingMax = max(t.pacingMax, s.pacingMax)
            t.maxPacketGap = max(t.maxPacketGap, s.maxPacketGap)
        }
        if t.pacingSamples > 0 { t.pacingMean /= Double(t.pacingSamples) }
        return t
    }

    /// Intended audible time of timeline frame `f` as delivered around `readAt`: among packets
    /// containing f, the one whose intended time is closest to when the frame actually came out.
    func intendedAudibleTime(frame f: Int64, near readAt: Double) -> Double? {
        var best: Double?
        for r in packetLog where r.fromTimeline && f >= r.frame && f < r.frame + 352 {
            let a = r.audibleAt + Double(f - r.frame) / 44_100
            if best == nil || abs(a - readAt) < abs(best! - readAt) { best = a }
        }
        return best
    }
}

func printStreamTotals(_ run: StreamRun, _ checks: Checks, expectLoss: Bool, maxPacingP99: Double = 0.002) {
    let t = run.totals
    print("Sender")
    checks.info("notes: \(run.notes.joined(separator: "; "))")
    checks.info("states: " + run.states.map { String(format: "%.2fs %@", $0.0, "\($0.1)") }.joined(separator: " → "))
    checks.info("packets sent \(t.packetsSent), sync packets \(t.syncPackets), timing requests answered \(t.timingRequests)")
    checks.info("resend requests \(t.resendRequests), packets resent \(t.packetsResent), repeat requests not answered \(t.resendsSuppressed), misses \(t.resendMisses), withheld (simulated loss) \(t.packetsSimulatedLost)")
    checks.info(String(format: "pacing (actual − scheduled send): n=%d mean %.1f µs, p99 %.0f µs, max %.0f µs; max gap between packets %.1f ms",
                       t.pacingSamples, t.pacingMean * 1e6, t.pacingP99 * 1e6, t.pacingMax * 1e6, t.maxPacketGap * 1e3))
    checks.info("catch-up packets \(t.catchUpPackets), capture-gated \(t.dataGatedPackets), late-filled \(t.lateFillPackets), re-anchors \(t.reanchors), send errors \(t.sendErrors)")
    checks.info("volume commands sent \(run.sink.volumeCommandsSent)")
    checks.check(t.packetsSent > 0, "audio packets were sent")
    checks.check(t.timingRequests > 0, "receiver timing requests were answered")
    checks.check(t.pacingSamples > 0 && t.pacingP99 <= maxPacingP99,
                 String(format: "pacing p99 %.0f µs ≤ %.0f µs", t.pacingP99 * 1e6, maxPacingP99 * 1e6))
    checks.check(t.sendErrors == 0, "no UDP send errors")
    if expectLoss {
        checks.check(t.resendRequests > 0 && t.packetsResent >= t.packetsSimulatedLost,
                     "every withheld packet was requested and resent (\(t.packetsResent)/\(t.packetsSimulatedLost))")
    }
}
