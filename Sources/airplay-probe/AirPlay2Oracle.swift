import AirPlayKit
import Darwin
import Foundation
import SyncCastCore

// `--ap2-oracle --python <venv python>`: the AirPlay 2 sender against an accessory written by
// someone else — pyatv's server-side HAP pairing (srptools SRP-6a server, `cryptography`
// Ed25519 / X25519 / HKDF, pyatv's HAP frame encryption), with `cryptography` opening the
// ChaCha20-Poly1305 audio packets. Loopback only. Independent of AirPlay2LoopbackReceiver
// (same author as the sender); still not an Apple receiver.

let ap2OracleScript = #"""
# Independent AirPlay 2 pairing / control-channel oracle for airplay-probe --ap2-oracle.
# Accessory side from pyatv (srptools SRP server, cryptography Ed25519/X25519, pyatv HAPSession
# framing); audio packets opened with cryptography's ChaCha20Poly1305. Loopback only.
import asyncio, binascii, hashlib, json, plistlib, signal, socket, sys, threading
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from srptools import SRPContext, SRPServerSession, constants
from pyatv.auth.hap_session import HAPSession
from pyatv.auth.hap_srp import hkdf_expand
from pyatv.auth.hap_tlv8 import ErrorCode, TlvValue, read_tlv, write_tlv
from pyatv.support import chacha20
from pyatv.protocols.airplay.server_auth import BaseAirPlayServerAuth
from pyatv.support.http import BasicHttpServer, HttpResponse, http_server

PIN = int(sys.argv[1]); FLAGS = int(sys.argv[2], 0); REPORT = sys.argv[3]
report = {"requests": [], "encrypted_requests": 0, "m5_decrypted": 0, "audio_ok": 0, "audio_bad": 0,
          "audio_payload_len": None, "volumes": [], "teardowns": 0, "feedback": 0, "flushes": 0,
          "session_setup": None, "stream_setup": None, "pairings": 0, "errors": []}
lock = threading.Lock()

def save():
    with lock:
        with open(REPORT, "w") as f:
            json.dump(report, f)

class Conn(BasicHttpServer):
    def __init__(self):
        self.pending = None
        self.session = HAPSession()
        super().__init__(Handler(self))
    def process_received(self, data):
        return self.session.decrypt(data)
    def process_sent(self, data):
        if self.pending is not None:      # the M4 reply itself goes out in the clear
            keys, self.pending = self.pending, None
            self.session.enable(*keys)
            return data
        return self.session.encrypt(data)

def media(sock, shk):
    aead = ChaCha20Poly1305(shk)
    while True:
        try:
            pkt = sock.recv(4096)
        except OSError:
            return
        if len(pkt) < 36:
            continue
        try:
            pt = aead.decrypt(b"\0\0\0\0" + pkt[-8:], pkt[12:-8], pkt[4:12])
            with lock:
                report["audio_ok"] += 1
                report["audio_payload_len"] = len(pt)
        except Exception:
            with lock:
                report["audio_bad"] += 1
        if (report["audio_ok"] + report["audio_bad"]) % 100 == 1:
            save()

