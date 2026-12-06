import AirPlayKit
import Darwin
import Foundation
import LocalOutputKit
import os
import ReceiverKit
import SyncCastCore

// MARK: - Main-thread helpers

final class ResultBox<T>: @unchecked Sendable { var value: Result<T, Error>? }

/// Runs async work to completion from the main thread while keeping the main run loop (and so
/// the main actor / main queue) serviced.
func pumpAwait<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.value = .success(try await body()) } catch { box.value = .failure(error) }
        sem.signal()
    }
    while sem.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    return try box.value!.get()
}

/// Sleeps on the main run loop until host time `t`.
func pump(until t: Double) {
    while HostClock.now() < t { RunLoop.main.run(until: Date(timeIntervalSinceNow: min(0.02, max(0.001, t - HostClock.now())))) }
}

func pump(for seconds: Double) { pump(until: HostClock.now() + seconds) }

/// Blocking wait for async work that does not need the main thread.
func blocking<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.value = .success(try await body()) } catch { box.value = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try box.value!.get()
}

// MARK: - Devices

enum DeviceError: Error, CustomStringConvertible {
    case notFound(String), refused(String), noneUsable
    var description: String {
        switch self {
        case .notFound(let q): return "output device '\(q)' not found"
        case .refused(let why): return why
        case .noneUsable:
            return "no usable output device: this scenario needs a wired, output-only device (built-in, USB, DisplayPort "
                + "or HDMI) that is neither the default output nor headphones (two for cross-device) — see "
                + "`e2e-probe devices`, or name them with --device / --device2"
        }
    }
}

/// Only physical, wired, output-only, non-default devices — never the user's headphones,
/// virtual devices or Bluetooth, nor anything with input streams (IO on such a device can wait
/// minutes in coreaudiod for a microphone-permission decision).
func safeDevice(_ query: String) throws -> OutputDevice {
    guard !query.isEmpty else { throw DeviceError.noneUsable }
    let all = OutputDeviceCatalog().devices()
    guard let d = all.first(where: { $0.name == query }) ?? all.first(where: { $0.uid == query })
            ?? all.first(where: { $0.name.localizedCaseInsensitiveContains(query) }) else {
        throw DeviceError.notFound(query)
    }
    let allowed: Set<OutputDevice.Transport> = [.displayPort, .hdmi, .builtIn, .usb]
    let inputs = hasInputStreams(d)
    guard allowed.contains(d.transport), !d.isDefaultOutput, !d.name.localizedCaseInsensitiveContains("headphone"), !inputs else {
        throw DeviceError.refused("refusing to use '\(d.name)' (\(d.transport.displayName)\(d.isDefaultOutput ? ", default output" : "")"
                                  + "\(inputs ? ", has inputs" : "")) for tests")
    }
    return d
}

/// Devices scenarios use when none is named, built-in first: a display's audio endpoint drops
/// out while the display sleeps.
func usableDevices() -> [OutputDevice] {
    let usable = OutputDeviceCatalog().devices().filter { (try? safeDevice($0.uid))?.uid == $0.uid }
    let order: [OutputDevice.Transport] = [.builtIn, .usb, .displayPort, .hdmi]
    return order.flatMap { t in usable.filter { $0.transport == t } }
}

private func hasInputStreams(_ d: OutputDevice) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(d.deviceID), &addr, 0, nil, &size) == noErr else { return true }
    return size > 0
}

// MARK: - A local output sink that can never make a sound, with diagnostics attached

/// Wraps a `LocalOutputSink` whose volume is pinned to 0 (digital silence reaches the hardware;
/// the pre-gain `OutputTap` still sees the signal). Volume requests — e.g. the receiver applying
/// the sender's AirPlay volume — are recorded and ignored.
final class TappedSink: AudioSink, @unchecked Sendable {
    let inner: LocalOutputSink
    let tap: OutputTap
    let trace: RenderTrace
    let label: String
    let createdAt = HostClock.now()
    let descriptor: SinkDescriptor
    private let lock = OSAllocatedUnfairLock(initialState: [Float]())

    init(device: OutputDevice, label: String, seconds: Double) {
        inner = LocalOutputSink(device: device)
        inner.volume = 0
        tap = OutputTap(seconds: max(5, seconds), sampleRate: max(device.nominalSampleRate, 44_100))
        trace = RenderTrace(capacity: max(4096, Int(seconds * 220)))
        inner.outputTap = tap
        inner.trace = trace
        self.label = label
        descriptor = SinkDescriptor(id: "\(device.uid)#\(label)", name: "\(device.name) [\(label)]", kind: .local)
    }

