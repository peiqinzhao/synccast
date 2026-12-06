import AppKit
import ControlKit
import CoreAudio
import Foundation
import LocalOutputKit
import Network
import SyncCastCore

// Helpers for `--selftest`: real test senders (our airplay-probe, pyatv), DNS-SD checks, a safe
// device provider, and fake sinks for the output-controller logic tests.

// MARK: - Child processes

/// A child process whose stdout lines are collected (and optionally parsed).
final class ChildProcess: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var lines: [String] = []
    private var pending = Data()
    private var stdinPipe: Pipe?
    var onLine: ((String) -> Void)?

    init(executable: String, arguments: [String], withStdin: Bool = false) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        if withStdin {
            let p = Pipe()
            process.standardInput = p
            stdinPipe = p
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            var new: [String] = []
            self.lock.withLock {
                self.pending.append(d)
                while let nl = self.pending.firstIndex(of: 0x0A) {
                    new.append(String(decoding: self.pending[self.pending.startIndex..<nl], as: UTF8.self))
                    self.pending = Data(self.pending[(nl + 1)...])
                }
                self.lines += new
            }
            for l in new { self.onLine?(l) }
        }
        process.terminationHandler = { _ in out.fileHandleForReading.readabilityHandler = nil }
    }

    func start() throws { try process.run() }

    func send(_ line: String) {
        stdinPipe?.fileHandleForWriting.write(Data((line + "\n").utf8))
    }

    var output: [String] { lock.withLock { lines } }
    var isRunning: Bool { process.isRunning }
    var exitCode: Int32? { process.isRunning ? nil : process.terminationStatus }

    func terminate() { if process.isRunning { process.terminate() } }

    /// Waits for exit while keeping the main run loop alive.
    @MainActor
    func waitForExit(timeout: Double) async -> Int32? {
        let deadline = HostClock.now() + timeout
        while process.isRunning && HostClock.now() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return exitCode
    }
}

enum TestSenders {
    /// `airplay-probe` next to this executable (same build directory).
    static var airplayProbePath: String {
        let dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        return dir.appendingPathComponent("airplay-probe").path
    }

    /// Streams digital silence (`--silent`) from our own sender to 127.0.0.1:port.
    static func airplayProbe(port: UInt16, seconds: Int, volume: Float, password: String? = nil) -> ChildProcess {
        var args = ["--stream", "127.0.0.1:\(port)", "--seconds", String(seconds), "--silent", "--volume", String(volume), "--plain"]
        if let password { args += ["--password", password] }
        return ChildProcess(executable: airplayProbePath, arguments: args)
    }

    static let pyatvScript = #"""
import argparse, asyncio, json, sys
import pyatv
from pyatv.const import Protocol
from pyatv.conf import AppleTV, ManualService
from pyatv.interface import MediaMetadata

def emit(**kw):
    print(json.dumps(kw), flush=True)

async def commands(atv):
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)
    while True:
        line = await reader.readline()
        if not line:
            return
        parts = line.decode().split()
        if not parts:
            continue
        if parts[0] == "volume":
            try:
                await atv.audio.set_volume(float(parts[1]))
                emit(event="volume", value=float(parts[1]))
            except Exception as e:
                emit(event="error", message=repr(e))
        elif parts[0] == "stop":
            emit(event="stopping")
            return

async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int); p.add_argument("--id"); p.add_argument("--wav")
    p.add_argument("--props"); p.add_argument("--title"); p.add_argument("--artist"); p.add_argument("--album")
    p.add_argument("--artwork"); p.add_argument("--volume", type=float); p.add_argument("--password")
    a = p.parse_args()
    conf = AppleTV("127.0.0.1", "SyncCast Satellite Test")
    conf.add_service(ManualService(a.id, Protocol.RAOP, a.port, json.loads(a.props), password=a.password))
    atv = await pyatv.connect(conf, asyncio.get_running_loop())
    try:
        if a.volume is not None:
            await atv.audio.set_volume(a.volume)
        art = open(a.artwork, "rb").read() if a.artwork else None
        md = MediaMetadata(title=a.title, artist=a.artist, album=a.album, artwork=art)
        stream = asyncio.ensure_future(atv.stream.stream_file(a.wav, metadata=md))
        cmd = asyncio.ensure_future(commands(atv))
        emit(event="start")
        done, _ = await asyncio.wait({stream, cmd}, return_when=asyncio.FIRST_COMPLETED)
        if stream in done and stream.exception():
            emit(event="error", message=repr(stream.exception()))
        if not stream.done():
            stream.cancel()
        emit(event="done")
    finally:
        atv.close()

