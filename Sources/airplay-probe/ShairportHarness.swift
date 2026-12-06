import Darwin
import Foundation
import os
import SyncCastCore

/// Runs shairport-sync (classic AirPlay build) as a silent reference receiver: `stdout` backend
/// piped into this process, so its decoded PCM is checked frame by frame and timestamped on
/// arrival, and its verbose log is parsed for the anchors it derived from our sync packets.
final class ShairportHarness {
    struct Anchor {
        var loggedAt: Double
        var rtp: UInt32
        var networkTimeNs: UInt64
        var frameAdjustment: Double?
    }

    /// One read() of decoded PCM whose first frame is a pattern frame.
    struct TimedChunk {
        var readAt: Double
        var frame: Int64
    }

    struct PCMStats {
        var totalFrames = 0
        var silentFrames = 0
        var patternFrames = 0
        var invalidFrames = 0
        /// Pattern runs interrupted by a short silence (≤ 8 packets) of exactly the missing length:
        /// lost packets played as silence.
        var dropoutFrames = 0
        /// Longer silences of exactly the missing length (capture stalls bridged with silence).
        var bridgedGapFrames = 0
        /// Jumps in the frame sequence not explained by silence (re-anchors, flushes).
        var discontinuities = 0
        var maxRunFrames = 0
    }

    let executable: String
    let workdir: URL
    let port: Int
    let name: String
    let password: String?
    /// shairport-sync releases a packet to a backend without delay reporting this long before
    /// the packet is due (its `audio_backend_buffer_desired_length`), so a frame due at S is
    /// written to our pipe at S − releaseLead (+ up to one packet interval of wake-up latency).
    let releaseLead = 0.2
    private(set) var logURL: URL
    private var process: Process?
    private var stdoutFD: Int32 = -1
    private var stderrFD: Int32 = -1
    private let readersDone = DispatchGroup()

    private let lock = OSAllocatedUnfairLock(initialState: Collected())
    private struct Collected {
        var anchors: [Anchor] = []
        var leadTimes: [String] = []
        var latencyLines: [String] = []
        var statsHeader: String?
        var statsLines: [String] = []
        var notable: [String] = []
        var chunks: [TimedChunk] = []
        var pcm = PCMStats()
    }

    init(executable: String, workdir: URL, port: Int = 5123, name: String = "SyncCast-Test-SPS", password: String? = nil) {
        self.executable = executable
        self.workdir = workdir
        self.port = port
        self.name = name
        self.password = password
        logURL = workdir.appendingPathComponent("shairport-\(port).log")
    }

    var anchors: [Anchor] { lock.withLock { $0.anchors } }
    var chunks: [TimedChunk] { lock.withLock { $0.chunks } }
    var pcm: PCMStats { lock.withLock { $0.pcm } }
    var leadTimes: [String] { lock.withLock { $0.leadTimes } }
    var latencyLines: [String] { lock.withLock { $0.latencyLines } }
    var notable: [String] { lock.withLock { $0.notable } }
    var statistics: (header: String?, lines: [String]) { lock.withLock { ($0.statsHeader, $0.statsLines) } }

    /// Largest value seen per statistics column (columns named in shairport's header line).
    func statisticsMaxima() -> [String: Double] {
        let (header, lines) = statistics
        guard let header, let q = header.range(of: "\"player.c:") else { return [:] }
        let afterTag = header[q.upperBound...].drop { $0 != "\"" }.dropFirst()
        let names = afterTag.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        var out: [String: Double] = [:]
        for line in lines {
            guard let r = line.range(of: "\"player.c:") else { continue }
            let rest = line[r.upperBound...].drop { $0 != "\"" }.dropFirst()
            let values = rest.split(separator: " ", omittingEmptySubsequences: true).map { Double($0) }
            guard values.count == names.count else { continue }
            for (n, v) in zip(names, values) { if let v { out[n] = max(out[n] ?? -Double.infinity, v) } }
        }
        return out
    }

