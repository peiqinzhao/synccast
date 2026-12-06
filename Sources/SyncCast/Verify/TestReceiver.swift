import Darwin
import Foundation
import os
import SyncCastCore

/// A private shairport-sync (classic AirPlay) receiver for verification: advertised over mDNS on
/// the loopback interface only (never announced on the LAN), decoded audio piped into this
/// process (never to hardware) and counted, volume commands ignored.
final class TestReceiver: @unchecked Sendable {
    struct PCM: Sendable {
        var frames = 0
        var nonSilentFrames = 0
        var sumSquares = 0.0
        var firstNonSilentAt = 0.0
        var lastNonSilentAt = 0.0

        var rmsDBFS: Double {
            guard nonSilentFrames > 0 else { return -.infinity }
            return 10 * log10(sumSquares / Double(nonSilentFrames * 2))
        }
    }

    static let defaultExecutable = "/opt/homebrew/opt/shairport-sync/bin/shairport-sync"

    let executable: String
    let name: String
    let port: Int
    let workdir: URL
    private var process: Process?
    private var readers = DispatchGroup()
    private let pcmLock = OSAllocatedUnfairLock(initialState: PCM())
    private(set) var starts = 0

    init(executable: String = TestReceiver.defaultExecutable, name: String = "SyncCast Verify", port: Int = 51_123, workdir: URL) {
        self.executable = executable
        self.name = name
        self.port = port
        self.workdir = workdir
    }

    var pcm: PCM { pcmLock.withLock { $0 } }
    var isRunning: Bool { process?.isRunning ?? false }
    var logURL: URL { workdir.appendingPathComponent("shairport-\(port).log") }

    func resetCounters() { pcmLock.withLock { $0 = PCM() } }

    func start() throws {
        try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
        let conf = workdir.appendingPathComponent("shairport-\(port).conf")
        let text = """
        general = {
          name = "\(name)";
          port = \(port);
          interface = "lo0";
          output_backend = "stdout";
          mdns_backend = "dns-sd";
          ignore_volume_control = "yes";
          audio_backend_buffer_desired_length_in_seconds = 0.2;
          udp_port_base = \(port + 1000);
          udp_port_range = 20;
        };
        metadata = { enabled = "no"; };
        diagnostics = { log_verbosity = 1; };
        stdout = { };

        """
        try text.write(to: conf, atomically: true, encoding: .utf8)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["-c", conf.path]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        process = p
        starts += 1
        readers = DispatchGroup()
        startPCMReader(out.fileHandleForReading.fileDescriptor)
        startLogReader(err.fileHandleForReading)
        let deadline = HostClock.now() + 5
        while HostClock.now() < deadline {
            if isListening() { return }
            usleep(50_000)
        }
        throw NSError(domain: "verify", code: 1, userInfo: [NSLocalizedDescriptionKey: "shairport-sync did not listen on \(port)"])
    }

    /// Graceful stop (SIGTERM, then SIGKILL after 3 s).
    func stop() {
        guard let p = process else { return }
        if p.isRunning {
            p.terminate()
            let deadline = HostClock.now() + 3
            while p.isRunning && HostClock.now() < deadline { usleep(20_000) }
            if p.isRunning { Darwin.kill(p.processIdentifier, SIGKILL) }
        }
        _ = readers.wait(timeout: .now() + 2)
        process = nil
    }

    /// Simulates a crashed receiver.
    func kill() {
        guard let p = process else { return }
        Darwin.kill(p.processIdentifier, SIGKILL)
        let deadline = HostClock.now() + 3
        while p.isRunning && HostClock.now() < deadline { usleep(10_000) }
        _ = readers.wait(timeout: .now() + 2)
        process = nil
    }

    /// Something listens on the port — tested by trying to bind it, so the receiver never sees a
    /// probing connection (classic receivers have a single session slot).
    private func isListening() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(port).bigEndian
        a.sin_addr.s_addr = INADDR_ANY
        let rc = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return rc != 0 && errno == EADDRINUSE
    }

    /// S16LE stereo from the stdout backend.
    private func startPCMReader(_ fd: Int32) {
        readers.enter()
        let group = readers
        let t = Thread { [pcmLock] in
            defer { group.leave() }
            let cap = 1 << 16
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap + 4)
            defer { buf.deallocate() }
            var carry = 0
            while true {
                let n = read(fd, buf + carry, cap)
                if n <= 0 { break }
                let now = HostClock.now()
                let bytes = carry + n
                let frames = bytes / 4
                var nonSilent = 0
                var sum = 0.0
                for i in 0..<frames {
                    let p = buf + i * 4
                    let l = Int16(bitPattern: UInt16(p[0]) | UInt16(p[1]) << 8)
                    let r = Int16(bitPattern: UInt16(p[2]) | UInt16(p[3]) << 8)
                    if l != 0 || r != 0 {
                        nonSilent += 1
                        let fl = Double(l) / 32768, fr = Double(r) / 32768
                        sum += fl * fl + fr * fr
                    }
                }
                let rem = bytes - frames * 4
                if rem > 0 { memmove(buf, buf + frames * 4, rem) }
                carry = rem
                let (counted, loud, energy) = (frames, nonSilent, sum)
                pcmLock.withLock { s in
                    s.frames += counted
                    s.nonSilentFrames += loud
                    s.sumSquares += energy
                    if loud > 0 {
                        if s.firstNonSilentAt == 0 { s.firstNonSilentAt = now }
                        s.lastNonSilentAt = now
                    }
                }
            }
        }
        t.name = "verify-receiver-pcm"
        t.start()
    }

    private func startLogReader(_ handle: FileHandle) {
        readers.enter()
        let group = readers
        let log = try? FileHandle(forWritingTo: logURL)
        _ = try? log?.seekToEnd()
        let t = Thread {
            defer { group.leave(); try? log?.close() }
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                log?.write(data)
            }
        }
        t.name = "verify-receiver-log"
        t.start()
    }
}