asyncio.run(main())
"""#

    /// pyatv streaming `seconds` of digital silence with metadata + artwork; commands on stdin
    /// ("volume <0-100>", "stop").
    static func pyatv(python: String, workDir: URL, port: UInt16, deviceID: String, seconds: Int, volumePercent: Double,
                      title: String, artist: String, album: String) throws -> ChildProcess {
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let script = workDir.appendingPathComponent("pyatv_satellite_driver.py")
        try pyatvScript.write(to: script, atomically: true, encoding: .utf8)
        let wav = workDir.appendingPathComponent("silence.wav")
        try silentWAV(seconds: seconds).write(to: wav)
        let art = workDir.appendingPathComponent("artwork.jpg")
        try testArtworkJPEG().write(to: art)
        let props = ["txtvers": "1", "ch": "2", "cn": "0,1", "et": "0,1", "sr": "44100", "ss": "16", "tp": "UDP",
                     "md": "0,1,2", "pw": "false", "am": "SyncCastSatellite"]
        let propsJSON = String(decoding: try JSONSerialization.data(withJSONObject: props), as: UTF8.self)
        return ChildProcess(executable: python, arguments: [
            "-I", script.path, "--port", String(port), "--id", deviceID, "--wav", wav.path, "--props", propsJSON,
            "--title", title, "--artist", artist, "--album", album, "--artwork", art.path, "--volume", String(volumePercent),
        ], withStdin: true)
    }

    static func silentWAV(seconds: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let dataBytes = UInt32(seconds * 44_100 * 4)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(2); u32(44_100); u32(44_100 * 4); u16(4); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        d.append(Data(count: Int(dataBytes)))
        return d
    }

    /// A 240×240 gradient JPEG (stand-in album art).
    static func testArtworkJPEG() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 240, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGradient(colors: [NSColor(hex: 0x1D976C), NSColor(hex: 0x2F80ED)])!.draw(in: NSRect(x: 0, y: 0, width: 240, height: 240), angle: 45)
        NSColor.white.withAlphaComponent(0.85).setFill()
        NSBezierPath(ovalIn: NSRect(x: 70, y: 70, width: 100, height: 100)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) ?? Data()
    }
}

// MARK: - DNS-SD (independent check of what is advertised)

enum DNSSDCheck {
    /// Instance names `dns-sd -B` reports for `type` within `seconds`.
    @MainActor
    static func browse(_ type: String = "_raop._tcp", seconds: Double = 2.5) async -> Set<String> {
        let child = ChildProcess(executable: "/usr/bin/dns-sd", arguments: ["-B", type, "local."])
        try? child.start()
        try? await Task.sleep(for: .seconds(seconds))
        child.terminate()
        _ = await child.waitForExit(timeout: 2)
        var counts: [String: Int] = [:]
        for line in child.output {
            guard let r = line.range(of: "\(type).") else { continue }
            let name = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
            if line.contains(" Add ") { counts[name, default: 0] += 1 }
            if line.contains(" Rmv ") { counts[name, default: 0] -= 1 }
        }
        return Set(counts.filter { $0.value > 0 }.keys)
    }

    /// `dns-sd -L` output (TXT record) for an instance.
    @MainActor
    static func lookup(_ instance: String, type: String = "_raop._tcp", seconds: Double = 2) async -> String {
        let child = ChildProcess(executable: "/usr/bin/dns-sd", arguments: ["-L", instance, type, "local."])
        try? child.start()
        try? await Task.sleep(for: .seconds(seconds))
        child.terminate()
        _ = await child.waitForExit(timeout: 2)
        return child.output.joined(separator: "\n")
    }
}

// MARK: - Devices

/// The real Core Audio catalog restricted to the two devices the live test may drive (see
/// `choose`), reporting the first as the default so the real default output is never touched;
/// can pretend a device was unplugged.
@MainActor
final class SafeTestDeviceProvider: DeviceProvider {
    /// The chosen devices' names, the pretend default first. Fewer than two: the live
    /// output-device tests are skipped.
    let safeNames: [String]
    /// Every output device seen when choosing, with the reason it was not chosen (for the note).
    let rejected: [String]
    var defaultName: String? { safeNames.first }

    var onChange: (() -> Void)?
    private let base = CoreAudioDeviceProvider()
    private(set) var hidden: Set<String> = []

    /// `requested`: names to use instead of the automatic choice (still subject to the rules).
    init(requested: [String]? = nil) {
        (safeNames, rejected) = Self.choose(from: OutputDeviceCatalog().devices(), requested: requested)
    }

    /// Physical (built-in, USB, DisplayPort, HDMI), output-only — IO on a device with input
    /// streams can park in coreaudiod for minutes waiting on a microphone-permission decision —
    /// and neither the current default output nor headphones, which someone may be wearing.
    /// Built-in first: a display's audio endpoint drops out while the display sleeps.
    static func choose(from all: [OutputDevice], requested: [String]?) -> (chosen: [String], rejected: [String]) {
        let order: [OutputDevice.Transport] = [.builtIn, .usb, .displayPort, .hdmi]
        var rejected: [String] = []
        var usable: [OutputDevice] = []
        for d in all {
            let why: String?
            if !order.contains(d.transport) { why = d.transport.displayName.lowercased() }
            else if d.isDefaultOutput { why = "default output" }
            else if d.name.localizedCaseInsensitiveContains("headphone") { why = "headphones" }
            else if hasInputStreams(d.deviceID) { why = "has inputs" }
            else { why = nil }
            if let why { rejected.append("\(d.name) (\(why))") } else { usable.append(d) }
        }
        let ordered = order.flatMap { t in usable.filter { $0.transport == t } }.map(\.name)
        guard let requested else { return (Array(ordered.prefix(2)), rejected) }
        for name in requested where !ordered.contains(name) && !rejected.contains(where: { $0.hasPrefix(name + " (") }) {
            rejected.append("\(name) (not found)")
        }
        return (requested.filter(ordered.contains), rejected)
    }

    private static func hasInputStreams(_ id: UInt32) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(id), &addr, 0, nil, &size) == noErr else { return true }
        return size > 0
    }

    func start() {
        base.onChange = { [weak self] in self?.onChange?() }
        base.start()
    }

    func stop() { base.stop() }

    func devices() -> [OutputDevice] {
        base.devices()
            .filter { safeNames.contains($0.name) && !hidden.contains($0.uid) }
            .map { $0.withDefault($0.name == defaultName) }
    }

    func allSafeDevices() -> [OutputDevice] {
        base.devices().filter { safeNames.contains($0.name) }.map { $0.withDefault($0.name == defaultName) }
    }

    func simulateUnplug(_ uid: String) { hidden.insert(uid); onChange?() }
    func simulateReplug(_ uid: String) { hidden.remove(uid); onChange?() }
}

// MARK: - Fake sinks (logic tests; no hardware)

final class FakeSink: AudioSink, @unchecked Sendable {
    let descriptor: SinkDescriptor
    let startDelay: Double
    let startFailure: String?
    private let lock = NSLock()
    private var _state: SinkState = .idle
    private var _volume: Float = 1
    private var _syncOffset: Double = 0
    private var _onStateChange: ((SinkState) -> Void)?
    private(set) var startCalls = 0
    private(set) var stopCalls = 0

    init(device: OutputDevice, startDelay: Double, startFailure: String?) {
        descriptor = SinkDescriptor(id: device.uid, name: device.name, kind: .local)
        self.startDelay = startDelay
        self.startFailure = startFailure
    }

    var state: SinkState { lock.withLock { _state } }
    var onStateChange: ((SinkState) -> Void)? {
        get { lock.withLock { _onStateChange } }
        set { lock.withLock { _onStateChange = newValue } }
    }
    var volume: Float {
        get { lock.withLock { _volume } }
        set { lock.withLock { _volume = newValue } }
    }
    var syncOffset: Double {
        get { lock.withLock { _syncOffset } }
        set { lock.withLock { _syncOffset = newValue } }
    }
    var requiredDelay: Double { 0 }
    var statistics: String { "fake \(state)" }

    func start(context: PlaybackContext) async throws {
        lock.withLock { startCalls += 1 }
        set(.connecting)
        if startDelay > 0 { try? await Task.sleep(for: .seconds(startDelay)) }
        if let startFailure {
            set(.failed(startFailure))
            throw SinkError.unreachable(startFailure)
        }
        set(.playing)
    }

    func stop() async {
        lock.withLock { stopCalls += 1 }
        set(.idle)
    }

    func simulateFailure(_ why: String) { set(.failed(why)) }

    private func set(_ s: SinkState) {
        let cb: ((SinkState) -> Void)? = lock.withLock {
            guard _state != s else { return nil }
            _state = s
            return _onStateChange
        }
        cb?(s)
    }
}

/// Behaviour per fake device uid, editable between steps.
@MainActor
final class FakeSinkFactory {
    struct Behaviour { var startDelay = 0.0; var failure: String? }
    var behaviours: [String: Behaviour] = [:]
    private(set) var created: [FakeSink] = []

    func make(_ device: OutputDevice) -> AudioSink {
        let b = behaviours[device.uid] ?? Behaviour()
        let s = FakeSink(device: device, startDelay: b.startDelay, startFailure: b.failure)
        created.append(s)
        return s
    }

    func sinks(for uid: String) -> [FakeSink] { created.filter { $0.descriptor.id == uid } }
}

func fakeDevice(_ uid: String, _ name: String, transport: OutputDevice.Transport = .builtIn, isDefault: Bool = false) -> OutputDevice {
    OutputDevice(uid: uid, deviceID: 0, name: name, transport: transport, isDefaultOutput: isDefault, nominalSampleRate: 48_000, outputChannels: 2)
}

// MARK: - Fake SyncCast sender (remote-control tests)

/// Resolves a Bonjour service over the loopback interface (same-host test server; the firewall
/// silently drops LAN connections to unsigned binaries). Returns the endpoint unchanged on failure.
func loopbackEndpoint(_ e: ControlEndpoint) async -> ControlEndpoint {
    guard case .service(let name, let type, let domain) = e.address else { return e }
    let params = NWParameters.tcp
    params.requiredInterfaceType = .loopback
    let conn = NWConnection(to: .service(name: name, type: type, domain: domain, interface: nil), using: params)
    let once = OnceFlag()
    let resolved: (String, UInt16)? = await withCheckedContinuation { cont in
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                var out: (String, UInt16)?
                if case .hostPort(let h, let p)? = conn.currentPath?.remoteEndpoint {
                    switch h {
                    case .ipv4(let a): out = ("\(a)", p.rawValue)
                    case .ipv6(let a): out = (String("\(a)".split(separator: "%").first ?? "::1"), p.rawValue)
                    default: out = nil
                    }
                }
                conn.cancel()
                if once.claim() { cont.resume(returning: out) }
            case .failed, .waiting:
                conn.cancel()
                if once.claim() { cont.resume(returning: nil) }
            default: break
            }
        }
        conn.start(queue: .global())
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            conn.cancel()
            if once.claim() { cont.resume(returning: nil) }
        }
    }
    guard let resolved else { return e }
    return ControlEndpoint(id: e.id, name: e.name, address: .host(resolved.0, port: resolved.1), protocolVersion: e.protocolVersion)
}

@MainActor
final class FakeSenderDelegate: ControlServerDelegate {
    var state: RemoteState
    private(set) var performed: [RemoteCommand] = []
    weak var server: ControlServer?

    init() {
        state = RemoteState(sourceName: "Music", sourceDetail: "Application audio", sourceIcon: "app", isCapturing: true, masterVolume: 0.8,
                            speakers: [
                                RemoteSpeaker(id: "builtin", name: "Test Speakers", kind: .local, detail: "Built-in", icon: "laptop",
                                              isActive: true, state: .playing, volume: 0.6),
                                RemoteSpeaker(id: "kitchen", name: "Test Kitchen", kind: .airplay, detail: "AirPlay", icon: "homepod",
                                              isActive: false, state: .off, volume: 0.5),
                                RemoteSpeaker(id: "garage", name: "Test Garage", kind: .airplay, detail: "AirPlay", icon: "speaker",
                                              isActive: false, state: .off, volume: 0.4),
                            ])
    }

    func controlServerCurrentState(_ server: ControlServer) -> RemoteState { state }

    func controlServer(_ server: ControlServer, perform command: RemoteCommand) {
        performed.append(command)
        switch command {
        case .setMasterVolume(let v): state.masterVolume = v
        case .setSpeakerVolume(let id, let v):
            if let i = state.speakers.firstIndex(where: { $0.id == id }) { state.speakers[i].volume = v }
        case .setSpeakerActive(let id, let active):
            if let i = state.speakers.firstIndex(where: { $0.id == id }) {
                state.speakers[i].isActive = active
                state.speakers[i].state = active ? .playing : .off
            }
        }
        server.stateDidChange()
    }

    func speaker(_ id: String) -> RemoteSpeaker? { state.speakers.first { $0.id == id } }
}