    var state: SinkState { inner.state }
    private let control = OSAllocatedUnfairLock(initialState: Control())
    private struct Control {
        var context: PlaybackContext?
        var stopped = true
        var handler: ((SinkState) -> Void)?
        var failures: [(t: Double, why: String)] = []
        var restarts = 0
        var carriedUnderruns = 0
        var carriedRelocks = 0
    }
    /// Restart the device IO when it fails (e.g. a DisplayPort monitor re-enumerating its audio
    /// device), as the app is expected to; failures are recorded for the report.
    var autoRestart = true

    var onStateChange: ((SinkState) -> Void)? {
        get { control.withLock { $0.handler } }
        set { control.withLock { $0.handler = newValue } }
    }
    var failures: [(t: Double, why: String)] { control.withLock { $0.failures } }
    var restarts: Int { control.withLock { $0.restarts } }

    var volume: Float {
        get { 0 }
        set { lock.withLock { $0.append(newValue) } }
    }
    var requestedVolumes: [Float] { lock.withLock { $0 } }
    var syncOffset: Double {
        get { inner.syncOffset }
        set { inner.syncOffset = newValue }
    }
    var requiredDelay: Double { inner.requiredDelay }
    var statistics: String { inner.statistics }

    func start(context: PlaybackContext) async throws {
        inner.volume = 0
        control.withLock { $0.context = context; $0.stopped = false }
        inner.onStateChange = { [weak self] s in self?.stateChanged(s) }
        try await inner.start(context: context)
    }

    func stop() async {
        control.withLock { $0.stopped = true }
        await inner.stop()
    }

    private func stateChanged(_ s: SinkState) {
        let (handler, stopped) = control.withLock { c -> (((SinkState) -> Void)?, Bool) in
            if case .failed(let why) = s { c.failures.append((HostClock.now(), why)) }
            return (c.handler, c.stopped)
        }
        handler?(s)
        if case .failed(let why) = s, autoRestart, !stopped {
            Log.warn("e2e", "\(label): sink failed (\(why)); restarting when the device is back")
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            let (ctx, stopped) = self.control.withLock { ($0.context, $0.stopped) }
            guard let ctx, !stopped, case .failed = self.inner.state else { return }
            let st = self.inner.lockStatus
            Task.detached {
                do {
                    try await self.inner.start(context: ctx)
                    self.control.withLock { c in
                        c.restarts += 1
                        c.carriedUnderruns += st?.underruns ?? 0
                        c.carriedRelocks += st?.relocks ?? 0
                    }
                    Log.info("e2e", "\(self.label): sink restarted")
                } catch {
                    // The failure is reported through the state handler, which reschedules.
                }
            }
        }
    }

    /// Stops the device IO (idempotent) and decodes the markers it rendered.
    func finish() -> SinkResult {
        let inner = self.inner
        control.withLock { $0.stopped = true }
        try? blocking { await inner.stop() }
        let ctl = control.withLock { $0 }
        let samples = tap.samples()
        let blocks = tap.blocks()
        var rejected = 0
        let rate = blocks.first?.framesPerSecond ?? inner.device.nominalSampleRate
        let found = Markers.detect(samples, rate: rate, rejected: &rejected)
        var hits: [Hit] = []
        hits.reserveCapacity(found.count)
        for d in found {
            if let t = tap.audibleTime(ofSample: d.sample, blocks: blocks) { hits.append(Hit(id: d.id, t: t)) }
        }
        // A lost packet can blank two identity bits of one marker and leave the parity intact:
        // keep a marker only if its id is consistent with a neighbour in time (ids advance by one
        // per 0.2 s of programme while playback is continuous).
        let period = Double(Markers.period) / 44_100
        func consistent(_ a: Hit, _ b: Hit) -> Bool {
            let dt = b.t - a.t
            return abs(dt) < 1.5 && abs(Double(b.id - a.id) - dt / period) < 0.25
        }
        var kept: [Hit] = []
        for (i, h) in hits.enumerated() {
            let prevOK = i > 0 && consistent(hits[i - 1], h)
            let nextOK = i + 1 < hits.count && consistent(h, hits[i + 1])
            if prevOK || nextOK { kept.append(h) } else { rejected += 1 }
        }
        hits = kept
        let st = inner.lockStatus
        let entries = trace.snapshot()
        let lockedErr = entries.filter { $0.mode == DriftLockedRenderer.Mode.locked.rawValue }.map(\.errorSeconds)
        let lat = inner.latency
        return SinkResult(label: label, device: inner.device.name, hits: hits, rejected: rejected,
                          underruns: (st?.underruns ?? 0) + ctl.carriedUnderruns, relocks: (st?.relocks ?? 0) + ctl.carriedRelocks,
                          tapFull: tap.isFull, recordedSeconds: Double(samples.count) / max(rate, 1),
                          lockErrorRMS: lockedErr.rms, lockErrorMax: lockedErr.maxAbs,
                          latencyMs: (lat?.presentationSeconds ?? 0) * 1000, ioLeadMs: (lat?.ioLeadSeconds ?? 0) * 1000,
                          deviceRate: rate, firstAudio: entries.first { $0.mode != 0 }?.outputHostTime ?? 0,
                          relockTimes: relockTimes(entries), restarts: ctl.restarts,
                          failureTimes: ctl.failures.map(\.t))
    }

