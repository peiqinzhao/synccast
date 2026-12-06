import AudioToolbox
import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import os
import ReceiverKit
import Security
import SyncCastCore

/// A minimal classic-RAOP sender used as a controllable reference peer: iTunes-style session
/// (Apple-Challenge, RSA-wrapped AES key, compressed or uncompressed ALAC, sync packets with a
/// 77175-frame latency and the 0x0007 flag, NTP timing replies from a deliberately offset
/// clock, resends from a backlog, metadata, FLUSH/resume, digest auth). Its own sync packets
/// define the ground truth for when each frame must be heard.
final class TestSender {
    enum Codec: String { case alac, alacUncompressed, pcm }

    struct Options {
        var host = "127.0.0.1"
        var port: UInt16 = 0
        var codec: Codec = .alac
        var encrypt = true
        var password: String?
        var clockOffset = 1234.567_891      // sender clock = host clock + this (s)
        var latency: UInt32 = 77_175
        var syncSequenceField: UInt16 = 7
        var userAgent = "iTunes/12.8.2 (Macintosh; OS X 10.14.6)"
        var clientName: String? = "Probe Sender"
        var receiverDeviceID: [UInt8] = []
        var drop: (Int) -> Bool = { _ in false }
        var title: String? = "Probe Title"
        var artist: String? = "Probe Artist"
        var album: String? = "Probe Album"
        var artwork: Data? = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10]) + Data(repeating: 0x42, count: 2000)
        var volumeDB: Float? = -15
        var flushAt: Double?                // seconds into the stream
        var pauseSeconds = 1.0
        var seekFrames: Int64 = 3 * 44_100   // timestamp jump on resume (like a seek)
        var initialTimestamp: UInt32 = 0xFFF0_0000   // wraps after ~1.6 M frames... and early: exercises unwrap
        /// Seconds into the stream at which the sender shifts its sync relation by `trim` (later),
        /// without FLUSH — what a sender does for a small delay/trim change.
        var trimAt: Double?
        var trim = 0.0015
        /// pyatv does FLUSH right after RECORD, before any audio.
        var flushAfterRecord = false
    }

    struct Segment { var firstFrame: Int64; var endFrame: Int64; var syncRTLT: UInt32; var syncSender: Double; var trimIncluded: Bool }

    let options: Options
    private(set) var log: [String] = []
    private(set) var appleResponseVerified = false
    private(set) var statusCodes: [String: Int] = [:]
    private(set) var audioLatencyHeader: String?
    private let lock = NSLock()
    private var segments: [Segment] = []
    private var backlog: [UInt16: [UInt8]] = [:]
    private(set) var resendRequests = 0
    private(set) var resentPackets = 0
    private(set) var droppedOnPurpose = 0
    private(set) var timingReplies = 0
    private(set) var firstTimestamp: UInt32 = 0
    private(set) var flushPacketIndex: Int?
    private(set) var trimHostTime: Double?
    private var running = OSAllocatedUnfairLock(initialState: true)

    private var rtsp: Int32 = -1
    private var localAddress: [UInt8] = []
    private var family: Int32 = AF_INET
    private var cseq = 0
    private var nonce: String?
    private var realm: String?
    private let sessionURI: String

    init(_ options: Options) {
        self.options = options
        sessionURI = "rtsp://\(options.host.contains(":") ? "[\(options.host)]" : options.host)/\(UInt32.random(in: 1...UInt32.max))"
    }

    // MARK: - Ground truth

    /// Host time at which the sender intends timeline frame `f` (unwrapped RTP time) to be heard,
    /// by the rule in `RAOPPlayout`.
    func intendedHostTime(frame f: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let seg = segments.last(where: { Double($0.firstFrame) <= f && f < Double($0.endFrame) }) else { return nil }
        let fixed = RAOPPlayout.appliesFixedOffset(syncSequenceField: options.syncSequenceField, airPlayVersion: 0) ? RAOPPlayout.fixedLatencyOffset : 0
        // Frame index of rtlt in the receiver's unwrapped numbering.
        let rtltFrame = unwrapNear(seg.syncRTLT, Double(seg.firstFrame))
        var heardSender = seg.syncSender + (f - Double(rtltFrame) + Double(fixed)) / RAOPPlayout.sampleRate
        if !seg.trimIncluded, let tt = trimHostTime, HostClock.now() >= tt { heardSender += options.trim }
        return heardSender - options.clockOffset
    }

    /// The receiver unwraps relative to the first timestamp it saw; mirror that.
    func unwrapNear(_ ts: UInt32, _ near: Double) -> Int64 {
        let ref = Int64(near)
        return ref + Int64(Int32(bitPattern: ts &- UInt32(truncatingIfNeeded: ref)))
    }

    /// Timeline frame of source frame 0 (the receiver unwraps relative to the first timestamp).
    var firstFrameIndex: Int64 { Int64(firstTimestamp) }

    // MARK: - Session

    func run(source: [Int16]) throws {
        try connect()
        defer { Darwin.close(rtsp) }
        let control = try ProbeUDP(family: family)
        let timing = try ProbeUDP(family: family)
        let audio = try ProbeUDP(family: family)
        let group = DispatchGroup()
        // However run() ends (incl. a throw after the receiver dropped us), stop the helper
        // threads BEFORE closing their sockets: a closed descriptor number is reused at once.
        defer {
            running.withLock { $0 = false }
            _ = group.wait(timeout: .now() + 2)
            control.close(); timing.close(); audio.close()
        }

        // OPTIONS with Apple-Challenge.
        var challenge = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &challenge)
        let challengeB64 = Data(challenge).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let opt = try request("OPTIONS", uri: "*", headers: [("Apple-Challenge", challengeB64)])
        statusCodes["OPTIONS"] = opt.status
        if let resp = opt.header("Apple-Response"), let sig = RAOPCrypto.base64Decode(resp), let pub = RAOPCrypto.publicKey {
            let msg = RAOPCrypto.challengeMessage(challenge: Data(challenge), localAddress: localAddress, hardwareAddress: options.receiverDeviceID)
            appleResponseVerified = SecKeyVerifySignature(pub, .rsaSignatureDigestPKCS1v15Raw, msg as CFData, sig as CFData, nil)
        }

        // ANNOUNCE.
        var encoder: ALACEncoder?
        var rtpmap = "AppleLossless"
        var fmtp = ALACConfig().fmtp
        switch options.codec {
        case .alac:
            let e = try ALACEncoder()
            encoder = e
            fmtp = e.config.fmtp
        case .alacUncompressed: break
        case .pcm: rtpmap = "L16/44100/2"
        }
        var aesKey = [UInt8](repeating: 0, count: 16), aesIV = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &aesKey)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &aesIV)
        let ip = options.host.contains(":") ? "IP6 \(options.host)" : "IP4 \(options.host)"
        var sdp = "v=0\r\no=iTunes 3413821438 0 IN \(ip)\r\ns=iTunes\r\nc=IN \(ip)\r\nt=0 0\r\nm=audio 0 RTP/AVP 96\r\n"
        sdp += "a=rtpmap:96 \(rtpmap)\r\n"
        if options.codec != .pcm { sdp += "a=fmtp:\(fmtp)\r\n" }
        if options.encrypt {
            var err: Unmanaged<CFError>?
            guard let pub = RAOPCrypto.publicKey,
                  let wrapped = SecKeyCreateEncryptedData(pub, .rsaEncryptionOAEPSHA1, Data(aesKey) as CFData, &err) as Data? else {
                throw ProbeError("cannot wrap AES key")
            }
            sdp += "a=rsaaeskey:\(wrapped.base64EncodedString().replacingOccurrences(of: "=", with: ""))\r\n"
            sdp += "a=aesiv:\(Data(aesIV).base64EncodedString().replacingOccurrences(of: "=", with: ""))\r\n"
        }
        sdp += "a=min-latency:11025\r\na=max-latency:88200\r\n"
        var announceHeaders: [(String, String)] = [("Content-Type", "application/sdp"), ("DACP-ID", "1A2B3C4D5E6F7788"), ("Active-Remote", "1234567")]
        if let n = options.clientName { announceHeaders.append(("X-Apple-Client-Name", n)) }
        let ann = try request("ANNOUNCE", uri: sessionURI, headers: announceHeaders, body: Data(sdp.utf8))
        statusCodes["ANNOUNCE"] = ann.status
        guard ann.status == 200 else { log.append("ANNOUNCE → \(ann.status)"); return }

        // SETUP.
        let setup = try request("SETUP", uri: sessionURI, headers: [
            ("Transport", "RTP/AVP/UDP;unicast;interleaved=0-1;mode=record;control_port=\(control.port);timing_port=\(timing.port)")])
        statusCodes["SETUP"] = setup.status
        guard setup.status == 200, let transport = setup.header("Transport") else { return }
        func tparam(_ k: String) -> UInt16? {
            transport.split(separator: ";").compactMap { p -> UInt16? in
                let kv = p.split(separator: "="); return kv.count == 2 && kv[0] == k ? UInt16(kv[1]) : nil
            }.first
        }
        guard let serverPort = tparam("server_port"), let controlPort = tparam("control_port") else { throw ProbeError("bad Transport \(transport)") }
        let receiverAudio = try ProbeUDP.address(options.host, serverPort)
        let receiverControl = try ProbeUDP.address(options.host, controlPort)

        // Timing responder and resend server threads.
        startThread(group) { [self] in timingResponder(timing) }
        startThread(group) { [self] in resendServer(control) }

        if let v = options.volumeDB {
            let r = try request("SET_PARAMETER", uri: sessionURI, headers: [("Content-Type", "text/parameters")], body: Data("volume: \(v)\r\n".utf8))
            statusCodes["SET_PARAMETER volume"] = r.status
        }

        let seq0 = UInt16.random(in: 0...UInt16.max)
        firstTimestamp = options.initialTimestamp
        let rec = try request("RECORD", uri: sessionURI, headers: [("Range", "npt=0-"), ("RTP-Info", "seq=\(seq0);rtptime=\(firstTimestamp)")])
        statusCodes["RECORD"] = rec.status
        audioLatencyHeader = rec.header("Audio-Latency")
        if options.flushAfterRecord {
            statusCodes["FLUSH0"] = try request("FLUSH", uri: sessionURI, headers: [("RTP-Info", "seq=\(seq0);rtptime=\(firstTimestamp)")]).status
        }

        // Metadata.
        var mlit = Data()
        func tag(_ t: String, _ v: String?) {
            guard let v else { return }
            let b = Array(v.utf8)
            mlit.append(contentsOf: Array(t.utf8)); mlit.append(contentsOf: be32bytes(UInt32(b.count))); mlit.append(contentsOf: b)
        }
        tag("minm", options.title); tag("asar", options.artist); tag("asal", options.album)
        var dmap = Data(Array("mlit".utf8)); dmap.append(contentsOf: be32bytes(UInt32(mlit.count))); dmap.append(mlit)
        statusCodes["SET_PARAMETER dmap"] = try request("SET_PARAMETER", uri: sessionURI, headers: [("Content-Type", "application/x-dmap-tagged"), ("RTP-Info", "rtptime=\(firstTimestamp)")], body: dmap).status
        if let art = options.artwork {
            statusCodes["SET_PARAMETER image"] = try request("SET_PARAMETER", uri: sessionURI, headers: [("Content-Type", "image/jpeg"), ("RTP-Info", "rtptime=\(firstTimestamp)")], body: art).status
        }
        statusCodes["SET_PARAMETER progress"] = try request("SET_PARAMETER", uri: sessionURI, headers: [("Content-Type", "text/parameters")],
                                                            body: Data("progress: \(firstTimestamp)/\(firstTimestamp)/\(firstTimestamp &+ UInt32(source.count / 2))\r\n".utf8)).status
        let gp = try request("GET_PARAMETER", uri: sessionURI, headers: [("Content-Type", "text/parameters")], body: Data("volume\r\n".utf8))
        statusCodes["GET_PARAMETER"] = gp.status

        // Stream.
        let aes = options.encrypt ? AESEncryptor(key: aesKey, iv: aesIV) : nil
        let fpp = 352
        let packets = (source.count / 2 + fpp - 1) / fpp
        var seq = seq0
        var ts = firstTimestamp
        var t0 = HostClock.now() + 0.05
        var segmentStartFrame = Int64(firstTimestamp)
        var nextSync = t0
        var firstSync = true
        var flushed = false
        var k = 0
        var sentInSegment = 0
        while k < packets {
            let due = t0 + Double(sentInSegment * fpp) / RAOPPlayout.sampleRate
            if let fk = Self.plannedFlushIndex(options), !flushed, k == fk {
                // Pause: FLUSH up to the next timestamp, wait, resume after a seek-like jump.
                flushed = true
                flushPacketIndex = k
                lock.lock(); if !segments.isEmpty { segments[segments.count - 1].endFrame = unwrapNear(ts, Double(segmentStartFrame)) }; lock.unlock()
                statusCodes["FLUSH"] = try request("FLUSH", uri: sessionURI, headers: [("RTP-Info", "seq=\(seq);rtptime=\(ts &+ UInt32(truncatingIfNeeded: options.seekFrames))")]).status
                Thread.sleep(forTimeInterval: options.pauseSeconds)
                ts = ts &+ UInt32(truncatingIfNeeded: options.seekFrames)
                _ = try request("RECORD", uri: sessionURI, headers: [("Range", "npt=0-"), ("RTP-Info", "seq=\(seq);rtptime=\(ts)")])
                t0 = HostClock.now() + 0.05
                sentInSegment = 0
                segmentStartFrame = unwrapNear(ts, Double(segmentStartFrame))
                nextSync = t0
                firstSync = true
                continue
            }
            let wait = due - HostClock.now()
            if wait > 0 { usleep(useconds_t(wait * 1e6)) }
            let now = HostClock.now()
            if now >= nextSync {
                // Like a sender with an audio clock: the sync relates packet k's timestamp to the
                // time packet k is scheduled for, not to when the thread happened to wake up.
                if let at = options.trimAt, trimHostTime == nil, segments.count == 1, due - t0 >= at {
                    lock.lock(); trimHostTime = due; lock.unlock()
                }
                let rt = ts
                let rtlt = rt &- options.latency
                let senderNow = due + options.clockOffset + (trimHostTime != nil ? options.trim : 0)
                var sync = [UInt8](repeating: 0, count: 20)
                sync[0] = firstSync ? 0x90 : 0x80; sync[1] = 0xD4
                sync[2] = UInt8(options.syncSequenceField >> 8); sync[3] = UInt8(options.syncSequenceField & 0xFF)
                sync.replaceSubrange(4..<8, with: be32bytes(rtlt))
                sync.replaceSubrange(8..<16, with: be64bytes(Self.ntp(senderNow)))
                sync.replaceSubrange(16..<20, with: be32bytes(rt))
                control.send(sync, to: receiverControl)
                if firstSync {
                    lock.lock(); segments.append(Segment(firstFrame: segmentStartFrame, endFrame: Int64.max, syncRTLT: rtlt, syncSender: Self.senderSeconds(Self.ntp(senderNow)), trimIncluded: trimHostTime != nil)); lock.unlock()
                }
                firstSync = false
                nextSync += 1.0
            }
            // Packet payload.
            var pcm = [Int16](repeating: 0, count: fpp * 2)
            let base = k * fpp * 2
            let n = min(fpp * 2, source.count - base)
            if n > 0 { pcm.replaceSubrange(0..<n, with: source[base..<(base + n)]) }
            var payload: [UInt8]
            switch options.codec {
            case .alac: payload = try encoder!.encode(pcm)
            case .alacUncompressed: payload = Self.uncompressedALAC(pcm)
            case .pcm: payload = pcm.flatMap { [UInt8(UInt16(bitPattern: $0) >> 8), UInt8(UInt16(bitPattern: $0) & 0xFF)] }
            }
            if let aes { payload = aes.encrypt(payload) }
            var packet: [UInt8] = [0x80, k == 0 ? 0xE0 : 0x60, UInt8(seq >> 8), UInt8(seq & 0xFF)]
            packet += be32bytes(ts) + be32bytes(0x1234_5678)
            packet += payload
            lock.lock(); backlog[seq] = packet; if backlog.count > 2048 { backlog.removeValue(forKey: seq &- 2048) }; lock.unlock()
            if options.drop(k) { droppedOnPurpose += 1 } else { audio.send(packet, to: receiverAudio) }
            seq &+= 1
            ts &+= UInt32(fpp)
            k += 1
            sentInSegment += 1
        }
        // Keep the session alive until the receiver has played the tail (latency + margin).
        let tail = Double(options.latency + 11_025) / RAOPPlayout.sampleRate + 0.5
        let end = HostClock.now() + tail
        while HostClock.now() < end {
            usleep(100_000)
        }
        statusCodes["TEARDOWN"] = (try? request("TEARDOWN", uri: sessionURI, headers: [("Session", "1")]).status) ?? -1
    }

    static func plannedFlushIndex(_ o: Options) -> Int? { o.flushAt.map { Int(ceil($0 * RAOPPlayout.sampleRate / 352)) } }

    /// Timeline ↔ source correspondence, known before streaming starts.
    static func plannedSegments(options o: Options, sourceFrames: Int) -> [MeasuringSink.Segment] {
        let first = Int64(o.initialTimestamp)
        guard let k = plannedFlushIndex(o) else {
            return [MeasuringSink.Segment(timelineStart: first, sourceStart: 0, count: sourceFrames)]
        }
        let p = k * 352
        return [MeasuringSink.Segment(timelineStart: first, sourceStart: 0, count: p),
                MeasuringSink.Segment(timelineStart: first + Int64(p) + o.seekFrames, sourceStart: p, count: sourceFrames - p)]
    }

    /// ANNOUNCE with the configured password (auth test); returns the final status.
    func probeAnnounceWithAuth() throws -> Int {
        try connect()
        defer { Darwin.close(rtsp) }
        let sdp = "v=0\r\nm=audio 0 RTP/AVP 96\r\na=rtpmap:96 AppleLossless\r\na=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r\n"
        return try request("ANNOUNCE", uri: sessionURI, headers: [("Content-Type", "application/sdp")], body: Data(sdp.utf8)).status
    }

    /// Opens only an ANNOUNCE to see what the receiver says (busy test), then disconnects.
    func probeAnnounce() throws -> Int {
        try connect()
        defer { Darwin.close(rtsp) }
        let sdp = "v=0\r\no=iTunes 1 0 IN IP4 127.0.0.1\r\ns=iTunes\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio 0 RTP/AVP 96\r\na=rtpmap:96 AppleLossless\r\na=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r\n"
        return try request("ANNOUNCE", uri: sessionURI, headers: [("Content-Type", "application/sdp")], body: Data(sdp.utf8)).status
    }

    // MARK: - Threads

    private func startThread(_ group: DispatchGroup, _ body: @escaping () -> Void) {
        group.enter()
        let t = Thread { body(); group.leave() }
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func timingResponder(_ sock: ProbeUDP) {
        var buf = [UInt8](repeating: 0, count: 256)
        while running.withLock({ $0 }) {
            guard let (n, from) = sock.receive(&buf), n >= 32, buf[1] & 0x7F == 0x52 else { continue }
            let recvTime = Self.ntp(HostClock.now() + options.clockOffset)
            var reply = [UInt8](repeating: 0, count: 32)
            reply[0] = 0x80; reply[1] = 0xD3; reply[2] = 0; reply[3] = 7
            reply.replaceSubrange(8..<16, with: buf[24..<32])       // origin = their transmit
            reply.replaceSubrange(16..<24, with: be64bytes(recvTime))
            reply.replaceSubrange(24..<32, with: be64bytes(Self.ntp(HostClock.now() + options.clockOffset)))
            sock.send(reply, to: from)
            lock.lock(); timingReplies += 1; lock.unlock()
        }
    }

    private func resendServer(_ sock: ProbeUDP) {
        var buf = [UInt8](repeating: 0, count: 256)
        while running.withLock({ $0 }) {
            guard let (n, from) = sock.receive(&buf), n >= 8, buf[1] & 0x7F == 0x55 else { continue }
            let first = UInt16(buf[4]) << 8 | UInt16(buf[5]), count = UInt16(buf[6]) << 8 | UInt16(buf[7])
            lock.lock(); resendRequests += 1; lock.unlock()
            for i in 0..<count {
                let s = first &+ i
                lock.lock(); let p = backlog[s]; lock.unlock()
                guard let p else { continue }
                sock.send([0x80, 0xD6, UInt8(s >> 8), UInt8(s & 0xFF)] + p, to: from)
                lock.lock(); resentPackets += 1; lock.unlock()
            }
        }
    }

    // MARK: - RTSP client

    struct Response {
        var status: Int
        var headers: [(String, String)]
        var body: Data
        func header(_ n: String) -> String? { headers.first { $0.0.caseInsensitiveCompare(n) == .orderedSame }?.1 }
    }

    private func connect() throws {
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(options.host, String(options.port), &hints, &res) == 0, let ai = res else { throw ProbeError("resolve \(options.host)") }
        defer { freeaddrinfo(res) }
        family = ai.pointee.ai_family
        rtsp = socket(family, SOCK_STREAM, IPPROTO_TCP)
        var one: Int32 = 1
        setsockopt(rtsp, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(rtsp, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard Darwin.connect(rtsp, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { throw ProbeError("connect: \(String(cString: strerror(errno)))") }
        // Local address as the receiver sees it (for the Apple-Challenge check).
        var ss = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(rtsp, $0, &len) } }
        localAddress = withUnsafeBytes(of: ss) { raw -> [UInt8] in
            if family == AF_INET6 {
                var a = raw.load(as: sockaddr_in6.self).sin6_addr
                return withUnsafeBytes(of: &a) { Array($0) }
            }
            var a = raw.load(as: sockaddr_in.self).sin_addr
            return withUnsafeBytes(of: &a) { Array($0) }
        }
    }

    func request(_ method: String, uri: String, headers: [(String, String)] = [], body: Data = Data()) throws -> Response {
        var resp = try send(method, uri: uri, headers: headers, body: body)
        if resp.status == 401, let pw = options.password, let h = resp.header("WWW-Authenticate") {
            let parts = h.components(separatedBy: "\"")
            if parts.count >= 4 { realm = parts[1]; nonce = parts[3] }
            _ = pw
            resp = try send(method, uri: uri, headers: headers, body: body)
        }
        return resp
    }

    private func send(_ method: String, uri: String, headers: [(String, String)], body: Data) throws -> Response {
        cseq += 1
        var s = "\(method) \(uri) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: \(options.userAgent)\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        if let pw = options.password, let nonce, let realm {
            // iTunes style: upper-case hex intermediate digests.
            func md5(_ x: String) -> String { Insecure_MD5(x) }
            let ha1 = md5("iTunes:\(realm):\(pw)").uppercased(), ha2 = md5("\(method):\(uri)").uppercased()
            let r = md5("\(ha1):\(nonce):\(ha2)").uppercased()
            s += "Authorization: Digest username=\"iTunes\", realm=\"\(realm)\", nonce=\"\(nonce)\", uri=\"\(uri)\", response=\"\(r)\"\r\n"
        }
        if !body.isEmpty { s += "Content-Length: \(body.count)\r\n" }
        s += "\r\n"
        var out = Data(s.utf8); out.append(body)
        try out.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let w = Darwin.send(rtsp, raw.baseAddress! + off, raw.count - off, 0)
                guard w > 0 else { throw ProbeError("send failed") }
                off += w
            }
        }
        // Read the response.
        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        while true {
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                var lines = head.components(separatedBy: "\r\n")
                let statusLine = lines.removeFirst().split(separator: " ")
                let status = statusLine.count >= 2 ? Int(statusLine[1]) ?? 0 : 0
                var hs: [(String, String)] = []
                for l in lines { if let c = l.firstIndex(of: ":") { hs.append((String(l[..<c]), l[l.index(after: c)...].trimmingCharacters(in: .whitespaces))) } }
                let len = Int(hs.first { $0.0.lowercased() == "content-length" }?.1 ?? "0") ?? 0
                let bodyStart = r.upperBound
                while buf.count - bodyStart < len {
                    let n = recv(rtsp, &tmp, tmp.count, 0)
                    guard n > 0 else { throw ProbeError("connection closed") }
                    buf.append(contentsOf: tmp[0..<n])
                }
                return Response(status: status, headers: hs, body: Data(buf[bodyStart..<(bodyStart + len)]))
            }
            let n = recv(rtsp, &tmp, tmp.count, 0)
            guard n > 0 else { throw ProbeError("\(method): connection closed") }
            buf.append(contentsOf: tmp[0..<n])
        }
    }

    // MARK: - Encoding helpers

    static let ntpBase: UInt64 = 3_900_000_000 << 32

    static func ntp(_ senderSeconds: Double) -> UInt64 {
        ntpBase &+ UInt64(senderSeconds * 4_294_967_296.0)
    }

    static func senderSeconds(_ ntp: UInt64) -> Double { Double(ntp &- ntpBase) / 4_294_967_296.0 }

    /// ALAC escape frame: CPE, no shift, escape=1, raw big-endian 16-bit L/R pairs, END tag.
    static func uncompressedALAC(_ pcm: [Int16]) -> [UInt8] {
        var w = BitWriter()
        w.write(1, 3); w.write(0, 4); w.write(0, 12); w.write(0b0001, 4)
        for s in pcm { w.write(UInt32(UInt16(bitPattern: s)), 16) }
        w.write(7, 3)
        return w.bytes
    }
}

struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private var bit = 0
    mutating func write(_ v: UInt32, _ n: Int) {
        for i in stride(from: n - 1, through: 0, by: -1) {
            if bit == 0 { bytes.append(0) }
            if (v >> UInt32(i)) & 1 == 1 { bytes[bytes.count - 1] |= UInt8(0x80 >> bit) }
            bit = (bit + 1) & 7
        }
    }
}

func be32bytes(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
func be64bytes(_ v: UInt64) -> [UInt8] { be32bytes(UInt32(v >> 32)) + be32bytes(UInt32(v & 0xFFFF_FFFF)) }

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

func Insecure_MD5(_ s: String) -> String { Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

/// RAOP-style AES-128-CBC: IV restarts per packet, trailing partial block in the clear.
final class AESEncryptor {
    let key: [UInt8], iv: [UInt8]
    init(key: [UInt8], iv: [UInt8]) { self.key = key; self.iv = iv }
    func encrypt(_ data: [UInt8]) -> [UInt8] {
        let n = data.count & ~0xF
        var out = data
        guard n > 0 else { return out }
        var moved = 0
        out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in
                _ = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, 16, iv,
                            i.baseAddress, n, o.baseAddress, n, &moved)
            }
        }
        return out
    }
}

/// AudioToolbox ALAC encoder, 352 frames per packet.
final class ALACEncoder {
    private var converter: AudioConverterRef?
    let config: ALACConfig
    private var pending: [Int16] = []
    private var maxPacket: UInt32 = 0

