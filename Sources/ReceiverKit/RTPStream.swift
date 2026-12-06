import Accelerate
import Darwin
import Foundation
import os
import SyncCastCore

/// Counters and estimates of one stream, published by the stream thread a few times a second.
public struct StreamStatistics: Sendable {
    public var packets = 0              // unique audio packets decoded
    public var lost = 0                 // never arrived in time (played as silence)
    public var resendRequested = 0      // packets asked for again
    public var resent = 0               // recovered through the control channel
    public var reordered = 0            // late arrivals on the audio port that filled a gap
    public var late = 0                 // arrived after (or too close to) their play time
    public var duplicates = 0
    public var decodeErrors = 0
    public var dropped = 0              // stale (pre-flush) or out-of-range packets
    public var flushes = 0
    public var restarts = 0
    public var mappingEpochs = 0        // discontinuous mapping publications
    public var mappingRefinements = 0
    public var mappingFPS = 0.0
    public var clockSamples = 0
    public var clockSteps = 0
    public var clockMinRTT = 0.0
    public var clockResidual = 0.0
    public var clockDriftPPM = 0.0
    public var clockOffsetChange = 0.0  // offset now − first estimate (s)
    public var clockOffset = 0.0        // sender-relative − host (s), see `RTPStream.senderSeconds`
    public var syncPoints = 0
    public var syncReanchors = 0
    public var syncRatePPM = 0.0
    public var latencyFrames: Int64 = 0
    public var jitter = 0.0             // RFC 3550 interarrival jitter (s)
    public var lastAudioTime = 0.0      // host time of the newest audio packet
    public var compressedALAC = 0
    public var uncompressedALAC = 0

    public var summary: String {
        String(format: "pkts %d lost %d resent %d/%d late %d reord %d dup %d | clock %+.1fµs drift %+.2fppm rtt %.2fms resid %.0fµs n=%d steps %d | jitter %.2fms | latency %lld fr | fps %.3f epochs %d sync-reanchors %d restarts %d",
               packets, lost, resent, resendRequested, late, reordered, duplicates,
               clockOffsetChange * 1e6, clockDriftPPM, clockMinRTT * 1e3, clockResidual * 1e6, clockSamples, clockSteps,
               jitter * 1e3, latencyFrames, mappingFPS, mappingEpochs, syncReanchors, restarts)
    }
}

/// The UDP side of one RAOP session: audio / control / timing sockets and their threads, plus the
/// stream thread that is the single writer of the session's `AudioTimeline` (decode, write,
/// resend bookkeeping, clock + sync models, mapping publication).
final class RTPStream {
    struct Config {
        var codec: RAOPCodec
        var aesKey: Data?
        var aesIV: Data?
        var peer: SocketAddress
        var clientControlPort: UInt16
        var clientTimingPort: UInt16
        var minLatency: Int64?
        var maxLatency: Int64?
        var airPlayVersion: Int
        var impairment: NetworkImpairment?
        /// The sender is SyncCast (User-Agent): its sync packets come from a smoothed clock.
        var syncCastSender = false
    }

    let timeline: AudioTimeline
    let config: Config
    private let audioSocket: UDPSocket
    private let controlSocket: UDPSocket
    private let timingSocket: UDPSocket
    private let clientControl: SocketAddress
    private let clientTiming: SocketAddress

    var serverPort: UInt16 { audioSocket.localPort }
    var controlPort: UInt16 { controlSocket.localPort }
    var timingPort: UInt16 { timingSocket.localPort }

    private let events = EventQueue(capacity: 2048, slotBytes: 2048)
    private let group = DispatchGroup()
    private let runFlag = OSAllocatedUnfairLock(initialState: true)
    private var running: Bool { runFlag.withLock { $0 } }
    private let statsLock = OSAllocatedUnfairLock(initialState: StreamStatistics())
    private let impairment: ImpairmentLine?