    private func relockTimes(_ e: [RenderTrace.Entry]) -> [Double] {
        var out: [Double] = []
        var last: Int32 = 0
        for x in e where x.relocks != last { out.append(x.outputHostTime); last = x.relocks }
        return out
    }
}

struct Hit: Codable { var id: Int; var t: Double }

struct SinkResult: Codable {
    var label: String
    var device: String
    var hits: [Hit]
    var rejected: Int
    var underruns: Int
    var relocks: Int
    var tapFull: Bool
    var recordedSeconds: Double
    var lockErrorRMS: Double
    var lockErrorMax: Double
    var latencyMs: Double
    var ioLeadMs: Double
    var deviceRate: Double
    var firstAudio: Double
    var relockTimes: [Double]
    var restarts = 0
    var failureTimes: [Double] = []

    static func merge(_ parts: [SinkResult], label: String) -> SinkResult {
        guard var r = parts.first else {
            return SinkResult(label: label, device: "-", hits: [], rejected: 0, underruns: 0, relocks: 0, tapFull: false,
                              recordedSeconds: 0, lockErrorRMS: .nan, lockErrorMax: .nan, latencyMs: 0, ioLeadMs: 0,
                              deviceRate: 0, firstAudio: 0, relockTimes: [])
        }
        r.label = label
        for p in parts.dropFirst() {
            r.hits += p.hits; r.rejected += p.rejected; r.underruns += p.underruns; r.relocks += p.relocks
            r.tapFull = r.tapFull || p.tapFull; r.recordedSeconds += p.recordedSeconds
            r.lockErrorMax = max(r.lockErrorMax, p.lockErrorMax); r.relockTimes += p.relockTimes
            r.restarts += p.restarts; r.failureTimes += p.failureTimes
        }
        r.hits.sort { $0.t < $1.t }
        return r
    }
}

// MARK: - Receiver (in this process)

/// TXT record our receiver advertises (so AirPlayKit classifies it as a SyncCast Satellite).
let satelliteTXT: [String: String] = [
    "txtvers": "1", "ch": "2", "cn": "0,1", "et": "0,1", "ek": "1", "sr": "44100", "ss": "16", "tp": "UDP",
    "vn": "65537", "vs": "105.1", "md": "0,1,2", "pw": "false", "sv": "false", "da": "true", "sf": "0x4",
    "am": "SyncCastSatellite",
]

func satelliteDevice(id: String, name: String, port: UInt16) -> AirPlayDevice {
    AirPlayDevice(id: id, name: name, hostName: "127.0.0.1", port: Int(port), txt: satelliteTXT, isThisMac: true)
}

/// A `RAOPReceiver` whose every session plays into a fresh silent `TappedSink` on `device`.
final class ReceiverHost: @unchecked Sendable {
    let label: String
    let device: OutputDevice
    let deviceID: String
    let impairment: NetworkImpairment?
    private(set) var receiver: RAOPReceiver!
    private(set) var port: UInt16 = 0
    private let sinksLock = OSAllocatedUnfairLock(initialState: [TappedSink]())
    /// Host time until which taps must be able to record.
    var recordUntil: Double

    init(label: String, device: OutputDevice, deviceID: String, impairment: NetworkImpairment?, recordUntil: Double) {
        self.label = label
        self.device = device
        self.deviceID = deviceID
        self.impairment = impairment
        self.recordUntil = recordUntil
        receiver = makeReceiver(port: 0)
    }

    private func makeReceiver(port: UInt16) -> RAOPReceiver {
        var cfg = ReceiverConfiguration(name: "e2e \(label)", port: port, deviceID: deviceID)
        cfg.advertise = false
        cfg.impairment = impairment
        return RAOPReceiver(configuration: cfg) { [weak self] in
            guard let self else { fatalError("receiver host gone") }
            let n = self.sinksLock.withLock { $0.count }
            let s = TappedSink(device: self.device, label: "\(self.label)#\(n + 1)",
                               seconds: self.recordUntil - HostClock.now() + 10)
            self.sinksLock.withLock { $0.append(s) }
            return s
        }
    }