class Handler(BaseAirPlayServerAuth):
    def __init__(self, conn):
        super().__init__("oracle", pin=PIN)
        self.conn = conn
        for m, p, f in [("GET", "^/info$", self.info), ("SETUP", ".*", self.setup), ("RECORD", ".*", self.ok),
                        ("SET_PARAMETER", ".*", self.setparam), ("FLUSH", ".*", self.flush),
                        ("TEARDOWN", ".*", self.teardown), ("POST", "^/feedback$", self.feedback)]:
            self.add_route(m, p, f)
    def handle_request(self, request):
        with lock:
            report["requests"].append(f"{request.method} {request.path}")
            if self.conn.session.chacha20 is not None:
                report["encrypted_requests"] += 1
        save()
        return super().handle_request(request)
    def reply(self, request, body=b"", ctype=None, code=200, msg="OK"):
        h = {"CSeq": request.headers.get("CSeq", "0")}
        if ctype:
            h["Content-Type"] = ctype
        return HttpResponse(request.protocol, request.version, code, msg, h, body)
    def enable_encryption(self, output_key, input_key):
        self.conn.pending = (output_key, input_key)
    def has_paired(self):
        with lock:
            report["pairings"] += 1
    # SRP steps follow pyatv's server_auth, adapted to the srptools 1.0 API (keyword arguments,
    # *_bin accessors) that pyatv 0.18's own copy predates.
    def _m1_setup(self, pairing_data, transient):
        args = dict(prime=constants.PRIME_3072, generator=constants.PRIME_3072_GEN, hash_func=hashlib.sha512,
                    bits_salt=128, bits_random=512)
        ctx = SRPContext("Pair-Setup", str(3939 if transient else self.pin), **args)
        _, verifier, salt = ctx.get_user_data_triplet(binary=True)
        self.session = SRPServerSession(SRPContext("Pair-Setup", **args), password_verifier=verifier,
                                        private=binascii.hexlify(self.keys.auth).decode())
        self.salt = salt
        return write_tlv({TlvValue.SeqNo: b"\x02", TlvValue.Salt: salt, TlvValue.PublicKey: self.session.public_bin})
    def _m3_setup(self, pairing_data, transient):
        self.session.process(pairing_data[TlvValue.PublicKey], self.salt)
        if not self.session.verify_proof(bytes(pairing_data[TlvValue.Proof])):
            return write_tlv({TlvValue.Error: bytes([ErrorCode.Authentication]), TlvValue.SeqNo: b"\x04"})
        tlv = write_tlv({TlvValue.Proof: self.session.key_proof_hash_bin, TlvValue.SeqNo: b"\x04"})
        if transient:
            key = self.session.key_bin
            self.enable_encryption(hkdf_expand("Control-Salt", "Control-Read-Encryption-Key", key),
                                   hkdf_expand("Control-Salt", "Control-Write-Encryption-Key", key))
            self.has_paired()
        return tlv
    def _m5_setup(self, pairing_data, transient):
        key = self.session.key_bin
        session_key = hkdf_expand("Pair-Setup-Encrypt-Salt", "Pair-Setup-Encrypt-Info", key)
        chacha = chacha20.Chacha20Cipher8byteNonce(session_key, session_key)
        sub = read_tlv(chacha.decrypt(pairing_data[TlvValue.EncryptedData], nonce="PS-Msg05".encode()))  # raises on a bad tag
        # Check the controller's signature too (pyatv's fake skips this).
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
        x = hkdf_expand("Pair-Setup-Controller-Sign-Salt", "Pair-Setup-Controller-Sign-Info", key)
        Ed25519PublicKey.from_public_bytes(bytes(sub[TlvValue.PublicKey])).verify(
            bytes(sub[TlvValue.Signature]), x + bytes(sub[TlvValue.Identifier]) + bytes(sub[TlvValue.PublicKey]))
        self.controller = (bytes(sub[TlvValue.Identifier]), bytes(sub[TlvValue.PublicKey]))
        with lock:
            report["m5_decrypted"] += 1
        acc_x = hkdf_expand("Pair-Setup-Accessory-Sign-Salt", "Pair-Setup-Accessory-Sign-Info", key)
        signature = self.keys.sign.sign(acc_x + self.unique_id + self.keys.auth_pub)
        tlv = write_tlv({TlvValue.Identifier: self.unique_id, TlvValue.PublicKey: self.keys.auth_pub,
                         TlvValue.Signature: signature})
        encrypted = chacha20.Chacha20Cipher8byteNonce(session_key, session_key).encrypt(tlv, nonce="PS-Msg06".encode())
        self.has_paired()
        return write_tlv({TlvValue.SeqNo: b"\x06", TlvValue.EncryptedData: encrypted})
    def info(self, request):
        return self.reply(request, plistlib.dumps({"statusFlags": FLAGS, "name": "pyatv oracle", "sourceVersion": "0.0"},
                                                  fmt=plistlib.FMT_BINARY), "application/x-apple-binary-plist")
    def setup(self, request):
        if self.conn.session.chacha20 is None:
            return self.reply(request, code=470, msg="Connection Authorization Required")
        body = plistlib.loads(request.body if isinstance(request.body, bytes) else request.body.encode())
        if "streams" in body:
            s = body["streams"][0]
            with lock:
                report["stream_setup"] = {k: (len(v) if isinstance(v, bytes) else v) for k, v in s.items()}
            data = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); data.bind(("127.0.0.1", 0))
            ctl = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); ctl.bind(("127.0.0.1", 0))
            threading.Thread(target=media, args=(data, s["shk"]), daemon=True).start()
            resp = {"streams": [{"type": 96, "dataPort": data.getsockname()[1], "controlPort": ctl.getsockname()[1]}]}
        else:
            with lock:
                report["session_setup"] = {k: (len(v) if isinstance(v, bytes) else v) for k, v in body.items()}
            resp = {"eventPort": 0, "timingPort": 0}
        save()
        return self.reply(request, plistlib.dumps(resp, fmt=plistlib.FMT_BINARY), "application/x-apple-binary-plist")
    def ok(self, request):
        return self.reply(request)
    def setparam(self, request):
        text = request.body.decode() if isinstance(request.body, bytes) else request.body
        if "volume:" in text:
            with lock:
                report["volumes"].append(float(text.split("volume:")[1].strip()))
        return self.reply(request)
    def flush(self, request):
        with lock:
            report["flushes"] += 1
        return self.reply(request)
    def teardown(self, request):
        with lock:
            report["teardowns"] += 1
        save()
        return self.reply(request)
    def feedback(self, request):
        with lock:
            report["feedback"] += 1
        return self.reply(request)