    // MARK: stream-thread state
    private let decoder: RAOPAudioDecoder
    private let decryptor: AESPacketDecryptor?
    private let clock = ClockEstimator()
    private let sync: SyncTracker
    private var stats = StreamStatistics()
    private var ntpBase: UInt64?
    private var unwrapRef: Int64?
    private var expectedSeq: UInt16?
    private var flushUntil: UInt32?
    private var awaitingSyncAfterFlush = false
    private var audioSinceFlush = 0
    private var everReceivedAudio = false
    private var firstFrame: Int64?
    private var lastLatency: Int64?
    private var mappingDirty = false
    private var lastMappingUpdate = 0.0
    private var lastStatsPublish = 0.0
    private var lastTransit: Double?
    /// Smoothed time between a packet's arrival and its play time (s): the buffer resends can use.
    private var leadEMA = 1.0
    /// How long before a frame's play time the output sink reads it (its `requiredDelay`).
    private let outputLeadLock = OSAllocatedUnfairLock(initialState: 0.05)
    private var outOfRangeRun = 0
    private var resendSeq: UInt16 = 1
    private var missing: [MissingPacket] = []
    private let decryptBuffer: UnsafeMutablePointer<UInt8>
    private let pcmBuffer: UnsafeMutablePointer<Int16>
    private let floatBuffer: UnsafeMutablePointer<Float>
    private static let maxFrames = 8192

    // Timing-thread state.
    private var lastTimingRequest = 0.0

    private struct MissingPacket {
        var seq: UInt16
        var frame: Int64
        var detected: Double
        var nextRequest: Double
        var attempts: Int
    }

    init(config: Config, timeline: AudioTimeline) throws {
        self.config = config
        self.timeline = timeline
        sync = SyncTracker(earlyRateFit: config.syncCastSender)
        let peer = config.peer.unmapped()
        let family = peer.family
        audioSocket = try UDPSocket(family: family, receiveTimeout: 0.1)
        controlSocket = try UDPSocket(family: family, receiveTimeout: 0.1)
        timingSocket = try UDPSocket(family: family, receiveTimeout: 0.02)
        var c = peer; c.port = config.clientControlPort; clientControl = c
        var t = peer; t.port = config.clientTimingPort; clientTiming = t
        decoder = try RAOPAudioDecoder(codec: config.codec)
        if let key = config.aesKey, let iv = config.aesIV {
            guard let d = AESPacketDecryptor(key: key, iv: iv) else { throw DecoderError.converter(-1) }
            decryptor = d
        } else {
            decryptor = nil
        }
        decryptBuffer = .allocate(capacity: 4096)
        pcmBuffer = .allocate(capacity: Self.maxFrames * 2)
        floatBuffer = .allocate(capacity: Self.maxFrames * 2)
        if let imp = config.impairment, imp.affectsNetwork { impairment = ImpairmentLine(imp) } else { impairment = nil }
        // Timing requests go out in pairs (see sendTimingRequest): keep the estimator's window
        // limited by time (240 s), not by its sample count.
        clock.maxSamples = 1_200
    }

    deinit {
        decryptBuffer.deallocate()
        pcmBuffer.deallocate()
        floatBuffer.deallocate()
    }

    func start() {
        spawn("raop.audio") { [unowned self] in self.receiveLoop(self.audioSocket, control: false) }
        spawn("raop.control") { [unowned self] in self.receiveLoop(self.controlSocket, control: true) }
        spawn("raop.timing") { [unowned self] in self.timingLoop() }
        spawn("raop.stream") { [unowned self] in self.streamLoop() }
    }

    /// Stops all threads and closes the sockets. Blocks until the threads have exited.
    func stop() {
        guard runFlag.withLock({ let was = $0; $0 = false; return was }) else { return }
        events.push(kind: .stop, time: HostClock.now())
        impairment?.stop()
        guard group.wait(timeout: .now() + 2) == .success else {
            // Never close a descriptor a thread may still use: its number would be reused.
            Log.error("receiver", "stream threads did not stop in time; leaking their sockets")
            return
        }
        audioSocket.close(); controlSocket.close(); timingSocket.close()
    }