    func start() throws {
        try receiver.start()
        port = receiver.port
    }

    func stop() { receiver.stop() }

    /// Stops the receiver and starts a new instance on the same port (a Satellite restarting).
    func restart(after pause: Double) throws {
        receiver.stop()
        usleep(useconds_t(pause * 1e6))
        receiver = makeReceiver(port: port)
        try receiver.start()
    }

    var airplayDevice: AirPlayDevice { satelliteDevice(id: deviceID, name: "e2e \(label)", port: port) }
    var timeline: AudioTimeline? { receiver.activeTimeline }
    var sinks: [TappedSink] { sinksLock.withLock { $0 } }
    var currentSink: TappedSink? { sinks.last }
    /// Hands over (and forgets) the sinks created so far — lets a caller analyse a finished
    /// session and release its recording.
    func takeSinks() -> [TappedSink] { sinksLock.withLock { let s = $0; $0.removeAll(); return s } }
    var statistics: StreamStatistics? { receiver.streamStatistics }

    func finish() -> SinkResult {
        receiver.stop()
        let results = sinks.map { $0.finish() }
        return SinkResult.merge(results, label: label)
    }
}

// MARK: - Mapping sampler (in-process receivers only)

/// Samples, 10× a second, the receiver's published mapping against the sender's intention for
/// the frames being played now: error = receiver.hostTime(rtp) − sender's intended audible time.
/// This is everything before the receiver's output sink (clock estimate, sync tracking).
/// Requires the sink's first RTP time to be small (no 32-bit wrap): see `initialRTPTime`.
final class MappingSampler: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [(t: Double, e: Double)]())
    private let stopFlag = OSAllocatedUnfairLock(initialState: false)
    private let done = DispatchSemaphore(value: 0)

    init(host: ReceiverHost, sink: AirPlaySink) {
        Thread { [self] in
            while !stopFlag.withLock({ $0 }) {
                usleep(100_000)
                let now = HostClock.now()
                guard let tl = host.timeline else { continue }
                let m = tl.mapping
                guard m.isValid else { continue }
                let recs = sink.recentPackets()
                var best: AirPlayPacketRecord?
                for r in recs where r.fromTimeline && abs(r.audibleAt - now) < 0.05 {
                    if best == nil || abs(r.audibleAt - now) < abs(best!.audibleAt - now) { best = r }
                }
                guard let b = best else { continue }
                let e = m.hostTime(atFrame: Double(b.rtp)) - b.audibleAt
                if abs(e) < 1 { lock.withLock { $0.append((now, e)) } }
            }
            done.signal()
        }.start()
    }

    func stop() -> [Pair] {
        stopFlag.withLock { $0 = true }
        done.wait()
        return lock.withLock { $0 }.map { Pair(id: 0, t: $0.t, d: $0.e) }
    }
}

// MARK: - Receiver in a child process (shares nothing with the sender but the network and the clock)

final class ChildReceiver {
    let label: String
    let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let outURL: URL
    private let lines = OSAllocatedUnfairLock(initialState: [String]())
    private(set) var port: UInt16 = 0
    let deviceID: String

    init(label: String, device: OutputDevice, deviceID: String, seconds: Double, impairment: String?, workdir: URL) throws {
        self.label = label
        self.deviceID = deviceID
        let safe = String(label.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        outURL = workdir.appendingPathComponent("child-\(safe)-\(getpid()).json")
        try? FileManager.default.removeItem(at: outURL)
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        process.executableURL = exe.path.hasPrefix("/") ? exe : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(CommandLine.arguments[0])
        var args = ["child-receiver", "--label", label, "--device", device.uid, "--device-id", deviceID,
                    "--seconds", String(seconds), "--out", outURL.path]
        if let impairment { args += ["--impair", impairment] }
        if verbose { args.append("--verbose") }
        process.arguments = args
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.standardError
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            self?.lines.withLock { $0 += s.split(separator: "\n").map(String.init) }
        }
        try process.run()
        let deadline = HostClock.now() + 10
        while HostClock.now() < deadline {
            if let l = lines.withLock({ $0.first { $0.hasPrefix("READY ") } }), let p = UInt16(l.dropFirst(6)) { port = p; break }
            pump(for: 0.02)
        }
        guard port != 0 else {
            process.terminate()
            throw DeviceError.refused("child receiver did not become ready: \(lines.withLock { $0 })")
        }
    }