async def main():
    server, port = await http_server(lambda: Conn(), address="127.0.0.1")
    print(f"PORT {port}", flush=True)
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for s in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(s, stop.set)
    await stop.wait()
    save()
    server.close()

asyncio.run(main())
"""#

struct OracleReport: Decodable {
    var requests: [String]
    var encrypted_requests: Int
    var m5_decrypted: Int
    var audio_ok: Int
    var audio_bad: Int
    var audio_payload_len: Int?
    var volumes: [Double]
    var teardowns: Int
    var feedback: Int
    var flushes: Int
    var pairings: Int
}

func airPlay2OracleTest(python: String) -> Int32 {
    let checks = Checks()
    try? FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
    let scriptURL = workdir.appendingPathComponent("ap2_oracle.py")
    do { try ap2OracleScript.write(to: scriptURL, atomically: true, encoding: .utf8) } catch {
        print("cannot write oracle script: \(error)"); return 2
    }
    for (label, flags, pin) in [("code pairing (sf 0x200)", 0x200, 4821), ("transient pairing (sf 0x4)", 0x4, 1111)] {
        print("pyatv oracle — \(label), requiredDelay \(value("--required-delay") ?? "1.0") s")
        let reportURL = workdir.appendingPathComponent("ap2_oracle_\(flags).json")
        try? FileManager.default.removeItem(at: reportURL)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-I", scriptURL.path, String(pin), String(format: "0x%x", flags), reportURL.path]
        let out = Pipe()
        p.standardOutput = out
        let logPath = workdir.appendingPathComponent("ap2_oracle_\(flags).log").path
        FileManager.default.createFile(atPath: logPath, contents: nil)
        p.standardError = FileHandle(forWritingAtPath: logPath) ?? FileHandle.nullDevice
        do { try p.run() } catch { print("cannot start \(python): \(error)"); return 2 }
        defer { if p.isRunning { p.terminate(); p.waitUntilExit() } }
        var line = ""
        let deadline = Date().addingTimeInterval(15)
        while !line.contains("\n") && Date() < deadline {
            let d = out.fileHandleForReading.availableData
            if d.isEmpty { break }
            line += String(decoding: d, as: UTF8.self)
        }
        guard let port = line.split(separator: " ").last.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else {
            print("oracle did not start: \(line)"); return 2
        }
        let device = AirPlayDevice(id: "0A0B0C0D0E0F", name: "pyatv oracle", hostName: "localhost", port: port,
                                   txt: ["cn": "0,1", "et": "0,4", "sf": String(format: "0x%x", flags), "ft": "0x40000A00,0x14200"],
                                   airplayTXT: ["features": "0x40000A00,0x14200", "flags": String(format: "0x%x", flags)],
                                   isThisMac: true, airplayPort: port)
        let store = AirPlayMemoryPairingStore()
        var opts = AirPlaySinkOptions()
        opts.protocolPreference = .airPlay2Only
        let required = Double(value("--required-delay") ?? "1.0") ?? 1.0
        func makeRun() -> StreamRun {
            let r = StreamRun(device: device, password: nil, signal: .tone(amplitude: 0), ppm: 0, delay: required + 0.06, options: opts)
            r.sink.pairingStore = store
            r.sink.volume = 0
            r.sink.timingProfile.requiredDelay = required
            return r
        }
        let run = makeRun()
        run.source.start()
        var err: Error?
        do { try run.startSink() } catch { err = error }
        if flags & 0x200 != 0 {
            checks.check((err as? SinkError) == .authenticationRequired && run.sink.requestedCredential == .onScreenCode,
                         "pyatv accepted /pair-pin-start; start threw authenticationRequired(.onScreenCode)")
            run.sink.pairingCode = String(pin)
            err = nil
            do { try run.startSink() } catch { err = error }
        }
        for l in run.sink.pairingLog { checks.info(l) }
        checks.check(err == nil && run.sink.state == .playing,
                     "paired with pyatv's accessory (\(run.sink.pairingMethod)) and streaming\(err.map { ": \($0)" } ?? "")")
        pumpMain(for: 3)
        run.stopSink()
        // Second session: stored keys (code case) / transient again.
        let run2 = makeRun()
        run2.source.start()
        var err2: Error?
        do { try run2.startSink() } catch { err2 = error }
        checks.check(err2 == nil && run2.sink.state == .playing,
                     "second session without any code: \(run2.sink.pairingMethod)\(err2.map { " — \($0)" } ?? "")")
        pumpMain(for: 2)
        run2.stopSink()
        run.source.stop(); run2.source.stop()
        pumpMain(for: 0.5)
        p.terminate(); p.waitUntilExit()
        guard let data = try? Data(contentsOf: reportURL), let r = try? JSONDecoder().decode(OracleReport.self, from: data) else {
            checks.check(false, "oracle report readable"); continue
        }
        checks.info("oracle saw: \(r.requests.joined(separator: ", "))")
        if flags & 0x200 != 0 {
            checks.check(r.m5_decrypted == 1 && r.pairings >= 1,
                         "pyatv decrypted our pair-setup M5 (key derivation + nonce + AEAD agree); we verified its M6 signature")
        }
        checks.check(r.encrypted_requests >= 10,
                     "\(r.encrypted_requests) requests arrived HAP-encrypted and were opened by pyatv's HAPSession; its encrypted replies parsed here")
        checks.check(r.audio_ok > 300 && r.audio_bad == 0,
                     "audio: \(r.audio_ok) packets opened by `cryptography` ChaCha20Poly1305 (\(r.audio_bad) failed), payload \(r.audio_payload_len ?? 0) bytes")
        checks.check(r.volumes.first == -144 && r.teardowns >= 4 && r.feedback >= 1,
                     "volume \(r.volumes.first.map { String($0) } ?? "-"), \(r.teardowns) TEARDOWNs (stream + session, two sessions), \(r.feedback) feedbacks")
    }
    print(checks.failures == 0 ? "PASS" : "FAILED: \(checks.failures) check(s)")
    return checks.failures == 0 ? 0 : 1
}