    /// FLUSH: drop buffered audio; `rtpTime` (from RTP-Info) is the first frame of the new run.
    func flush(rtpTime: UInt32?) {
        events.push(kind: .flush, time: HostClock.now(), u0: UInt64(rtpTime ?? 0), u1: rtpTime == nil ? 0 : 1)
    }

    var statistics: StreamStatistics { statsLock.withLock { $0 } }

    /// The session's output sink reads frames this long before they are due (any thread).
    func setOutputLead(_ seconds: Double) {
        outputLeadLock.withLock { $0 = min(max(seconds.isFinite ? seconds : 0.05, 0), 1.0) }
    }

    private func spawn(_ name: String, _ body: @escaping () -> Void) {
        group.enter()
        let t = Thread { [group] in
            body()
            group.leave()
        }
        t.name = name
        t.qualityOfService = .userInteractive
        t.start()
    }

    // MARK: - Receive threads

    private func receiveLoop(_ socket: UDPSocket, control: Bool) {
        let buf = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 8)
        defer { buf.deallocate() }
        while running {
            // No source-address filter (shairport-sync has none either): a multi-homed sender may
            // pick a different source address for UDP than for its RTSP connection.
            guard let (n, _, time) = socket.receive(into: buf, capacity: 4096), n >= 4 else { continue }
            let bytes = buf.assumingMemoryBound(to: UInt8.self)
            let type = bytes[1] & 0x7F
            var kind: EventQueue.Kind
            var start = 0
            if control {
                switch type {
                case 0x54: kind = .sync                          // 0xD4
                case 0x56: kind = .resent; start = 4             // 0xD6: 4-byte header + RTP packet
                default: continue
                }
            } else {
                kind = .audio
            }
            deliver(kind: kind, bytes: UnsafeRawPointer(bytes + start), count: n - start, time: time)
        }
    }

    private func deliver(kind: EventQueue.Kind, bytes: UnsafeRawPointer, count: Int, time: Double,
                         u0: UInt64 = 0, u1: UInt64 = 0, d0: Double = 0) {
        guard let line = impairment else {
            events.push(kind: kind, bytes: bytes, count: count, time: time, u0: u0, u1: u1, d0: d0)
            return
        }
        guard let d = line.transit() else { return }
        let copy = Data(bytes: bytes, count: count)
        let due = time + d
        line.schedule(at: due) { [weak self] in
            copy.withUnsafeBytes { self?.events.push(kind: kind, bytes: $0.baseAddress!, count: count, time: due, u0: u0, u1: u1, d0: d0) }
        }
    }

    private func sendRequest(_ packet: [UInt8], to address: SocketAddress, on socket: UDPSocket) {
        guard let line = impairment else {
            socket.send(packet, to: address)
            return
        }
        guard let d = line.transit() else { return }
        line.schedule(at: HostClock.now() + d) { socket.send(packet, to: address) }
    }

    // MARK: - Timing thread

    private func timingLoop() {
        let buf = UnsafeMutableRawPointer.allocate(byteCount: 512, alignment: 8)
        defer { buf.deallocate() }
        var sent = 0
        let start = HostClock.now()
        var nextSend = start
        while running {
            let now = HostClock.now()
            if now >= nextSend {
                sendTimingRequest()
                sent += 1
                nextSend = now + ClockEstimator.requestInterval(sent: sent, elapsed: now - start)
            }
            guard let (n, from, time) = timingSocket.receive(into: buf, capacity: 512), n >= 32 else { continue }
            let p = buf.assumingMemoryBound(to: UInt8.self)
            switch p[1] & 0x7F {
            case 0x53:  // 0xD3 timing reply
                let origin = be64(p + 8), recv = be64(p + 16), xmit = be64(p + 24)
                var t1 = NTP.toHost(origin)
                // Our requests carry host time in the transmit field; a sender that does not echo
                // it gets matched with the most recent request.
                if origin == 0 || t1 > time || t1 < time - 1.0 { t1 = lastTimingRequest }
                guard t1 > 0 else { continue }
                deliver(kind: .timing, bytes: UnsafeRawPointer(p), count: 0, time: time, u0: recv, u1: xmit, d0: t1)
            case 0x52:  // 0xD2: the sender asks us (some do) — answer with host time
                var reply = [UInt8](repeating: 0, count: 32)
                reply[0] = 0x80; reply[1] = 0xD3; reply[2] = 0x00; reply[3] = 0x07
                for i in 0..<8 { reply[8 + i] = p[24 + i] }
                put64(&reply, 16, NTP.fromHost(time))
                put64(&reply, 24, NTP.fromHost(HostClock.now()))
                timingSocket.send(reply, to: from)
            default:
                break
            }
        }
    }

    private func sendTimingRequest() {
        func packet(t1: Double) -> [UInt8] {
            var req = [UInt8](repeating: 0, count: 32)
            req[0] = 0x80; req[1] = 0xD2; req[2] = 0x00; req[3] = 0x07
            put64(&req, 24, NTP.fromHost(t1))
            return req
        }
        guard let line = impairment else {
            // A pair, ~30 µs apart. After an idle period the first datagram takes a slower path
            // (thread / kernel input / radio wake-up) than the reply that follows it, which
            // biases the offset estimate by half the difference — measured end to end on
            // loopback: +14 µs clock error, 28 µs request/reply asymmetry. The second request
            // and both replies travel warm; the one-way minima pick the warm samples.
            var t1 = HostClock.now()
            timingSocket.send(packet(t1: t1), to: clientTiming)
            let warm = t1 + 30e-6
            while HostClock.now() < warm {}
            t1 = HostClock.now()
            lastTimingRequest = t1
            timingSocket.send(packet(t1: t1), to: clientTiming)
            return
        }
        // Simulated outbound delay d: stamp the request as if it left exactly d before the
        // impairment thread actually releases it (that thread may wake late).
        guard let d = line.transit() else { return }
        let socket = timingSocket, address = clientTiming
        line.schedule(at: HostClock.now() + d) { socket.send(packet(t1: HostClock.now() - d), to: address) }
    }

    // MARK: - Stream thread

    private func streamLoop() {
        var stop = false
        while !stop {
            events.wait(timeout: 0.005)
            events.drain { kind, ptr, count, time, u0, u1, d0 in
                switch kind {
                case .audio: handleAudio(ptr, count, time, resent: false)
                case .resent: handleAudio(ptr, count, time, resent: true)
                case .sync: handleSync(ptr, count, time)
                case .timing: handleTiming(t1: d0, t2: u0, t3: u1, t4: time)
                case .flush: handleFlush(rtpTime: u1 != 0 ? UInt32(truncatingIfNeeded: u0) : nil, now: time)
                case .stop: stop = true
                }
            }
            if !stop { tick(HostClock.now()) }
        }
        timeline.reset()
        publishStats()
    }

    /// Sender NTP timestamp → seconds relative to the first sender timestamp of the session
    /// (keeps full precision in a Double), with the test clock impairment applied.
    private func senderSeconds(_ ntp: UInt64) -> Double {
        if ntpBase == nil { ntpBase = ntp }
        var s = Double(Int64(bitPattern: ntp &- ntpBase!)) / 4_294_967_296.0
        if let imp = config.impairment { s = s * (1 + imp.clockDriftPPM * 1e-6) + imp.clockOffset }
        return s
    }

    @inline(__always)
    private func unwrap(_ ts: UInt32, advance: Bool) -> Int64 {
        guard let ref = unwrapRef else {
            unwrapRef = Int64(ts)
            return Int64(ts)
        }
        let v = ref + Int64(Int32(bitPattern: ts &- UInt32(truncatingIfNeeded: ref)))
        if advance, v > ref { unwrapRef = v }
        return v
    }

    private func handleTiming(t1: Double, t2: UInt64, t3: UInt64, t4: Double) {
        let s = ClockSample(t1: t1, t2: senderSeconds(t2), t3: senderSeconds(t3), t4: t4)
        // A step only re-anchors the output if it moves the mapping by more than the threshold
        // in updateMapping; smaller corrections are slewed by the sink.
        clock.add(s)
        mappingDirty = true
    }

    private func handleSync(_ p: UnsafePointer<UInt8>, _ count: Int, _ arrival: Double) {
        guard count >= 20 else { return }
        let firstAfterFlush = p[0] & 0x10 != 0
        if awaitingSyncAfterFlush {
            // A sync sent before the FLUSH may still be in flight; wait for the marked one or audio.
            guard firstAfterFlush || audioSinceFlush > 0 else { return }
            awaitingSyncAfterFlush = false
        }
        let seqField = UInt16(p[2]) << 8 | UInt16(p[3])
        let rtlt = be32(p + 4), ntp = be64(p + 8), rt = be32(p + 16)
        let latency = RAOPPlayout.latency(rtpNow: rt, rtpNowMinusLatency: rtlt, syncSequenceField: seqField,
                                          airPlayVersion: config.airPlayVersion,
                                          minimumLatency: config.minLatency, maximumLatency: config.maxLatency) ?? lastLatency
        guard let latency else { return }
        if latency != lastLatency, lastLatency != nil {
            Log.info("receiver", "sync latency changed \(lastLatency!) → \(latency) frames")
        }
        lastLatency = latency
        let anchor = unwrap(rt, advance: false) - latency
        // Small sender re-anchors (e.g. a sync-trim change sent without FLUSH) are followed as
        // refinements; only > 20 ms jumps re-lock the sink (decided in updateMapping).
        sync.add(frame: anchor, senderTime: senderSeconds(ntp))
        mappingDirty = true
    }

    private func handleFlush(rtpTime: UInt32?, now: Double) {
        // shairport-sync ignores a FLUSH before the first packet (pyatv sends one right after RECORD).
        guard everReceivedAudio else { return }
        stats.flushes += 1
        resetPlayback()
        flushUntil = rtpTime
        awaitingSyncAfterFlush = true
        Log.info("receiver", "flush\(rtpTime.map { " until \($0)" } ?? "")")
    }

    /// Drops buffered audio and the sender's anchor; the clock model survives.
    private func resetPlayback() {
        timeline.reset()
        sync.reset()
        missing.removeAll(keepingCapacity: true)
        expectedSeq = nil
        firstFrame = nil
        lastTransit = nil
        audioSinceFlush = 0
    }

    private func handleAudio(_ p: UnsafePointer<UInt8>, _ count: Int, _ arrival: Double, resent: Bool) {
        guard count >= 12, p[0] & 0xC0 == 0x80, p[1] & 0x7F == 0x60 else { return }
        var headerLength = 12 + 4 * Int(p[0] & 0x0F)
        if p[0] & 0x10 != 0, count >= headerLength + 4 {
            headerLength += 4 + 4 * (Int(p[headerLength + 2]) << 8 | Int(p[headerLength + 3]))
        }
        guard count > headerLength else { return }
        let marker = p[1] & 0x80 != 0
        let seq = UInt16(p[2]) << 8 | UInt16(p[3])
        let ts = be32(p + 4)

        if let until = flushUntil {
            if Int32(bitPattern: ts &- until) < 0 { stats.dropped += 1; return }
            flushUntil = nil
        }

        var frame = unwrap(ts, advance: false)
        // A jump far outside the ring (new stream without FLUSH, or junk) re-seeds everything
        // once it is confirmed (marker bit, or three consecutive packets).
        let head = timeline.head
        if firstFrame != nil, !resent, frame > head + 5 * 44_100 || frame < head - Int64(timeline.capacityFrames) {
            outOfRangeRun += 1
            guard marker || outOfRangeRun >= 3 else { stats.dropped += 1; return }
            Log.info("receiver", "stream restart at seq \(seq) (frame jump \(frame - head))")
            stats.restarts += 1
            resetPlayback()
            unwrapRef = Int64(ts)
            frame = Int64(ts)
            awaitingSyncAfterFlush = true
        }
        outOfRangeRun = 0

        // Sequence bookkeeping: loss detection and recovery.
        if let exp = expectedSeq {
            let d = Int16(bitPattern: seq &- exp)
            if d == 0 {
                expectedSeq = seq &+ 1
            } else if d > 0 {
                if d < 512 { markMissing(first: exp, count: Int(d), nextFrame: frame, now: arrival) }
                expectedSeq = seq &+ 1
            } else {
                if let i = missing.firstIndex(where: { $0.seq == seq }) {
                    missing.remove(at: i)
                    if resent { stats.resent += 1 } else { stats.reordered += 1 }
                } else {
                    stats.duplicates += 1
                    return
                }
            }
        } else {
            expectedSeq = seq &+ 1
        }
        _ = unwrap(ts, advance: true)

        // Decrypt + decode.
        let payload = p + headerLength
        let payloadLength = min(count - headerLength, 4096)
        var src = payload
        if let decryptor {
            decryptor.decrypt(payload, count: payloadLength, into: decryptBuffer)
            src = UnsafePointer(decryptBuffer)
        }
        guard let frames = decoder.decode(src, count: payloadLength, into: pcmBuffer, maxFrames: Self.maxFrames), frames > 0 else {
            stats.decodeErrors += 1
            return
        }
        let channels = config.codec.channels
        if channels == 2 {
            vDSP_vflt16(pcmBuffer, 1, floatBuffer, 1, vDSP_Length(frames * 2))
        } else {
            for i in 0..<frames {
                let v = Float(pcmBuffer[i]); floatBuffer[2 * i] = v; floatBuffer[2 * i + 1] = v
            }
        }
        var scale: Float = 1.0 / 32_768.0
        vDSP_vsmul(floatBuffer, 1, &scale, floatBuffer, 1, vDSP_Length(frames * 2))

        let m = timeline.mapping
        if m.isValid, m.hostTime(atFrame: Double(frame)) < arrival + 0.010 { stats.late += 1 }
        timeline.write(at: frame, floatBuffer, frameCount: frames)

        stats.packets += 1
        everReceivedAudio = true
        audioSinceFlush += 1
        if firstFrame == nil { firstFrame = frame }
        stats.lastAudioTime = arrival
        if !resent, m.isValid {
            let lead = m.hostTime(atFrame: Double(frame)) - arrival
            if lead > 0 && lead < 10 { leadEMA += 0.02 * (lead - leadEMA) }
        }
        if !resent {
            let transit = arrival - Double(frame) / RAOPPlayout.sampleRate
            if let last = lastTransit { stats.jitter += (abs(transit - last) - stats.jitter) / 16 }
            lastTransit = transit
        }
    }

    private func markMissing(first: UInt16, count: Int, nextFrame: Int64, now: Double) {
        let fpp = Int64(config.codec.framesPerPacket)
        for k in 0..<count {
            let seq = first &+ UInt16(truncatingIfNeeded: k)
            let frame = nextFrame - Int64(count - k) * fpp
            // Ask after a grace period covering ordinary reordering; with ≥ 0.5 s of buffering
            // there is time for several attempts.
            // Ask after a grace period covering ordinary reordering, shorter when the buffer is.
            let grace = min(0.040, max(0.010, 0.1 * leadEMA))
            missing.append(MissingPacket(seq: seq, frame: frame, detected: now, nextRequest: now + grace, attempts: 0))
        }
        if missing.count > 1024 {
            let excess = missing.count - 1024
            stats.lost += excess
            missing.removeFirst(excess)
        }
    }

    private func tick(_ now: Double) {
        if !missing.isEmpty { serviceResends(now) }
        if mappingDirty || now - lastMappingUpdate > 0.5 { updateMapping(now) }
        if now - lastStatsPublish > 0.25 { publishStats() }
    }

    private func serviceResends(_ now: Double) {
        let m = timeline.mapping
        let rtt = clock.minRTT.isFinite ? clock.minRTT : 0.01
        let margin = max(0.030, outputLeadLock.withLock { $0 } + 2 * rtt + 0.010)
        let retry = max(2 * rtt + 0.010, min(0.080, max(0.020, (leadEMA - margin) / 4)))
        var due: [UInt16] = []
        var i = 0
        while i < missing.count {
            let entry = missing[i]
            // A resend is useful until the output sink reads the frame (its lead) minus a round
            // trip; the retry spacing shrinks with the window so short buffers still get several
            // attempts. (A fixed 120 ms margin made 3 % loss unrecoverable below ~0.35 s.)
            let deadline = m.isValid ? m.hostTime(atFrame: Double(entry.frame)) - margin : entry.detected + 1.0
            if now > deadline {
                stats.lost += 1
                missing.remove(at: i)
                continue
            }
            if now >= entry.nextRequest {
                due.append(entry.seq)
                missing[i].attempts += 1
                missing[i].nextRequest = now + retry
                stats.resendRequested += 1
            }
            i += 1
        }
        guard !due.isEmpty else { return }
        // Coalesce consecutive sequence numbers into ranges (missing is in arrival order).
        var start = due[0], length: UInt16 = 1
        for s in due.dropFirst() {
            if s == start &+ length { length += 1 } else { sendResend(start, length); start = s; length = 1 }
        }
        sendResend(start, length)
    }

    private func sendResend(_ first: UInt16, _ count: UInt16) {
        // Apple's (non-RTCP) resend request: 0x80 0xD5, our seq, first missing seq, count.
        let req: [UInt8] = [0x80, 0xD5, UInt8(resendSeq >> 8), UInt8(resendSeq & 0xFF),
                            UInt8(first >> 8), UInt8(first & 0xFF), UInt8(count >> 8), UInt8(count & 0xFF)]
        resendSeq &+= 1
        sendRequest(req, to: clientControl, on: controlSocket)
    }

    private func updateMapping(_ now: Double) {
        lastMappingUpdate = now
        mappingDirty = false
        guard let model = clock.model, sync.isValid else { return }
        let frame = sync.frame(atSenderTime: model.senderTime(atHost: now))
        let fps = sync.rate * (1 + model.drift)
        let current = timeline.mapping
        var discontinuity = !current.isValid
        if !discontinuity {
            let error = current.hostTime(atFrame: frame) - now
            let playing = firstFrame.map { current.hostTime(atFrame: Double($0)) <= now } ?? false
            // Before the first frame is due nothing is audible, so re-lock freely; afterwards only
            // a real re-anchor is allowed to disturb the output sink's lock.
            if (!playing && abs(error) > 50e-6) || abs(error) > 0.020 { discontinuity = true }
        }
        timeline.setMapping(anchorFrame: frame, anchorHostTime: now, framesPerSecond: fps, discontinuity: discontinuity)
        if discontinuity { stats.mappingEpochs += 1 } else { stats.mappingRefinements += 1 }
        stats.mappingFPS = fps
    }

    private func publishStats() {
        lastStatsPublish = HostClock.now()
        if let m = clock.model {
            stats.clockDriftPPM = m.drift * 1e6
            stats.clockOffset = m.senderTime(atHost: lastStatsPublish) - lastStatsPublish
            stats.clockOffsetChange = m.offset - clock.firstOffset + m.drift * (lastStatsPublish - m.hostRef)
        }
        stats.clockSamples = clock.accepted
        stats.clockSteps = clock.steps
        stats.clockMinRTT = clock.minRTT.isFinite ? clock.minRTT : 0
        stats.clockResidual = clock.residualRMS.isFinite ? clock.residualRMS : 0
        stats.syncPoints = sync.pointCount
        stats.syncReanchors = sync.reanchors
        stats.syncRatePPM = (sync.rate / RAOPPlayout.sampleRate - 1) * 1e6
        stats.latencyFrames = lastLatency ?? 0
        stats.compressedALAC = decoder.compressedPackets
        stats.uncompressedALAC = decoder.uncompressedPackets
        let s = stats
        statsLock.withLock { $0 = s }
    }
}

