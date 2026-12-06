import CryptoKit
import Darwin
import Foundation
import SyncCastCore

/// One RTSP control connection (its own thread, blocking reads). The connection that holds the
/// receiver's play lock owns the session: UDP stream, timeline, sink.
final class RTSPConnection {
    let fd: Int32
    let peer: SocketAddress
    let local: SocketAddress
    private weak var receiver: RAOPReceiver?
    private let finished = DispatchSemaphore(value: 0)
    private let stateLock = NSLock()
    private let fdLock = NSLock()
    private var fdClosed = false

    // Request-thread state.
    private var parser = RTSPRequestParser()
    private var authorized = false
    private var nonce: String?
    private var announce: AnnounceInfo?
    private var userAgent: String?
    private var clientName: String?
    private var airPlayVersion = 0

    // Session state (guarded by stateLock; read by the watchdog / other connections).
    private var stream: RTPStream?
    private var sink: AudioSink?
    private var sinkStart: Task<Void, Never>?
    private var hasPlayLock = false
    private var recording = false
    private var recordTime: Double?
    private var flushTime: Double?
    private var sessionReported = false
    private var volume: Float?
    private var track = TrackInfo()
    private var lastActivity: Double
    private let createdAt: Double

    init(fd: Int32, peer: SocketAddress, local: SocketAddress, receiver: RAOPReceiver) {
        self.fd = fd
        self.peer = peer
        self.local = local
        self.receiver = receiver
        createdAt = HostClock.now()
        lastActivity = createdAt
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        // Detect senders that vanish without closing (left the network, slept): ~40 s.
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
        var idle: Int32 = 20, intvl: Int32 = 5, cnt: Int32 = 4
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, socklen_t(MemoryLayout<Int32>.size))
    }

    var timeline: AudioTimeline? { stateLock.withLock { stream?.timeline } }
    var streamStatistics: StreamStatistics? { stateLock.withLock { stream }?.statistics }

    func start() {
        let t = Thread { [self] in
            run()
            finished.signal()
        }
        t.name = "receiver.rtsp"
        t.start()
    }

    /// Unblocks the reader; the thread then ends the session and exits. Never touches a closed
    /// descriptor (its number may already belong to another socket).
    func terminate() {
        fdLock.withLock { if !fdClosed { shutdown(fd, SHUT_RDWR) } }
    }

    func waitUntilFinished(timeout: Double) { _ = finished.wait(timeout: .now() + timeout) }

    /// Pre-emptible: no audio has flowed for 5 s (paused, never started, or abandoned).
    /// Based on audio flow, not on FLUSH: pyatv sends a FLUSH right after RECORD and then streams.
    func isIdle(now: Double) -> Bool {
        stateLock.withLock {
            guard let stream else { return now - lastActivity > 10 }
            let lastAudio = stream.statistics.lastAudioTime
            return now - max(lastAudio, recordTime ?? createdAt, lastActivity) > 5
        }
    }

    /// A session holding the speaker with neither audio nor RTSP traffic for `timeout`. A paused
    /// session (FLUSH with no audio since) is kept for as long as its TCP connection lives.
    func isDead(now: Double, timeout: Double) -> Bool {
        stateLock.withLock {
            guard hasPlayLock else { return false }
            let lastAudio = stream?.statistics.lastAudioTime ?? 0
            if let f = flushTime, lastAudio < f { return false }
            return now - max(lastAudio, lastActivity) > timeout
        }
    }

    // MARK: - Connection loop

    private func run() {
        Log.info("receiver", "RTSP connection from \(peer)")
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
        defer { buf.deallocate() }
        var open = true
        while open {
            let n = recv(fd, buf, 65_536, 0)
            if n <= 0 { break }
            parser.append(Data(bytes: buf, count: n))
            parsing: while true {
                switch parser.next() {
                case .needMore:
                    break parsing
                case .malformed(let why):
                    Log.warn("receiver", "malformed RTSP from \(peer): \(why)")
                    var r = RTSPResponse(400)
                    r.closeAfter = true
                    send(r, proto: "RTSP/1.0", cseq: nil)
                    open = false
                    break parsing
                case .request(let req):
                    stateLock.withLock { lastActivity = HostClock.now() }
                    var resp = handle(req)
                    if let challenge = req.header("Apple-Challenge"),
                       let r = RAOPCrypto.appleResponse(challengeBase64: challenge, localAddress: local.addressBytes,
                                                        hardwareAddress: receiver?.deviceID ?? []) {
                        resp.add("Apple-Response", r)
                    }
                    send(resp, proto: req.proto, cseq: req.header("CSeq"))
                    if resp.closeAfter { open = false; break parsing }
                }
            }
        }
        endSession(reason: "connection closed")
        fdLock.withLock { fdClosed = true; Darwin.close(fd) }
        receiver?.connectionFinished(self)
        Log.info("receiver", "RTSP connection from \(peer) closed")
    }

    private func send(_ resp: RTSPResponse, proto: String, cseq: String?) {
        var r = resp
        var head: [(String, String)] = []
        if let cseq { head.append(("CSeq", cseq)) }
        head.append(("Server", "AirTunes/105.1"))
        r.headers = head + r.headers
        let data = r.serialized(proto: proto)
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let w = Darwin.send(fd, raw.baseAddress! + off, raw.count - off, 0)
                if w <= 0 { return }
                off += w
            }
        }
    }

    // MARK: - Requests

    private func handle(_ req: RTSPRequest) -> RTSPResponse {
        if let pw = receiver?.configuration.password, !authorized {
            if checkDigest(req, password: pw) {
                authorized = true
            } else {
                let n = nonce ?? Self.makeNonce()
                nonce = n
                var r = RTSPResponse(401)
                // Exactly this shape: some senders split the header on quotes.
                r.add("WWW-Authenticate", "Digest realm=\"raop\", nonce=\"\(n)\"")
                return r
            }
        }
        switch req.method.uppercased() {
        case "OPTIONS":
            var r = RTSPResponse(200)
            r.add("Public", "ANNOUNCE, SETUP, RECORD, PAUSE, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER, POST, GET")
            return r
        case "ANNOUNCE": return handleAnnounce(req)
        case "SETUP": return handleSetup(req)
        case "RECORD": return handleRecord(req)
        case "FLUSH", "PAUSE": return handleFlush(req)
        case "TEARDOWN":
            endSession(reason: "teardown")
            var r = RTSPResponse(200)
            r.add("Connection", "close")
            r.closeAfter = true
            return r
        case "SET_PARAMETER": return handleSetParameter(req)
        case "GET_PARAMETER": return handleGetParameter(req)
        case "POST":
            // pyatv keep-alive; AirPlay 2 pairing / FairPlay endpoints are not supported.
            return RTSPResponse(req.uri.hasSuffix("/feedback") ? 200 : 404)
        case "GET":
            return RTSPResponse(404)
        default:
            Log.debug("receiver", "unhandled method \(req.method) \(req.uri)")
            return RTSPResponse(501)
        }
    }

    private func handleAnnounce(_ req: RTSPRequest) -> RTSPResponse {
        let info: AnnounceInfo
        do {
            info = try AnnounceInfo.parse(sdp: req.bodyText)
        } catch {
            Log.warn("receiver", "ANNOUNCE from \(peer) rejected: \(error)")
            return RTSPResponse(400)
        }
        guard let receiver else { return RTSPResponse(500) }
        if !stateLock.withLock({ hasPlayLock }) {
            switch receiver.acquirePlayLock(self) {
            case .refused: return RTSPResponse(453)
            case .granted, .preempted: stateLock.withLock { hasPlayLock = true }
            }
        }
        // A repeated ANNOUNCE replaces the previous stream description (and its timeline, so the
        // sink is restarted by the next RECORD).
        let (old, oldSink, oldStart) = stateLock.withLock { () -> (RTPStream?, AudioSink?, Task<Void, Never>?) in
            let r = (stream, sink, sinkStart)
            stream = nil; sink = nil; sinkStart = nil; recording = false; recordTime = nil; flushTime = nil
            return r
        }
        old?.stop()
        if let oldSink { Task.detached { await oldStart?.value; await oldSink.stop() } }
        announce = info
        userAgent = req.header("User-Agent")
        clientName = req.header("X-Apple-Client-Name")
        airPlayVersion = RAOPPlayout.airPlayVersion(userAgent: userAgent)
        Log.info("receiver", "ANNOUNCE from \(peer): \(info.codec)\(info.encrypted ? " AES" : "") UA=\(userAgent ?? "-") v\(airPlayVersion)")
        return RTSPResponse(200)
    }

    private func handleSetup(_ req: RTSPRequest) -> RTSPResponse {
        guard let info = announce, stateLock.withLock({ hasPlayLock }), let receiver else { return RTSPResponse(455) }
        let transport = req.header("Transport") ?? ""
        func param(_ name: String) -> UInt16? {
            for part in transport.split(separator: ";") {
                let kv = part.split(separator: "=", maxSplits: 1)
                if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces) == name { return UInt16(kv[1].trimmingCharacters(in: .whitespaces)) }
            }
            return nil
        }
        guard let cport = param("control_port"), let tport = param("timing_port") else {
            Log.warn("receiver", "SETUP without control/timing ports: \(transport)")
            return RTSPResponse(451)
        }
        if let existing = stateLock.withLock({ stream }) {
            // Duplicate SETUP: answer with the ports we already have.
            return setupResponse(existing)
        }
        let config = RTPStream.Config(codec: info.codec, aesKey: info.aesKey, aesIV: info.aesIV, peer: peer,
                                      clientControlPort: cport, clientTimingPort: tport,
                                      minLatency: info.minLatency, maxLatency: info.maxLatency,
                                      airPlayVersion: airPlayVersion, impairment: receiver.configuration.impairment,
                                      syncCastSender: userAgent?.hasPrefix("SyncCast/") ?? false)
        let s: RTPStream
        do {
            s = try RTPStream(config: config, timeline: AudioTimeline(sampleRate: RAOPPlayout.sampleRate, minimumCapacitySeconds: 12))
        } catch {
            Log.error("receiver", "SETUP failed: \(error)")
            return RTSPResponse(500)
        }
        stateLock.withLock { stream = s }
        s.start()   // timing exchanges start now, so the clock has converged before audio plays
        Log.info("receiver", "SETUP \(peer): server \(s.serverPort) control \(s.controlPort) timing \(s.timingPort) ← client control \(cport) timing \(tport)")
        return setupResponse(s)
    }

    private func setupResponse(_ s: RTPStream) -> RTSPResponse {
        var r = RTSPResponse(200)
        r.add("Transport", "RTP/AVP/UDP;unicast;interleaved=0-1;mode=record;control_port=\(s.controlPort);timing_port=\(s.timingPort);server_port=\(s.serverPort)")
        r.add("Session", "1")
        r.add("Audio-Jack-Status", "connected; type=analog")
        return r
    }

    private func handleRecord(_ req: RTSPRequest) -> RTSPResponse {
        guard let receiver, let s = stateLock.withLock({ stream }) else { return RTSPResponse(455) }
        var needSink = false
        var report = false
        stateLock.withLock {
            flushTime = nil
            if !recording {
                recording = true
                recordTime = HostClock.now()
                needSink = sink == nil
                if !sessionReported { sessionReported = true; report = true }
            }
        }
        if needSink {
            // App code runs outside our locks.
            let newSink = receiver.makeSink()
            s.setOutputLead(newSink.requiredDelay)
            let context = PlaybackContext(timeline: s.timeline, presentationDelay: 0)
            let accepted = stateLock.withLock { () -> Bool in
                guard recording, sink == nil, stream === s else { return false }
                sink = newSink
                if let v = volume { newSink.volume = v }
                sinkStart = Task.detached {
                    do { try await newSink.start(context: context) } catch {
                        Log.error("receiver", "sink \(newSink.descriptor.name) failed to start: \(error)")
                        receiver.notifySinkStartFailure(error, sink: newSink)
                    }
                }
                return true
            }
            if !accepted { Log.info("receiver", "session ended while its sink was being created") }
        }
        if report { receiver.notifySession(sessionInfo) }
        var r = RTSPResponse(200)
        r.add("Audio-Latency", String(RAOPPlayout.audioLatencyHeaderFrames))
        return r
    }

    private var sessionInfo: ReceiverSession {
        let name = clientName ?? userAgent ?? peer.ipString
        return ReceiverSession(senderName: name, senderAddress: peer.ipString)
    }

    private func handleFlush(_ req: RTSPRequest) -> RTSPResponse {
        guard let s = stateLock.withLock({ stream }) else { return RTSPResponse(req.method.uppercased() == "PAUSE" ? 200 : 455) }
        var rtptime: UInt32?
        if let info = req.header("RTP-Info"), let r = info.range(of: "rtptime=") {
            rtptime = UInt32(info[r.upperBound...].prefix { $0.isNumber })
        }
        stateLock.withLock { flushTime = HostClock.now() }
        s.flush(rtpTime: rtptime)
        return RTSPResponse(200)
    }

    private func handleSetParameter(_ req: RTSPRequest) -> RTSPResponse {
        let type = (req.header("Content-Type") ?? "").lowercased()
        guard let receiver else { return RTSPResponse(500) }
        // Only the connection that owns the session may change what plays and what the app
        // shows. Others (a second sender that was refused, one that has not ANNOUNCEd yet, a
        // pre-empted one) have their values kept on the connection — applied if it later owns
        // the session — and answered 200 like any receiver, but they fire no callbacks.
        let isOwner = stateLock.withLock { hasPlayLock } && receiver.ownsPlayLock(self)
        if type.hasPrefix("text/parameters") {
            for raw in req.bodyText.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.lowercased().hasPrefix("volume:"), let db = Float(line.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
                    let v = Self.volumeFraction(dB: db)
                    let s = stateLock.withLock { () -> AudioSink? in volume = v; return sink }
                    if isOwner { receiver.notifyVolume(v, sink: s) }
                } else if line.lowercased().hasPrefix("progress:") {
                    let parts = line.dropFirst(9).trimmingCharacters(in: .whitespaces).split(separator: "/").compactMap { UInt32($0) }
                    if parts.count == 3, isOwner { receiver.notifyProgress(parts[0], parts[1], parts[2]) }
                }
            }
        } else if type.hasPrefix("application/x-dmap-tagged") {
            let items = DMAP.parse(req.body)
            let t = stateLock.withLock { () -> TrackInfo in
                let title = DMAP.string(items, "minm"), artist = DMAP.string(items, "asar"), album = DMAP.string(items, "asal")
                if title != track.title || artist != track.artist || album != track.album {
                    track.artwork = nil   // a new track: its artwork follows separately
                }
                track.title = title; track.artist = artist; track.album = album
                return track
            }
            if isOwner { receiver.notifyTrack(t) }
        } else if type.hasPrefix("image/") {
            let t = stateLock.withLock { () -> TrackInfo in
                track.artwork = (type.hasPrefix("image/none") || req.body.isEmpty) ? nil : req.body
                return track
            }
            if isOwner { receiver.notifyTrack(t) }
        }
        return RTSPResponse(200)
    }

    private func handleGetParameter(_ req: RTSPRequest) -> RTSPResponse {
        var r = RTSPResponse(200)
        if req.bodyText.lowercased().contains("volume") {
            let v = stateLock.withLock { volume } ?? 1
            let db: Float = v <= 0 ? -144 : -30 + 30 * v
            r.add("Content-Type", "text/parameters")
            r.body = Data(String(format: "volume: %.6f\r\n", db).utf8)
        }
        return r
    }

    /// AirPlay volume: −144 = mute, otherwise −30…0 dB, linear in slider position.
    public static func volumeFraction(dB: Float) -> Float {
        if dB <= -144 || dB.isNaN { return 0 }
        return min(max((dB + 30) / 30, 0), 1)
    }

    // MARK: - Session end

    /// Idempotent; safe from any thread.
    func endSession(reason: String) {
        let (s, k, starting, reported, held) = stateLock.withLock { () -> (RTPStream?, AudioSink?, Task<Void, Never>?, Bool, Bool) in
            let r = (stream, sink, sinkStart, sessionReported, hasPlayLock)
            stream = nil; sink = nil; sinkStart = nil; sessionReported = false; hasPlayLock = false
            recording = false; recordTime = nil; flushTime = nil
            return r
        }
        guard held || s != nil || k != nil else { return }
        let stats = s?.statistics
        s?.stop()
        // Stop only after start() returned, so a sink is never left running.
        if let k { Task.detached { await starting?.value; await k.stop() } }
        receiver?.releasePlayLock(self, statistics: stats)
        if reported { receiver?.notifySession(nil) }
        if s != nil { Log.info("receiver", "session from \(peer.ipString) ended (\(reason)); \(stats?.summary ?? "")") }
    }

    // MARK: - Digest auth

    private static func makeNonce() -> String {
        var b = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return b.map { String(format: "%02X", $0) }.joined()
    }

    private func checkDigest(_ req: RTSPRequest, password: String) -> Bool {
        guard let nonce, let h = req.header("Authorization"), h.lowercased().hasPrefix("digest ") else { return false }
        var fields: [String: String] = [:]
        let scanner = h.dropFirst(7)
        for part in scanner.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            var value = kv[1].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            fields[key] = value
        }
        guard let user = fields["username"], let realm = fields["realm"], let uri = fields["uri"],
              let response = fields["response"], fields["nonce"] == nonce else { return false }
        func md5(_ s: String) -> String { Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }
        let ha1 = md5("\(user):\(realm):\(password)"), ha2 = md5("\(req.method):\(uri)")
        // iTunes uses upper-case hex for the intermediate digests; accept either convention.
        let lower = md5("\(ha1):\(nonce):\(ha2)")
        let upper = md5("\(ha1.uppercased()):\(nonce):\(ha2.uppercased())")
        let given = response.lowercased()
        return given == lower || given == upper
    }
}
