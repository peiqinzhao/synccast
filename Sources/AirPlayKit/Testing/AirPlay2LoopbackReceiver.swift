import CryptoKit
import Darwin
import Foundation
import os
import SyncCastCore

/// A minimal AirPlay 2 receiver on 127.0.0.1 for self-tests: GET /info, /pair-pin-start,
/// pair-setup (transient or with a displayed code), pair-verify, HAP-encrypted RTSP, SETUP
/// (session + realtime stream), event channel, RECORD, SET_PARAMETER, FLUSH, /feedback,
/// TEARDOWN; UDP audio (ChaCha20-Poly1305 opened with CryptoKit, ALAC decoded with
/// AudioToolbox), sync packets, NTP timing requests to the sender, resend requests.
///
/// Written by the same author as the sender: it proves self-consistency, not interoperability.
/// Public so release builds (the app's loopback check) can run it; loopback only.
public final class AirPlay2LoopbackReceiver: @unchecked Sendable {
    public struct Config: Sendable {
        /// 0x200: one-time code pairing (like the Mac / Apple TV receivers); 0x4: transient.
        public var statusFlags: Int
        public var allowTransient: Bool
        public var name: String
        /// Answer the session SETUP with this status instead (diagnostics: 401 carries a Digest challenge).
        public var setupSessionStatus: Int?
        /// Seconds the session SETUP takes before it is answered (a slow macOS receiver: ≈ 10 s).
        public var setupSessionDelay: Double
        public init(statusFlags: Int = 0x200, allowTransient: Bool = false, name: String = "SyncCast Loopback AP2",
                    setupSessionStatus: Int? = nil, setupSessionDelay: Double = 0) {
            self.statusFlags = statusFlags
            self.allowTransient = allowTransient
            self.name = name
            self.setupSessionStatus = setupSessionStatus
            self.setupSessionDelay = setupSessionDelay
        }
    }

    struct AudioPacket {
        var seq: UInt16
        var rtp: UInt32
        var pcm: [Int16]
        var resent: Bool
        var receivedAt: Double
    }

    struct SyncPacket {
        var rtpLessLatency: UInt32
        var ntp: UInt64
        var rtpNow: UInt32
        var first: Bool
        var receivedAt: Double
    }

    public let config: Config
    public let port: UInt16
    let identifier = Array("LOOPBACK-AP2-RECEIVER".utf8)
    let signingKey = Curve25519.Signing.PrivateKey()

    private let listenFD: Int32
    // Recursive: a caller reading one public accessor inside another's closure must never
    // deadlock; every critical section is a few assignments, so readers are not stalled.
    private let lock = NSRecursiveLock()
    private var stopped = false
    private var threads = 0
    private let threadsDone = DispatchSemaphore(value: 0)
    private var openFDs = Set<Int32>()

    // ---- observable state (lock)
    private(set) var displayedCodesStore: [String] = []
    private var currentCode: String?
    private(set) var pairedControllers: [Data: Data] = [:]     // identifier → LTPK
    private(set) var requests: [String] = []
    private(set) var pairSetupFailuresStore = 0
    private(set) var volumesStore: [Double] = []
    private(set) var flushes: [String] = []
    private(set) var feedbacks = 0
    private(set) var teardownsStore: [String] = []
    private(set) var sessionSetup: [String: Any] = [:]
    private(set) var streamSetup: [String: Any] = [:]
    private(set) var audio: [AudioPacket] = []
    private(set) var syncs: [SyncPacket] = []
    private(set) var decryptFailuresStore = 0
    private(set) var decodeFailuresStore = 0
    private(set) var resendRequestsSent = 0
    private(set) var timingSamples: [(offset: Double, rtt: Double)] = []
    private(set) var eventReplies: [String] = []