// MARK: - Helpers

@inline(__always) func be32(_ p: UnsafePointer<UInt8>) -> UInt32 {
    UInt32(p[0]) << 24 | UInt32(p[1]) << 16 | UInt32(p[2]) << 8 | UInt32(p[3])
}

@inline(__always) func be64(_ p: UnsafePointer<UInt8>) -> UInt64 {
    UInt64(be32(p)) << 32 | UInt64(be32(p + 4))
}

@inline(__always) func put64(_ a: inout [UInt8], _ o: Int, _ v: UInt64) {
    for i in 0..<8 { a[o + i] = UInt8(truncatingIfNeeded: v >> (56 - 8 * UInt64(i))) }
}

/// Multi-producer / single-consumer event ring with preallocated payload slots.
final class EventQueue {
    enum Kind: UInt8 { case audio, resent, sync, timing, flush, stop }

    private struct Meta {
        var kind: Kind = .stop
        var count = 0
        var time = 0.0
        var u0: UInt64 = 0
        var u1: UInt64 = 0
        var d0 = 0.0
    }

    private let capacity: Int
    private let slotBytes: Int
    private let storage: UnsafeMutablePointer<UInt8>
    private let meta: UnsafeMutablePointer<Meta>
    private var head = 0   // next slot to write
    private var tail = 0   // next slot to read
    private let lock: UnsafeMutablePointer<os_unfair_lock_s>
    private let semaphore = DispatchSemaphore(value: 0)
    private(set) var overflows = 0