    init() throws {
        var inF = AudioStreamBasicDescription(mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                              mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                              mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var outF = AudioStreamBasicDescription(mSampleRate: 44_100, mFormatID: kAudioFormatAppleLossless,
                                               mFormatFlags: kAppleLosslessFormatFlag_16BitSourceData, mBytesPerPacket: 0,
                                               mFramesPerPacket: 352, mBytesPerFrame: 0, mChannelsPerFrame: 2,
                                               mBitsPerChannel: 0, mReserved: 0)
        var st = AudioConverterNew(&inF, &outF, &converter)
        guard st == noErr, let converter else { throw ProbeError("ALAC encoder: \(st)") }
        var size: UInt32 = 0
        st = AudioConverterGetPropertyInfo(converter, kAudioConverterCompressionMagicCookie, &size, nil)
        guard st == noErr, size > 0 else { throw ProbeError("cookie size \(st)") }
        var cookie = [UInt8](repeating: 0, count: Int(size))
        st = AudioConverterGetProperty(converter, kAudioConverterCompressionMagicCookie, &size, &cookie)
        guard st == noErr, let cfg = ALACConfig(cookie: Data(cookie)) else { throw ProbeError("cookie \(st)") }
        config = cfg
        var ps: UInt32 = 0, psSize = UInt32(4)
        AudioConverterGetProperty(converter, kAudioConverterPropertyMaximumOutputPacketSize, &psSize, &ps)
        maxPacket = max(ps, 4096)
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    private struct Feed { var data: UnsafeMutableRawPointer; var frames: UInt32; var done: Bool }

    func encode(_ pcm: [Int16]) throws -> [UInt8] {
        guard let converter else { throw ProbeError("no converter") }
        var input = pcm
        var out = [UInt8](repeating: 0, count: Int(maxPacket))
        var desc = AudioStreamPacketDescription()
        var packets: UInt32 = 1
        let status: OSStatus = input.withUnsafeMutableBytes { inRaw in
            out.withUnsafeMutableBytes { outRaw in
                var feed = Feed(data: inRaw.baseAddress!, frames: UInt32(pcm.count / 2), done: false)
                var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: maxPacket, mData: outRaw.baseAddress))
                return withUnsafeMutablePointer(to: &feed) { feedPtr in
                    AudioConverterFillComplexBuffer(converter, { _, ioPackets, ioData, _, user in
                        let f = user!.assumingMemoryBound(to: Feed.self)
                        if f.pointee.done { ioPackets.pointee = 0; return 1 }
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mData = f.pointee.data
                        ioData.pointee.mBuffers.mDataByteSize = f.pointee.frames * 4
                        ioData.pointee.mBuffers.mNumberChannels = 2
                        ioPackets.pointee = f.pointee.frames
                        f.pointee.done = true
                        return noErr
                    }, feedPtr, &packets, &abl, &desc)
                }
            }
        }
        guard status == noErr || status == 1, packets == 1 else { throw ProbeError("ALAC encode status \(status) packets \(packets)") }
        return Array(out[0..<Int(desc.mDataByteSize)])
    }
}