    /// Smallest value seen per statistics column (e.g. "Min Buffers": the closest it came to running dry).
    func statisticsMinima() -> [String: Double] {
        let (header, lines) = statistics
        guard let header, let q = header.range(of: "\"player.c:") else { return [:] }
        let afterTag = header[q.upperBound...].drop { $0 != "\"" }.dropFirst()
        let names = afterTag.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        var out: [String: Double] = [:]
        for line in lines {
            guard let r = line.range(of: "\"player.c:") else { continue }
            let rest = line[r.upperBound...].drop { $0 != "\"" }.dropFirst()
            let values = rest.split(separator: " ", omittingEmptySubsequences: true).map { Double($0) }
            guard values.count == names.count else { continue }
            for (n, v) in zip(names, values) { if let v { out[n] = min(out[n] ?? Double.infinity, v) } }
        }
        return out
    }

    func resetCollected() { lock.withLock { $0 = Collected() } }

    func start() throws {
        try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
        let conf = workdir.appendingPathComponent("shairport-\(port).conf")
        var general = """
          name = "\(name)";
          port = \(port);
          output_backend = "stdout";
          mdns_backend = "dns-sd";
          ignore_volume_control = "yes";
          audio_backend_buffer_desired_length_in_seconds = \(releaseLead);
          udp_port_base = \(port + 1000);
          udp_port_range = 20;
          drift_tolerance_in_seconds = 0.002;

        """
        if let password { general += "  password = \"\(password)\";\n" }
        let text = """
        general = {
        \(general)};
        metadata = { enabled = "no"; };
        diagnostics = { statistics = "yes"; log_verbosity = \(ProcessInfo.processInfo.environment["SPS_VERBOSITY"] ?? "2"); };
        stdout = { };

        """
        try text.write(to: conf, atomically: true, encoding: .utf8)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["-c", conf.path]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        process = p
        stdoutFD = out.fileHandleForReading.fileDescriptor
        stderrFD = err.fileHandleForReading.fileDescriptor
        startPCMReader(out.fileHandleForReading)
        startLogReader(err.fileHandleForReading)
        // Wait until it listens.
        let deadline = HostClock.now() + 5
        while HostClock.now() < deadline {
            if canConnect() { return }
            usleep(50_000)
        }
        throw NSError(domain: "probe", code: 1, userInfo: [NSLocalizedDescriptionKey: "shairport-sync did not start listening on \(port)"])
    }

    func stop() {
        guard let p = process else { return }
        if p.isRunning {
            p.terminate()
            let deadline = HostClock.now() + 3
            while p.isRunning && HostClock.now() < deadline { usleep(20_000) }
            if p.isRunning { Darwin.kill(p.processIdentifier, SIGKILL) }
        }
        _ = readersDone.wait(timeout: .now() + 2)
        process = nil
    }

    /// True once something listens on the port — checked by trying to bind it ourselves, so the
    /// receiver never sees a probing connection (it would grab its single classic session slot).
    /// Simulates a crashed / vanished receiver.
    func kill() {
        guard let p = process else { return }
        Darwin.kill(p.processIdentifier, SIGKILL)
        let deadline = HostClock.now() + 3
        while p.isRunning && HostClock.now() < deadline { usleep(10_000) }
        _ = readersDone.wait(timeout: .now() + 2)
        process = nil
    }