    init(capacity: Int, slotBytes: Int) {
        self.capacity = capacity
        self.slotBytes = slotBytes
        storage = .allocate(capacity: capacity * slotBytes)
        meta = .allocate(capacity: capacity)
        meta.initialize(repeating: Meta(), count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
    }

    deinit {
        storage.deallocate()
        meta.deinitialize(count: capacity)
        meta.deallocate()
        lock.deallocate()
    }

    func push(kind: Kind, bytes: UnsafeRawPointer? = nil, count: Int = 0, time: Double,
              u0: UInt64 = 0, u1: UInt64 = 0, d0: Double = 0) {
        let n = min(count, slotBytes)
        os_unfair_lock_lock(lock)
        if head - tail >= capacity {
            overflows += 1
            os_unfair_lock_unlock(lock)
            return
        }
        let slot = head % capacity
        if let bytes, n > 0 { memcpy(storage + slot * slotBytes, bytes, n) }
        meta[slot] = Meta(kind: kind, count: n, time: time, u0: u0, u1: u1, d0: d0)
        head += 1
        os_unfair_lock_unlock(lock)
        semaphore.signal()
    }

    func wait(timeout: Double) {
        _ = semaphore.wait(timeout: .now() + timeout)
    }

    /// Consumer only.
    func drain(_ body: (Kind, UnsafePointer<UInt8>, Int, Double, UInt64, UInt64, Double) -> Void) {
        os_unfair_lock_lock(lock)
        let end = head
        os_unfair_lock_unlock(lock)
        while tail < end {
            let slot = tail % capacity
            let m = meta[slot]
            body(m.kind, UnsafePointer(storage + slot * slotBytes), m.count, m.time, m.u0, m.u1, m.d0)
            os_unfair_lock_lock(lock)
            tail += 1
            os_unfair_lock_unlock(lock)
        }
    }
}