    // ---- public, thread-safe views
    /// Codes "shown on screen" after each /pair-pin-start, oldest first.
    public var displayedCodes: [String] { locked { $0.displayedCodesStore } }
    /// pair-setup proofs that failed (wrong code).
    public var pairSetupFailures: Int { locked { $0.pairSetupFailuresStore } }
    /// Audio packets decrypted and decoded since the last `resetMedia()`.
    public var audioPacketCount: Int { locked { $0.audio.count } }
    public var decryptFailures: Int { locked { $0.decryptFailuresStore } }
    public var decodeFailures: Int { locked { $0.decodeFailuresStore } }
    /// SET_PARAMETER volumes received (AirPlay dB).
    public var volumes: [Double] { locked { $0.volumesStore } }
    /// "stream" / "session" per TEARDOWN received.
    public var teardowns: [String] { locked { $0.teardownsStore } }

    private func locked<T>(_ f: (AirPlay2LoopbackReceiver) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return f(self)
    }

    public init(config: Config = Config()) throws {
        self.config = config
        let (fd, p) = ConnectTestSupport.listenLoopback()
        guard fd >= 0 else { throw AirPlayError.socketError("loopback listen failed") }
        listenFD = fd
        port = p
        spawn("ap2-loop.accept") { [self] in acceptLoop() }
    }

    /// An `AirPlayDevice` describing this receiver (on this Mac, reached over loopback).
    public var device: AirPlayDevice {
        AirPlayDevice(id: "AA00BB11CC22", name: config.name, hostName: "localhost", port: Int(port),
                      txt: ["cn": "0,1", "et": "0,4", "sf": String(format: "0x%x", config.statusFlags), "am": "LoopbackAP2,1",
                            "ft": "0x40000A00,0x14200"],
                      airplayTXT: ["features": "0x40000A00,0x14200", "flags": String(format: "0x%x", config.statusFlags),
                                   "pk": Data(signingKey.publicKey.rawRepresentation).hexString],
                      isThisMac: true, airplayPort: Int(port))
    }

    func forget(controller id: Data) {
        lock.lock(); pairedControllers[id] = nil; lock.unlock()
    }

    func snapshot<T>(_ f: (AirPlay2LoopbackReceiver) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return f(self)
    }

    /// Forgets received audio, sync and timing samples (counters for a new phase).
    public func resetMedia() {
        lock.lock()
        audio.removeAll(); syncs.removeAll(); timingSamples.removeAll()
        lock.unlock()
    }

    /// Closes the listener and every connection; waits for the receiver's threads.
    public func stop() {
        lock.lock()
        stopped = true
        let fds = openFDs
        lock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in fds { Darwin.shutdown(fd, SHUT_RDWR) }
        lock.lock(); let n = threads; lock.unlock()
        for _ in 0..<n { _ = threadsDone.wait(timeout: .now() + 2) }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func spawn(_ name: String, _ body: @escaping () -> Void) {
        lock.lock(); threads += 1; lock.unlock()
        let t = Thread { [self] in body(); threadsDone.signal() }
        t.name = name
        t.start()
    }

    private func track(_ fd: Int32) { lock.lock(); openFDs.insert(fd); lock.unlock() }
    private func untrack(_ fd: Int32) { lock.lock(); openFDs.remove(fd); lock.unlock() }

    // MARK: - RTSP connection

    private func acceptLoop() {
        while !isStopped {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 100) <= 0 { continue }
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { continue }
            track(fd)
            spawn("ap2-loop.conn") { [self] in serve(fd); untrack(fd); Darwin.close(fd) }
        }
    }

    private final class Conn {
        let fd: Int32
        var raw: [UInt8] = []
        var plain: [UInt8] = []
        var readKey: SymmetricKey?
        var writeKey: SymmetricKey?
        var readCounter: UInt64 = 0
        var writeCounter: UInt64 = 0
        var secret: [UInt8] = []
        var srp: SRPServer?
        var transient = false
        var setupKey: [UInt8] = []
        var verifyEphemeral: Curve25519.KeyAgreement.PrivateKey?
        var verifyShared: [UInt8] = []
        var controllerEph: [UInt8] = []
        var ourEph: [UInt8] = []
        var senderTimingPort: UInt16 = 0
        var senderControlPort: UInt16 = 0
        var shk: [UInt8] = []
        var dataFD: Int32 = -1
        var controlFD: Int32 = -1
        var eventFD: Int32 = -1
        var mediaStop = false
        init(fd: Int32) { self.fd = fd }
    }