    var airplayDevice: AirPlayDevice { satelliteDevice(id: deviceID, name: "e2e \(label) (child)", port: port) }

    func finish() -> (SinkResult, [String]) {
        stdinPipe.fileHandleForWriting.write("stop\n".data(using: .utf8)!)
        let deadline = HostClock.now() + 60
        while process.isRunning && HostClock.now() < deadline { pump(for: 0.05) }
        if process.isRunning { process.terminate() }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        let notes = lines.withLock { $0 }.filter { !$0.hasPrefix("READY") }
        guard let data = try? Data(contentsOf: outURL), let r = try? JSONDecoder().decode(SinkResult.self, from: data) else {
            return (SinkResult.merge([], label: label), notes + ["child produced no result"])
        }
        try? FileManager.default.removeItem(at: outURL)
        return (r, notes)
    }
}

/// `e2e-probe child-receiver …`: the receiver side alone, in its own process.
func childReceiverMain(_ opts: Options) -> Int32 {
    guard let devName = opts.value("--device"), let out = opts.value("--out"),
          let id = opts.value("--device-id") else { print("child: missing arguments"); return 2 }
    let seconds = Double(opts.value("--seconds") ?? "60") ?? 60
    let label = opts.value("--label") ?? "child"
    var impairment: NetworkImpairment?
    if let spec = opts.value("--impair") { impairment = NetworkImpairment(spec: spec) }
    let device: OutputDevice
    do { device = try safeDevice(devName) } catch { print("child: \(error)"); return 2 }
    let host = ReceiverHost(label: label, device: device, deviceID: id, impairment: impairment,
                            recordUntil: HostClock.now() + seconds + 20)
    do { try host.start() } catch { print("child: receiver start failed: \(error)"); return 1 }
    print("READY \(host.port)")
    fflush(stdout)
    let stopSem = DispatchSemaphore(value: 0)
    Thread {
        while let line = readLine() { if line.hasPrefix("stop") { break } }
        stopSem.signal()
    }.start()
    let deadline = HostClock.now() + seconds + 30
    while stopSem.wait(timeout: .now()) == .timedOut && HostClock.now() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    if let stats = host.statistics { print("receiver: \(stats.summary)") }
    print("sinks: \(host.sinks.map { "\($0.label): \($0.inner.statistics)" }.joined(separator: "; "))")
    let result = host.finish()
    do {
        try JSONEncoder().encode(result).write(to: URL(fileURLWithPath: out))
    } catch { print("child: cannot write result: \(error)"); return 1 }
    fflush(stdout)
    Log.flush()
    return 0
}

// MARK: - Device-list watcher (diagnostics)

import CoreAudio

/// Polls the HAL device list (and each device's IsAlive) and prints every change with a host
/// timestamp — to tell real device disappearances from spurious sink failures.
func watchDevices(seconds: Double) {
    func snapshot() -> [String: (id: UInt32, alive: UInt32)] {
        var out: [String: (UInt32, UInt32)] = [:]
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [:] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / 4)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
        if st != noErr { print("  device list query failed: \(st)") }
        for id in ids.prefix(Int(size) / 4) {
            var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            var name: Unmanaged<CFString>?
            var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            _ = withUnsafeMutablePointer(to: &name) { AudioObjectGetPropertyData(id, &a, 0, nil, &s, $0) }
            var alive: UInt32 = 0
            var s2 = UInt32(4)
            a.mSelector = kAudioDevicePropertyDeviceIsAlive
            AudioObjectGetPropertyData(id, &a, 0, nil, &s2, &alive)
            out[(name?.takeRetainedValue() as String?) ?? "#\(id)"] = (id, alive)
        }
        return out
    }
    let t0 = HostClock.now()
    var prev = snapshot()
    print("devices: " + prev.map { "\($0.key)=\($0.value.id)\($0.value.alive == 0 ? "(dead)" : "")" }.sorted().joined(separator: ", "))
    while HostClock.now() - t0 < seconds {
        usleep(20_000)
        let cur = snapshot()
        for (k, v) in cur where prev[k] == nil || prev[k]!.id != v.id || prev[k]!.alive != v.alive {
            print(String(format: "  [%7.2f s] %@ id %u alive %u", HostClock.now() - t0, k, v.id, v.alive))
        }
        for k in prev.keys where cur[k] == nil { print(String(format: "  [%7.2f s] %@ GONE", HostClock.now() - t0, k)) }
        prev = cur
    }
}
