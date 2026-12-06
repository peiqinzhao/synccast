import Foundation
import ReceiverKit
import SyncCastCore

/// Drives pyatv (in a venv) as an independent reference sender. The embedded script
/// instruments pyatv just enough to report what it sent: its stream context (start timestamp,
/// latency) and every sync packet's fields — the sender's statement of intent.
enum PyATV {
    static let script = #"""
import argparse, asyncio, json, sys, time
import pyatv
from pyatv.const import Protocol
from pyatv.conf import AppleTV, ManualService
from pyatv.interface import MediaMetadata
from pyatv.protocols.raop import stream_client
from pyatv.protocols.raop.protocols import StreamContext

def emit(**kw):
    kw["wall_ns"] = time.time_ns()
    print(json.dumps(kw), flush=True)

_orig_reset = StreamContext.reset
def _reset(self):
    _orig_reset(self)
    emit(event="reset", start_ts=self.start_ts, latency=self.latency, rtpseq=self.rtpseq)
StreamContext.reset = _reset

_SyncPacket = stream_client.SyncPacket
class _SyncWrap:
    @staticmethod
    def encode(*a):
        emit(event="sync", seq=a[2], rtlt=a[3], sec=a[4], frac=a[5], rt=a[6])
        return _SyncPacket.encode(*a)
    decode = _SyncPacket.decode
stream_client.SyncPacket = _SyncWrap

async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host"); p.add_argument("--port", type=int); p.add_argument("--id")
    p.add_argument("--name"); p.add_argument("--wav"); p.add_argument("--props", default="{}")
    p.add_argument("--title"); p.add_argument("--artist"); p.add_argument("--album")
    p.add_argument("--volume", type=float); p.add_argument("--password")
    a = p.parse_args()
    loop = asyncio.get_event_loop()
    conf = AppleTV(a.host, a.name)
    svc = ManualService(a.id, Protocol.RAOP, a.port, json.loads(a.props), password=a.password)
    conf.add_service(svc)
    atv = await pyatv.connect(conf, loop)
    try:
        if a.volume is not None:
            await atv.audio.set_volume(a.volume)
        md = MediaMetadata(title=a.title, artist=a.artist, album=a.album)
        emit(event="start")
        await atv.stream.stream_file(a.wav, metadata=md)
        emit(event="done")
    except Exception as e:
        emit(event="error", message=repr(e))
        raise
    finally:
        atv.close()

asyncio.run(main())
"""#

    struct SyncRecord { var seq: UInt16; var rtlt: UInt32; var ntp: UInt64; var rt: UInt32 }

    final class Run {
        let process = Process()
        private let lock = NSLock()
        private(set) var syncs: [SyncRecord] = []
        private(set) var latency: Int64?
        private(set) var errors: [String] = []
        private(set) var done = false
        private(set) var finished = false
        private var stderrLog = Data()
        var stderrText: String { lock.lock(); defer { lock.unlock() }; return String(decoding: stderrLog, as: UTF8.self) }

        func snapshot() -> (syncs: [SyncRecord], latency: Int64?) {
            lock.lock(); defer { lock.unlock() }
            return (syncs, latency)
        }

        fileprivate func handle(line: String) {
            guard let d = line.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let ev = obj["event"] as? String else { return }
            lock.lock(); defer { lock.unlock() }
            switch ev {
            case "reset": latency = (obj["latency"] as? NSNumber)?.int64Value
            case "sync":
                if let seq = obj["seq"] as? NSNumber, let rtlt = obj["rtlt"] as? NSNumber, let sec = obj["sec"] as? NSNumber,
                   let frac = obj["frac"] as? NSNumber, let rt = obj["rt"] as? NSNumber {
                    syncs.append(SyncRecord(seq: seq.uint16Value, rtlt: UInt32(truncatingIfNeeded: rtlt.int64Value),
                                            ntp: sec.uint64Value << 32 | frac.uint64Value, rt: UInt32(truncatingIfNeeded: rt.int64Value)))
                }
            case "error": errors.append(obj["message"] as? String ?? "?")
            case "done": done = true
            default: break
            }
        }

        fileprivate func appendStderr(_ d: Data) { lock.lock(); stderrLog.append(d); lock.unlock() }
        fileprivate func markFinished() { lock.lock(); finished = true; lock.unlock() }
        var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    }

    /// Starts pyatv streaming `wav` to 127.0.0.1:`port`.
    static func start(python: String, scriptDir: URL, port: UInt16, deviceID: String, wav: URL, volumePercent: Double?,
                      password: String?, title: String, artist: String, album: String) throws -> Run {
        let scriptURL = scriptDir.appendingPathComponent("pyatv_driver.py")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let props = ["txtvers": "1", "ch": "2", "cn": "0,1", "et": "0,1", "sr": "44100", "ss": "16", "tp": "UDP",
                     "md": "0,1,2", "pw": password == nil ? "false" : "true", "am": "SyncCastSatellite"]
        let propsJSON = String(decoding: try JSONSerialization.data(withJSONObject: props), as: UTF8.self)
        let run = Run()
        let p = run.process
        p.executableURL = URL(fileURLWithPath: python)
        var a = ["-I", scriptURL.path, "--host", "127.0.0.1", "--port", String(port), "--id", deviceID, "--name", "SyncCast Test",
                 "--wav", wav.path, "--props", propsJSON, "--title", title, "--artist", artist, "--album", album]
        if let v = volumePercent { a += ["--volume", String(v)] }
        if let password { a += ["--password", password] }
        p.arguments = a
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        var pending = Data()
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { return }
            pending.append(d)
            while let nl = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                pending = Data(pending[(nl + 1)...])
                run.handle(line: line)
            }
        }
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { run.appendStderr(d) }
        }
        p.terminationHandler = { _ in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            run.markFinished()
        }
        try p.run()
        return run
    }

    /// pyatv's statement of intent: frame `f` (receiver's unwrapped numbering, which for pyatv
    /// equals the RTP timestamp — streams start at the small value `latency`) is heard at sender
    /// NTP time ntp + (f − rtlt + fixed)/44100, converted to host time with the true wall/host
    /// relation measured in this process.
    static func intendedHostTime(frame f: Double, sync: SyncRecord, ntpMinusHost: Double) -> Double {
        let fixed = RAOPPlayout.appliesFixedOffset(syncSequenceField: sync.seq, airPlayVersion: 550) ? Double(RAOPPlayout.fixedLatencyOffset) : 0
        let ntpSeconds = Double(sync.ntp >> 32) + Double(sync.ntp & 0xFFFF_FFFF) / 4_294_967_296.0
        let heard = (ntpSeconds - ntpMinusHost) + (f - Double(sync.rtlt) + fixed) / RAOPPlayout.sampleRate
        return heard
    }
}