    private func serve(_ fd: Int32) {
        let c = Conn(fd: fd)
        var buf = [UInt8](repeating: 0, count: 8192)
        defer { c.mediaStop = true }
        while !isStopped {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 100) <= 0 { continue }
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { return }
            if let key = c.readKey {
                c.raw += buf[0..<n]
                guard let p = try? HAPSecureStream.open(&c.raw, key: key, counter: &c.readCounter) else { return }
                c.plain += p
            } else {
                c.plain += buf[0..<n]
            }
            while let req = Self.parseRequest(&c.plain) {
                let reply = handle(req, c)
                send(reply.bytes, c)
                reply.after?()
            }
        }
    }

    private struct Request {
        var method: String, uri: String
        var headers: [String: String]
        var body: [UInt8]
    }

    private struct Reply {
        var bytes: [UInt8]
        var after: (() -> Void)?
    }

    private static func parseRequest(_ buf: inout [UInt8]) -> Request? {
        guard let end = RTSPClient.find([13, 10, 13, 10], in: buf) else { return nil }
        let head = String(decoding: buf[0..<end], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ").map(String.init)
        var headers: [String: String] = [:]
        for l in lines {
            guard let colon = l.firstIndex(of: ":") else { continue }
            headers[l[..<colon].lowercased()] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        guard buf.count >= end + 4 + len else { return nil }
        let body = Array(buf[(end + 4)..<(end + 4 + len)])
        buf.removeFirst(end + 4 + len)
        return Request(method: first.first ?? "", uri: first.count > 1 ? first[1] : "", headers: headers, body: body)
    }

    private func send(_ bytes: [UInt8], _ c: Conn) {
        var out = bytes
        if let key = c.writeKey, let sealed = try? HAPSecureStream.seal(bytes, key: key, counter: &c.writeCounter) { out = sealed }
        _ = out.withUnsafeBytes { Darwin.send(c.fd, $0.baseAddress!, out.count, 0) }
    }

    private func response(_ req: Request, status: Int = 200, reason: String = "OK", headers: [(String, String)] = [],
                          body: [UInt8] = [], contentType: String? = nil) -> [UInt8] {
        var s = "RTSP/1.0 \(status) \(reason)\r\nCSeq: \(req.headers["cseq"] ?? "0")\r\nServer: AirTunes/0.0-loopback\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        if let contentType { s += "Content-Type: \(contentType)\r\n" }
        s += "Content-Length: \(body.count)\r\n\r\n"
        return Array(s.utf8) + body
    }

    private func plistReply(_ req: Request, _ obj: Any) -> [UInt8] {
        response(req, body: (try? AirPlay2ControlSession.plist(obj)) ?? [], contentType: AirPlay2ControlSession.plistType)
    }

    private func tlvReply(_ req: Request, _ t: TLV8) -> [UInt8] {
        response(req, body: t.encoded(), contentType: "application/octet-stream")
    }

    private func tlvError(_ req: Request, state: UInt8, _ code: TLV8.ErrorCode) -> [UInt8] {
        tlvReply(req, TLV8([(.state, [state]), (.error, [code.rawValue])]))
    }

    private func handle(_ req: Request, _ c: Conn) -> Reply {
        lock.lock(); requests.append("\(req.method) \(req.uri)"); lock.unlock()
        switch (req.method, req.uri) {
        case ("GET", "/info"):
            return Reply(bytes: plistReply(req, ["statusFlags": config.statusFlags, "name": config.name,
                                                 "pk": Data(signingKey.publicKey.rawRepresentation),
                                                 "sourceVersion": "0.0", "deviceID": "AA:00:BB:11:CC:22"]))
        case ("POST", "/pair-pin-start"):
            let code = String(format: "%04d", Int.random(in: 0...9999))
            lock.lock(); currentCode = code; displayedCodesStore.append(code); lock.unlock()
            return Reply(bytes: response(req))
        case ("POST", "/pair-setup"):
            return pairSetup(req, c)
        case ("POST", "/pair-verify"):
            return pairVerify(req, c)
        case ("SETUP", _):
            return setup(req, c)
        case ("RECORD", _):
            return Reply(bytes: response(req, headers: [("Audio-Latency", "11025")]))
        case ("SET_PARAMETER", _):
            let text = String(decoding: req.body, as: UTF8.self)
            if let r = text.range(of: "volume:"), let v = Double(text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)) {
                lock.lock(); volumesStore.append(v); lock.unlock()
            }
            return Reply(bytes: response(req))
        case ("FLUSH", _):
            lock.lock(); flushes.append(req.headers["rtp-info"] ?? ""); lock.unlock()
            return Reply(bytes: response(req))
        case ("POST", "/feedback"):
            lock.lock(); feedbacks += 1; lock.unlock()
            return Reply(bytes: response(req))
        case ("TEARDOWN", _):
            let plist = AirPlay2ControlSession.parsePlist(req.body) ?? [:]
            lock.lock(); teardownsStore.append(plist["streams"] != nil ? "stream" : "session"); lock.unlock()
            if plist["streams"] == nil { c.mediaStop = true }
            return Reply(bytes: response(req))
        default:
            return Reply(bytes: response(req, status: 501, reason: "Not Implemented"))
        }
    }

    // MARK: Pairing (accessory side)

    private func pairSetup(_ req: Request, _ c: Conn) -> Reply {
        guard let t = TLV8.decode(req.body), let state = t.state else { return Reply(bytes: response(req, status: 400, reason: "Bad Request")) }
        switch state {
        case 1:
            let transient = t[.flags].map { ($0.first ?? 0) & 0x10 != 0 } ?? false
            if transient {
                guard config.allowTransient else { return Reply(bytes: response(req, status: 403, reason: "Forbidden")) }
                c.srp = SRPServer(params: SRPParameters(password: "3939"))
                c.transient = true
            } else {
                lock.lock(); let code = currentCode; lock.unlock()
                guard let code else { return Reply(bytes: tlvError(req, state: 2, .authentication)) }
                c.srp = SRPServer(params: SRPParameters(password: code))
                c.transient = false
            }
            return Reply(bytes: tlvReply(req, TLV8([(.state, [2]), (.salt, c.srp!.salt), (.publicKey, c.srp!.publicKey)])))
        case 3:
            guard var srp = c.srp, let a = t[.publicKey], let proof = t[.proof],
                  let m2 = try? srp.verify(clientPublicKey: a, clientProof: proof) else {
                lock.lock(); pairSetupFailuresStore += 1; lock.unlock()
                return Reply(bytes: tlvError(req, state: 4, .authentication))
            }
            c.srp = srp
            c.secret = srp.K
            c.setupKey = HAPKeys.derive(srp.K, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
            let reply = tlvReply(req, TLV8([(.state, [4]), (.proof, m2)]))
            if c.transient {
                return Reply(bytes: reply) { [self] in enableEncryption(c, secret: srp.K) }
            }
            return Reply(bytes: reply)
        case 5:
            guard let enc = t[.encryptedData], let plain = try? HAPKeys.open(enc, key: c.setupKey, nonce: HAPKeys.messageNonce("PS-Msg05")),
                  let sub = TLV8.decode(plain), let id = sub[.identifier], let ltpk = sub[.publicKey], let sig = sub[.signature],
                  let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: ltpk) else {
                return Reply(bytes: tlvError(req, state: 6, .authentication))
            }
            let x = HAPKeys.derive(c.secret, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info")
            guard pub.isValidSignature(sig, for: x + id + ltpk) else { return Reply(bytes: tlvError(req, state: 6, .authentication)) }
            lock.lock(); pairedControllers[Data(id)] = Data(ltpk); currentCode = nil; lock.unlock()
            let ax = HAPKeys.derive(c.secret, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info")
            let ourLTPK = Array(signingKey.publicKey.rawRepresentation)
            let ourSig = Array((try? signingKey.signature(for: ax + identifier + ourLTPK)) ?? Data())
            let subReply = TLV8([(.identifier, identifier), (.publicKey, ourLTPK), (.signature, ourSig)])
            let encReply = (try? HAPKeys.seal(subReply.encoded(), key: c.setupKey, nonce: HAPKeys.messageNonce("PS-Msg06"))) ?? []
            return Reply(bytes: tlvReply(req, TLV8([(.state, [6]), (.encryptedData, encReply)])))
        default:
            return Reply(bytes: tlvError(req, state: state + 1, .unknown))
        }
    }

    private func pairVerify(_ req: Request, _ c: Conn) -> Reply {
        guard let t = TLV8.decode(req.body), let state = t.state else { return Reply(bytes: response(req, status: 400, reason: "Bad Request")) }
        switch state {
        case 1:
            guard let theirs = t[.publicKey], let theirKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs) else {
                return Reply(bytes: tlvError(req, state: 2, .authentication))
            }
            let eph = Curve25519.KeyAgreement.PrivateKey()
            c.verifyEphemeral = eph
            c.controllerEph = theirs
            c.ourEph = Array(eph.publicKey.rawRepresentation)
            c.verifyShared = (try? eph.sharedSecretFromKeyAgreement(with: theirKey).withUnsafeBytes { Array($0) }) ?? []
            let key = HAPKeys.derive(c.verifyShared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
            let sig = Array((try? signingKey.signature(for: c.ourEph + identifier + theirs)) ?? Data())
            let sub = TLV8([(.identifier, identifier), (.signature, sig)])
            let enc = (try? HAPKeys.seal(sub.encoded(), key: key, nonce: HAPKeys.messageNonce("PV-Msg02"))) ?? []
            return Reply(bytes: tlvReply(req, TLV8([(.state, [2]), (.publicKey, c.ourEph), (.encryptedData, enc)])))
        case 3:
            let key = HAPKeys.derive(c.verifyShared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
            guard let enc = t[.encryptedData], let plain = try? HAPKeys.open(enc, key: key, nonce: HAPKeys.messageNonce("PV-Msg03")),
                  let sub = TLV8.decode(plain), let id = sub[.identifier], let sig = sub[.signature] else {
                return Reply(bytes: tlvError(req, state: 4, .authentication))
            }
            lock.lock(); let ltpk = pairedControllers[Data(id)]; lock.unlock()
            guard let ltpk, let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: ltpk),
                  pub.isValidSignature(sig, for: c.controllerEph + id + c.ourEph) else {
                return Reply(bytes: tlvError(req, state: 4, .authentication))
            }
            let shared = c.verifyShared
            return Reply(bytes: tlvReply(req, TLV8([(.state, [4])]))) { [self] in enableEncryption(c, secret: shared) }
        default:
            return Reply(bytes: tlvError(req, state: state + 1, .unknown))
        }
    }

    private func enableEncryption(_ c: Conn, secret: [UInt8]) {
        c.secret = secret
        // The accessory reads with the controller's write key and vice versa.
        c.readKey = SymmetricKey(data: HAPKeys.derive(secret, salt: "Control-Salt", info: "Control-Write-Encryption-Key"))
        c.writeKey = SymmetricKey(data: HAPKeys.derive(secret, salt: "Control-Salt", info: "Control-Read-Encryption-Key"))
        // Anything already received after the last plaintext request is ciphertext.
        c.raw = c.plain
        c.plain = []
    }

    // MARK: SETUP, media

    private func setup(_ req: Request, _ c: Conn) -> Reply {
        guard c.readKey != nil else { return Reply(bytes: response(req, status: 470, reason: "Connection Authorization Required")) }
        let plist = AirPlay2ControlSession.parsePlist(req.body) ?? [:]
        if let streams = plist["streams"] as? [[String: Any]], let s = streams.first {
            lock.lock(); streamSetup = s; lock.unlock()
            c.shk = Array((s["shk"] as? Data) ?? Data())
            c.senderControlPort = UInt16(truncatingIfNeeded: AirPlay2ControlSession.int(s["controlPort"]) ?? 0)
            guard let d = try? Net.udpSocket(family: AF_INET), let k = try? Net.udpSocket(family: AF_INET) else {
                return Reply(bytes: response(req, status: 500, reason: "Internal Error"))
            }
            c.dataFD = d.fd; c.controlFD = k.fd
            track(d.fd); track(k.fd)
            spawn("ap2-loop.media") { [self] in media(c) }
            return Reply(bytes: plistReply(req, ["streams": [["type": 96, "dataPort": Int(d.port), "controlPort": Int(k.port)]]]))
        }
        if config.setupSessionDelay > 0 { Thread.sleep(forTimeInterval: config.setupSessionDelay) }
        if let status = config.setupSessionStatus {
            let challenge: [(String, String)] = status == 401 ? [("WWW-Authenticate", "Digest realm=\"airplay\", nonce=\"0123456789\"")] : []
            return Reply(bytes: response(req, status: status, reason: status == 401 ? "Unauthorized" : "Forbidden", headers: challenge))
        }
        lock.lock(); sessionSetup = plist; lock.unlock()
        c.senderTimingPort = UInt16(truncatingIfNeeded: AirPlay2ControlSession.int(plist["timingPort"]) ?? 0)
        let (efd, eport) = ConnectTestSupport.listenLoopback()
        if efd >= 0 {
            track(efd)
            spawn("ap2-loop.events") { [self] in events(efd, secret: c.secret); untrack(efd) }
        }
        if c.senderTimingPort != 0 { spawn("ap2-loop.timing") { [self] in timing(c) } }
        return Reply(bytes: plistReply(req, ["eventPort": Int(eport), "timingPort": 0]))
    }

    private func events(_ listen: Int32, secret: [UInt8]) {
        defer { Darwin.close(listen) }
        var pfd = pollfd(fd: listen, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 3000) > 0 else { return }
        let fd = accept(listen, nil, nil)
        guard fd >= 0 else { return }
        track(fd)
        defer { untrack(fd); Darwin.close(fd) }
        let write = SymmetricKey(data: HAPKeys.derive(secret, salt: "Events-Salt", info: "Events-Write-Encryption-Key"))
        let read = SymmetricKey(data: HAPKeys.derive(secret, salt: "Events-Salt", info: "Events-Read-Encryption-Key"))
        var wc: UInt64 = 0, rc: UInt64 = 0
        let request = Array("POST /command RTSP/1.0\r\nCSeq: 7\r\nContent-Length: 0\r\n\r\n".utf8)
        if let sealed = try? HAPSecureStream.seal(request, key: write, counter: &wc) {
            _ = sealed.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, sealed.count, 0) }
        }
        var raw: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 2048)
        let deadline = HostClock.now() + 3
        while !isStopped && HostClock.now() < deadline {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 100) <= 0 { continue }
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { return }
            raw += buf[0..<n]
            if let plain = try? HAPSecureStream.open(&raw, key: read, counter: &rc), !plain.isEmpty {
                let line = String(decoding: plain, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                lock.lock(); eventReplies.append(line); lock.unlock()
                break
            }
        }
        // Keep the channel open (as a receiver does) until the session ends.
        while !isStopped {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 100) > 0 {
                if recv(fd, &buf, buf.count, 0) <= 0 { return }
            }
        }
    }

    /// NTP-style timing requests to the sender's timing port, as an AirPlay receiver does.
    private func timing(_ c: Conn) {
        guard let (fd, _) = try? Net.udpSocket(family: AF_INET) else { return }
        track(fd)
        defer { untrack(fd); Darwin.close(fd) }
        let dest = SocketAddress.loopback(port: Int(c.senderTimingPort))[0]
        var out = [UInt8](repeating: 0, count: 32), inb = [UInt8](repeating: 0, count: 64)
        while !isStopped && !c.mediaStop {
            out[0] = 0x80; out[1] = 0xd2; out[2] = 0; out[3] = 7
            let t1 = HostClock.now()
            out.withUnsafeMutableBufferPointer { putBE64(NTPClock.ntp(hostSeconds: t1), $0.baseAddress! + 24) }
            _ = dest.withSockAddr { sendto(fd, out, 32, 0, $0, $1) }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 200) > 0 {
                let n = recv(fd, &inb, inb.count, 0)
                let t4 = HostClock.now()
                if n >= 32, inb[1] & 0x7f == 0x53 {
                    let (t2, t3) = inb.withUnsafeBufferPointer { b in
                        (NTPClock.hostSeconds(ntp: getBE64(b.baseAddress! + 16)), NTPClock.hostSeconds(ntp: getBE64(b.baseAddress! + 24)))
                    }
                    let offset = ((t2 - t1) + (t3 - t4)) / 2
                    lock.lock(); timingSamples.append((offset, (t4 - t1) - (t3 - t2))); lock.unlock()
                }
            }
            usleep(300_000)
        }
    }

    private func media(_ c: Conn) {
        defer {
            untrack(c.dataFD); untrack(c.controlFD)
            Darwin.close(c.dataFD); Darwin.close(c.controlFD)
        }
        guard let decoder = ALACTestDecoder() else { return }
        var fds = [pollfd(fd: c.dataFD, events: Int16(POLLIN), revents: 0), pollfd(fd: c.controlFD, events: Int16(POLLIN), revents: 0)]
        var buf = [UInt8](repeating: 0, count: 4096)
        var highest: UInt16?
        var senderControl: SocketAddress?
        while !isStopped && !c.mediaStop {
            if poll(&fds, 2, 100) <= 0 { continue }
            if fds[0].revents & Int16(POLLIN) != 0 {
                let n = recv(c.dataFD, &buf, buf.count, 0)
                if n > 12 {
                    let packet = Array(buf[0..<n])
                    let seq = UInt16(packet[2]) << 8 | UInt16(packet[3])
                    // Ask for what is missing (the gap before this packet), as receivers do.
                    if let h = highest, seq &- h > 1, seq &- h < 64, let dest = senderControl {
                        let first = h &+ 1, count = seq &- h &- 1
                        var rq: [UInt8] = [0x80, 0xd5, 0, 1, UInt8(first >> 8), UInt8(first & 0xff), UInt8(count >> 8), UInt8(count & 0xff)]
                        _ = dest.withSockAddr { sendto(c.controlFD, &rq, 8, 0, $0, $1) }
                        lock.lock(); resendRequestsSent += 1; lock.unlock()
                    }
                    if highest == nil || Int16(bitPattern: seq &- highest!) > 0 { highest = seq }
                    ingest(packet, resent: false, c, decoder)
                }
            }
            if fds[1].revents & Int16(POLLIN) != 0 {
                var from = sockaddr_storage()
                var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = withUnsafeMutablePointer(to: &from) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(c.controlFD, &buf, buf.count, 0, $0, &len) }
                }
                guard n >= 4 else { continue }
                let type = buf[1] & 0x7f
                if type == 0x54, n >= 20 {
                    if senderControl == nil {
                        var a = SocketAddress(storage: from)
                        if c.senderControlPort != 0 { a.port = c.senderControlPort }
                        senderControl = a
                    }
                    let s = buf.withUnsafeBufferPointer { b in
                        SyncPacket(rtpLessLatency: getBE32(b.baseAddress! + 4), ntp: getBE64(b.baseAddress! + 8), rtpNow: getBE32(b.baseAddress! + 16),
                                   first: b[0] & 0x10 != 0, receivedAt: HostClock.now())
                    }
                    lock.lock(); syncs.append(s); lock.unlock()
                } else if type == 0x56, n > 16 {
                    ingest(Array(buf[4..<n]), resent: true, c, decoder)
                }
            }
        }
    }

    private func ingest(_ packet: [UInt8], resent: Bool, _ c: Conn, _ decoder: ALACTestDecoder) {
        let seq = UInt16(packet[2]) << 8 | UInt16(packet[3])
        let rtp = UInt32(packet[4]) << 24 | UInt32(packet[5]) << 16 | UInt32(packet[6]) << 8 | UInt32(packet[7])
        guard let payload = ChaChaPayloadCipher.open(packet: packet, key: c.shk) else {
            lock.lock(); decryptFailuresStore += 1; lock.unlock()
            return
        }
        guard let pcm = decoder.decode(payload) else {
            lock.lock(); decodeFailuresStore += 1; lock.unlock()
            return
        }
        lock.lock(); audio.append(AudioPacket(seq: seq, rtp: rtp, pcm: pcm, resent: resent, receivedAt: HostClock.now())); lock.unlock()
    }
}