    private func canConnect() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(port).bigEndian
        a.sin_addr.s_addr = INADDR_ANY
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        return rc != 0 && errno == EADDRINUSE
    }

    // MARK: - PCM (S16LE stereo on stdout)

    private func startPCMReader(_ handle: FileHandle) {
        readersDone.enter()
        let fd = handle.fileDescriptor
        let t = Thread { [self] in
            defer { readersDone.leave() }
            let cap = 1 << 16
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap + 4)
            defer { buf.deallocate() }
            var carry = 0
            var lastFrame: Int64?
            var silentRun = 0
            while true {
                let n = read(fd, buf + carry, cap)
                let readAt = HostClock.now()
                if n <= 0 { break }
                let bytes = carry + n
                let frames = bytes / 4
                var local = PCMStats()
                var firstChunkFrame: Int64?
                var newLast = lastFrame
                for i in 0..<frames {
                    let p = buf + i * 4
                    let l = Int16(bitPattern: UInt16(p[0]) | UInt16(p[1]) << 8)
                    let r = Int16(bitPattern: UInt16(p[2]) | UInt16(p[3]) << 8)
                    local.totalFrames += 1
                    if l == 0 && r == 0 {
                        local.silentFrames += 1
                        silentRun += 1
                        continue
                    }
                    guard let f = SyntheticSource.decodePattern(l, r) else {
                        local.invalidFrames += 1
                        newLast = nil
                        silentRun = 0
                        continue
                    }
                    local.patternFrames += 1
                    if i == 0 { firstChunkFrame = f }
                    if let last = newLast, f != last + 1 {
                        if silentRun > 0 && f - last - 1 == Int64(silentRun) {
                            if silentRun <= 8 * 352 { local.dropoutFrames += silentRun } else { local.bridgedGapFrames += silentRun }
                        } else {
                            local.discontinuities += 1
                        }
                    }
                    newLast = f
                    silentRun = 0
                }
                lastFrame = newLast
                let rem = bytes - frames * 4
                if rem > 0 { memmove(buf, buf + frames * 4, rem) }
                carry = rem
                let chunkFrame = firstChunkFrame
                let delta = local
                lock.withLock { c in
                    let local = delta
                    c.pcm.totalFrames += local.totalFrames
                    c.pcm.silentFrames += local.silentFrames
                    c.pcm.patternFrames += local.patternFrames
                    c.pcm.invalidFrames += local.invalidFrames
                    c.pcm.dropoutFrames += local.dropoutFrames
                    c.pcm.bridgedGapFrames += local.bridgedGapFrames
                    c.pcm.discontinuities += local.discontinuities
                    if let f = chunkFrame { c.chunks.append(TimedChunk(readAt: readAt, frame: f)) }
                }
            }
        }
        t.name = "shairport-pcm"
        t.qualityOfService = .userInteractive
        t.start()
    }

    // MARK: - Log (stderr)

    private func startLogReader(_ handle: FileHandle) {
        readersDone.enter()
        let logHandle = try? FileHandle(forWritingTo: logURL)
        let t = Thread { [self] in
            defer { readersDone.leave(); try? logHandle?.close() }
            var pending = Data()
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                logHandle?.write(data)
                pending.append(data)
                while let nl = pending.firstIndex(of: 10) {
                    let lineData = pending[pending.startIndex..<nl]
                    pending.removeSubrange(pending.startIndex...nl)
                    if let line = String(data: lineData, encoding: .utf8) { parse(line) }
                }
            }
        }
        t.name = "shairport-log"
        t.start()
    }

    private func parse(_ line: String) {
        let now = HostClock.now()
        if let r = line.range(of: "set_ntp_anchor_info: rtptime: ") {
            // "...rtptime: 123, networktime: 83aa7e80..., frame adjustment:   1.234."
            let rest = line[r.upperBound...]
            let parts = rest.components(separatedBy: ", ")
            guard parts.count >= 2, let rtp = UInt32(parts[0].trimmingCharacters(in: .whitespaces)) else { return }
            var nt = parts[1].replacingOccurrences(of: "networktime: ", with: "")
            nt = nt.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            guard let ns = UInt64(nt, radix: 16) else { return }
            var adj: Double?
            if parts.count >= 3, let a = parts[2].range(of: "frame adjustment:") {
                adj = Double(parts[2][a.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ". ")))
            }
            let anchor = Anchor(loggedAt: now, rtp: rtp, networkTimeNs: ns, frameAdjustment: adj)
            lock.withLock { $0.anchors.append(anchor) }
        } else if line.contains("lead time for first frame") || line.contains("Gone past starting time") {
            lock.withLock { $0.leadTimes.append(Self.trim(line)) }
        } else if line.contains("New latency") {
            lock.withLock { $0.latencyLines.append(Self.trim(line)) }
        } else if line.contains("Sync Error") || line.contains("Nominal FPS") {
            lock.withLock { $0.statsHeader = Self.trim(line) }
        } else if line.contains("\"player.c:") && line.range(of: #"^\s*[0-9.]+\s+"player\.c:\d+"\s+[\s\-0-9.N/A]+$"#, options: .regularExpression) != nil {
            lock.withLock { $0.statsLines.append(Self.trim(line)) }
        } else if line.contains("rror") || line.contains("arning") || line.contains("Password") || line.contains("lush")
                    || line.contains("resend") || line.contains("Connection ") && line.contains("connect") {
            lock.withLock { c in if c.notable.count < 200 { c.notable.append(Self.trim(line)) } }
        }
    }

    private static func trim(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespaces)
    }
}