/// Minimal BSD UDP socket for the probe's peers.
final class ProbeUDP {
    let fd: Int32
    let port: UInt16

    init(family: Int32) throws {
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        self.fd = fd
        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var ss = sockaddr_storage()
        var len: socklen_t
        if family == AF_INET6 {
            var a = sockaddr_in6(); a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_family = sa_family_t(AF_INET6); a.sin6_addr = in6addr_any
            len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            withUnsafeMutableBytes(of: &ss) { $0.storeBytes(of: a, as: sockaddr_in6.self) }
        } else {
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
            len = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutableBytes(of: &ss) { $0.storeBytes(of: a, as: sockaddr_in.self) }
        }
        let rc = withUnsafePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
        guard rc == 0 else { throw ProbeError("bind udp") }
        var got = sockaddr_storage(); var glen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &got) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &glen) } }
        self.port = withUnsafeBytes(of: got) { raw in
            family == AF_INET6 ? UInt16(bigEndian: raw.load(as: sockaddr_in6.self).sin6_port) : UInt16(bigEndian: raw.load(as: sockaddr_in.self).sin_port)
        }
    }

    static func address(_ host: String, _ port: UInt16) throws -> (sockaddr_storage, socklen_t) {
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC, ai_socktype: SOCK_DGRAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { throw ProbeError("resolve") }
        defer { freeaddrinfo(res) }
        var ss = sockaddr_storage()
        memcpy(&ss, ai.pointee.ai_addr, Int(ai.pointee.ai_addrlen))
        return (ss, ai.pointee.ai_addrlen)
    }

    func send(_ bytes: [UInt8], to addr: (sockaddr_storage, socklen_t)) {
        var a = addr.0
        _ = bytes.withUnsafeBytes { b in
            withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress, b.count, 0, $0, addr.1) } }
        }
    }

    func receive(_ buf: inout [UInt8]) -> (Int, (sockaddr_storage, socklen_t))? {
        var ss = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let n = buf.withUnsafeMutableBytes { b in
            withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, b.baseAddress, b.count, 0, $0, &len) } }
        }
        return n > 0 ? (n, (ss, len)) : nil
    }

    func close() { Darwin.close(fd) }
}
