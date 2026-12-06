import Darwin
import Foundation
import os
import SyncCastCore

/// Counters and timing figures of one stream (snapshot).
public struct AirPlayStreamStatistics: Sendable {
    public var packetsSent = 0
    public var packetsSimulatedLost = 0
    public var resendRequests = 0
    public var packetsResent = 0
    /// Requested packets no longer held (or unsendable): lost for good at the receiver.
    public var resendMisses = 0
    /// Repeat requests for a packet already resent `AirPlayTuning.maxResendsPerPacket` times.
    public var resendsSuppressed = 0
    /// Packets requested in total (a request can name several).
    public var resendPacketsRequested = 0
    /// Requested packets whose intended audible time had already passed (not sent: they could
    /// only arrive too late) — the receiver's buffer was too short for its network.
    public var resendsTooLate = 0
    public var timingRequests = 0
    public var syncPackets = 0
    /// Packets sent before their frames had been captured (partially or fully silent).
    public var lateFillPackets = 0
    /// FLUSH + re-anchor cycles after the start (discontinuities, delay/offset changes).
    public var reanchors = 0
    public var catchUpPackets = 0
    /// Packets whose send had to wait for capture (not counted in pacing jitter).
    public var dataGatedPackets = 0
    public var sendErrors = 0
    public var lastTimingRequestAt: Double = 0
    /// Send-time error of paced packets (actual − scheduled), seconds.
    public var pacingSamples = 0
    public var pacingMean: Double = 0
    public var pacingP99: Double = 0
    public var pacingMax: Double = 0
    /// Largest interval between consecutive audio packets outside re-anchors, seconds.
    public var maxPacketGap: Double = 0
    /// Current send-ahead (seconds) and the latency announced in sync packets (frames).
    public var sendAhead: Double = 0
    public var declaredLatencyFrames = 0
    /// Locked to the timeline mapping (false: streaming silence on a free-running clock).
    public var lockedToTimeline = false
    public var appliedDelay: Double = 0
    public var lastSync: (rtpLessLatency: UInt32, ntp: UInt64, rtpNow: UInt32)?

    public init() {}
}

/// One sent audio packet (diagnostics / probe evidence).
public struct AirPlayPacketRecord: Sendable {
    /// Timeline frame of the first sample (a virtual frame counter while streaming silence).
    public var frame: Int64
    public var rtp: UInt32
    public var sequence: UInt16
    /// Host time at which the first frame is meant to be audible.
    public var audibleAt: Double
    public var sentAt: Double
    public var fromTimeline: Bool
}

/// One timing request received from the receiver (diagnostics): its transmit timestamp (its
/// own clock, NTP format) and our kernel receive time (host seconds).
public struct AirPlayTimingRequestRecord: Sendable {
    public var receiverTransmitNTP: UInt64
    public var receivedAt: Double
}

/// One sent sync packet (diagnostics / probe evidence).
public struct AirPlaySyncRecord: Sendable {
    public var sentAt: Double
    /// G: the RTP frame the packet anchors (receivers following the model render it at `audibleAt − E`).
    public var anchorRTP: UInt32
    public var audibleAt: Double
    public var rtpLessLatency: UInt32
    public var ntp: UInt64
    public var rtpNow: UInt32
    public var first: Bool
}

/// Linear frame ↔ host-time relation (a copy of the timeline mapping, or a free-running one).
struct ClockMap {
    var anchorFrame: Double
    var anchorHostTime: Double
    var framesPerSecond: Double

    init(anchorFrame: Double, anchorHostTime: Double, framesPerSecond: Double) {
        self.anchorFrame = anchorFrame
        self.anchorHostTime = anchorHostTime
        self.framesPerSecond = framesPerSecond
    }

    init(_ m: AudioTimeline.Mapping) {
        self.init(anchorFrame: m.anchorFrame, anchorHostTime: m.anchorHostTime, framesPerSecond: m.framesPerSecond)
    }

    @inline(__always) func frame(atHostTime t: Double) -> Double { anchorFrame + (t - anchorHostTime) * framesPerSecond }
    @inline(__always) func hostTime(atFrame f: Double) -> Double { anchorHostTime + (f - anchorFrame) / framesPerSecond }
}

/// Retransmission history: the last `slots` packets exactly as sent.
final class PacketHistory: @unchecked Sendable {
    static let slots = 1024
    static let slotBytes = 2048
    private let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: slots * slotBytes)
    private let seqs = UnsafeMutablePointer<UInt16>.allocate(capacity: slots)
    private let lengths = UnsafeMutablePointer<Int>.allocate(capacity: slots)
    private let resends = UnsafeMutablePointer<Int>.allocate(capacity: slots)
    private let audible = UnsafeMutablePointer<Double>.allocate(capacity: slots)
    private let lock = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)

    init() {
        audible.initialize(repeating: 0, count: Self.slots)
        lengths.initialize(repeating: 0, count: Self.slots)
        resends.initialize(repeating: 0, count: Self.slots)
        seqs.initialize(repeating: 0, count: Self.slots)
        lock.initialize(to: os_unfair_lock_s())
    }

    deinit {
        storage.deallocate(); seqs.deallocate(); lengths.deallocate(); resends.deallocate(); audible.deallocate(); lock.deallocate()
    }

    /// `audibleAt`: host time the packet's first frame is meant to be heard.
    func store(seq: UInt16, bytes: UnsafePointer<UInt8>, count: Int, audibleAt: Double) {
        let i = Int(seq) % Self.slots
        let n = min(count, Self.slotBytes)
        os_unfair_lock_lock(lock)
        memcpy(storage + i * Self.slotBytes, bytes, n)
        lengths[i] = n
        seqs[i] = seq
        resends[i] = 0
        audible[i] = audibleAt
        os_unfair_lock_unlock(lock)
    }

    /// Copies packet `seq` for a retransmission. Returns its length, 0 if it is no longer held,
    /// -1 if it was already resent `maxResends` times, -2 if its frames were due before `deadline`.
    func copyForResend(seq: UInt16, into dst: UnsafeMutablePointer<UInt8>, capacity: Int, maxResends: Int,
                       deadline: Double = 0) -> Int {
        let i = Int(seq) % Self.slots
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        guard seqs[i] == seq, lengths[i] > 0, lengths[i] <= capacity else { return 0 }
        // The packet's last frame is due one packet length after its first.
        guard audible[i] + Double(RAOPFormat.framesPerPacket) / 44_100 > deadline else { return -2 }
        guard resends[i] < maxResends else { return -1 }
        resends[i] += 1
        memcpy(dst, storage + i * Self.slotBytes, lengths[i])
        return lengths[i]
    }

    func clear() {
        os_unfair_lock_lock(lock)
        for i in 0..<Self.slots { lengths[i] = 0 }
        os_unfair_lock_unlock(lock)
    }
}

/// The media engine shared by every AirPlay dialect: paces RTP audio packets out of the timeline,
/// sends sync packets per the timing model, answers NTP timing requests and resend requests.
///
/// Threads: one sender thread (time-constraint priority, preallocated buffers, no locks held
/// beyond tiny os_unfair_lock sections) and one UDP receive thread (control + timing ports).
final class RTPStreamer: @unchecked Sendable {
    let controlPort: UInt16
    let timingPort: UInt16
    let family: Int32

    private let controlFD: Int32
    private let timingFD: Int32
    private var audioFD: Int32 = -1
    private var receiverControl = SocketAddress(storage: sockaddr_storage())

    private let history = PacketHistory()
    private let statsLock = OSAllocatedUnfairLock(initialState: AirPlayStreamStatistics())
    private let control = OSAllocatedUnfairLock(initialState: ControlFlags())
    private let recordsLock = OSAllocatedUnfairLock(initialState: RecordRing())
    private let syncRecordsLock = OSAllocatedUnfairLock(initialState: [AirPlaySyncRecord]())
    private let timingRecordsLock = OSAllocatedUnfairLock(initialState: TimingRing())

    private struct TimingRing {
        static let capacity = 512
        var items: [AirPlayTimingRequestRecord] = {
            var a = [AirPlayTimingRequestRecord]()
            a.reserveCapacity(capacity)
            return a
        }()
        var next = 0
        mutating func append(_ r: AirPlayTimingRequestRecord) {
            if items.count < Self.capacity { items.append(r) } else { items[next] = r }
            next = (next + 1) % Self.capacity
        }
        var ordered: [AirPlayTimingRequestRecord] {
            items.count < Self.capacity ? items : Array(items[next...] + items[..<next])
        }
    }

    private struct ControlFlags {
        /// Both threads exit.
        var stop = false
        /// Sender exits (after a failure); the receive thread keeps serving until shutdown.
        var senderExit = false
        var closed = false
        var pendingLoss = 0
        var receiverRunning = false
        var senderRunning = false
    }

    private struct RecordRing {
        static let capacity = 8192
        var items: [AirPlayPacketRecord] = {
            var a = [AirPlayPacketRecord]()
            a.reserveCapacity(capacity)
            return a
        }()
        var next = 0
        mutating func append(_ r: AirPlayPacketRecord) {
            if items.count < Self.capacity { items.append(r) } else { items[next] = r }
            next = (next + 1) % Self.capacity
        }
    }

    /// Resend requests logged at debug level (the first few only).
    private var resendLogBudget = 20
    private let receiverDone = DispatchSemaphore(value: 0)
    private let senderDone = DispatchSemaphore(value: 0)

    // ---- configuration (set in beginStreaming, then read by the sender thread only) ----
    private var timeline: AudioTimeline!
    private var context: PlaybackContext!
    private var profile = AirPlayTimingProfile.classicDefault
    private var encoder: AudioPacketEncoder!
    private let fallbackEncoder = UncompressedALACEncoder()
    private var cipher: AudioPayloadCipher?
    private var ssrc: UInt32 = 0
    private var syncOffsetProvider: () -> Double = { 0 }
    private var flushHandler: (UInt16, UInt32) throws -> Void = { _, _ in }
    private var failureHandler: (String) -> Void = { _ in }

    // ---- sender-thread state ----
    private static let fpp = RAOPFormat.framesPerPacket
    private let floatBuf = UnsafeMutablePointer<Float>.allocate(capacity: RAOPFormat.framesPerPacket * 2)
    private let pcmBuf = UnsafeMutablePointer<Int16>.allocate(capacity: RAOPFormat.framesPerPacket * 2)
    private let packetBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
    private let syncBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
    private var quantizer = PCMQuantizer()

    private var lockReal = false
    private var lockEpoch: UInt64 = 0
    private var lockMapping = ClockMap(anchorFrame: 0, anchorHostTime: 0, framesPerSecond: 44_100)
    private var anchorDelay: Double = 0
    private var appliedDelay: Double = 0
    private var lastSeenDelay: Double = 0
    private var lastDelayChangeAt: Double = 0
    private var delayPendingSince: Double?
    private var rtpOffset: Int64 = 0
    private var nextFrame: Int64 = 0
    private var rtpSentEnd: Int64 = 0
    private var seq: UInt16 = 0
    private var markerPending = true
    private var firstSyncPending = true
    private var nextSyncAt: Double = 0
    private var lastReanchorAt: Double = -1e9
    private var anythingSentSinceFlush = false
    private var anchoredOnce = false
    private var consecutiveSendErrors = 0
    private var lastPacketSentAt: Double = 0
    private var waitingForData = false
    private var local = AirPlayStreamStatistics()
    // Pacing histogram: 10 µs buckets up to 20 ms.
    private static let pacingBuckets = 2000
    private let pacingHistogram = UnsafeMutablePointer<Int>.allocate(capacity: RTPStreamer.pacingBuckets + 1)
    private var pacingSum: Double = 0

    init(family: Int32) throws {
        self.family = family
        let c = try Net.udpSocket(family: family)
        let t: (fd: Int32, port: UInt16)
        do { t = try Net.udpSocket(family: family) } catch { Darwin.close(c.fd); throw error }
        controlFD = c.fd; controlPort = c.port
        timingFD = t.fd; timingPort = t.port
        // Kernel receive timestamps (mach ticks) for timing requests: a receive time read after
        // poll/recvfrom returns is late by the thread wake-up (tens of µs), and since the
        // receiver's offset estimate is (forward − backward)/2, half of that became a constant
        // playout error (measured end to end: receiver ≈ 20–40 µs early on loopback).
        var one: Int32 = 1
        setsockopt(timingFD, SOL_SOCKET, SO_TIMESTAMP_MONOTONIC, &one, socklen_t(MemoryLayout<Int32>.size))
        pacingHistogram.initialize(repeating: 0, count: Self.pacingBuckets + 1)
    }

    deinit {
        shutdown()
        floatBuf.deallocate(); pcmBuf.deallocate(); packetBuf.deallocate(); syncBuf.deallocate()
        pacingHistogram.deallocate()
        timingControl.deallocate()
    }

    var statistics: AirPlayStreamStatistics { statsLock.withLock { $0 } }

    func simulatePacketLoss(_ count: Int) {
        control.withLock { $0.pendingLoss += max(0, count) }
    }

    func packetRecords() -> [AirPlayPacketRecord] {
        recordsLock.withLock { ring in
            ring.items.count < RecordRing.capacity ? ring.items
                : Array(ring.items[ring.next...] + ring.items[..<ring.next])
        }
    }

    func syncRecords() -> [AirPlaySyncRecord] { syncRecordsLock.withLock { $0 } }

    func timingRecords() -> [AirPlayTimingRequestRecord] { timingRecordsLock.withLock { $0.ordered } }

    /// Intended audible host time of RTP frame `rtp`, from the most recent packet containing it.
    func intendedAudibleTime(rtp: UInt32) -> Double? {
        recordsLock.withLock { ring -> Double? in
            var best: AirPlayPacketRecord?
            for r in ring.items {
                let d = Int64(Int32(bitPattern: rtp &- r.rtp))
                if d >= 0 && d < Int64(Self.fpp) && (best == nil || r.sentAt > best!.sentAt) { best = r }
            }
            guard let best else { return nil }
            return best.audibleAt + Double(Int32(bitPattern: rtp &- best.rtp)) / 44_100
        }
    }

    // MARK: - UDP serving (timing + control), runs from before SETUP until shutdown

    func startServing() {
        let shouldStart = control.withLock { c -> Bool in
            if c.receiverRunning || c.closed { return false }
            c.receiverRunning = true
            return true
        }
        guard shouldStart else { return }
        let thread = Thread { [self] in receiveMain() }
        thread.name = "synccast.airplay.udp"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func waitForFirstTimingRequest(timeout: Double) -> Bool {
        let deadline = HostClock.now() + timeout
        while HostClock.now() < deadline {
            if statistics.timingRequests > 0 { return true }
            usleep(5_000)
        }
        return statistics.timingRequests > 0
    }

    private func receiveMain() {
        defer { receiverDone.signal() }
        let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048 + 8)
        defer { inBuf.deallocate(); outBuf.deallocate() }
        var fds = [pollfd(fd: controlFD, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: timingFD, events: Int16(POLLIN), revents: 0)]
        while !control.withLock({ $0.stop }) {
            let n = poll(&fds, 2, 100)
            if n <= 0 { continue }
            if fds[1].revents & Int16(POLLIN) != 0 { handleTimingRequest(inBuf, outBuf) }
            if fds[0].revents & Int16(POLLIN) != 0 { handleControlPacket(inBuf, outBuf) }
        }
    }

    /// Timing request (0xd2) → reply (0xd3) with origin = their transmit time and our receive /
    /// transmit times, all on the HostClock-derived NTP scale.
    private func handleTimingRequest(_ inBuf: UnsafeMutablePointer<UInt8>, _ outBuf: UnsafeMutablePointer<UInt8>) {
        var from = sockaddr_storage()
        var iov = iovec(iov_base: inBuf, iov_len: 2048)
        var msg = msghdr()
        let got: Int = withUnsafeMutablePointer(to: &from) { fromPtr in
            withUnsafeMutablePointer(to: &iov) { iovPtr in
                msg.msg_name = UnsafeMutableRawPointer(fromPtr)
                msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                msg.msg_iov = iovPtr
                msg.msg_iovlen = 1
                msg.msg_control = timingControl
                msg.msg_controllen = socklen_t(Self.timingControlBytes)
                return recvmsg(timingFD, &msg, 0)
            }
        }
        let fromLen = msg.msg_namelen
        let receivedAt = kernelTimestamp(msg) ?? HostClock.now()
        guard got >= 32, inBuf[1] & 0x7f == 0x52 else { return }
        outBuf[0] = 0x80; outBuf[1] = 0xd3; outBuf[2] = 0x00; outBuf[3] = 0x07
        outBuf[4] = 0; outBuf[5] = 0; outBuf[6] = 0; outBuf[7] = 0
        memcpy(outBuf + 8, inBuf + 24, 8)
        putBE64(NTPClock.ntp(hostSeconds: receivedAt), outBuf + 16)
        putBE64(NTPClock.now(), outBuf + 24)
        _ = withUnsafePointer(to: &from) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(timingFD, outBuf, 32, 0, $0, fromLen) }
        }
        statsLock.withLock { $0.timingRequests += 1; $0.lastTimingRequestAt = receivedAt }
        let theirTransmit = getBE64(inBuf + 24)
        timingRecordsLock.withLock { $0.append(AirPlayTimingRequestRecord(receiverTransmitNTP: theirTransmit, receivedAt: receivedAt)) }
    }

    private static let timingControlBytes = 256
    private let timingControl = UnsafeMutableRawPointer.allocate(byteCount: RTPStreamer.timingControlBytes, alignment: 8)

    /// SCM_TIMESTAMP_MONOTONIC of a received datagram, in host seconds (CMSG_* macros are not
    /// imported into Swift, so the control messages are walked by hand).
    private func kernelTimestamp(_ msg: msghdr) -> Double? {
        let hdrSize = MemoryLayout<cmsghdr>.size
        var offset = 0
        let total = Int(msg.msg_controllen)
        while offset + hdrSize <= total {
            let hdr = timingControl.load(fromByteOffset: offset, as: cmsghdr.self)
            let len = Int(hdr.cmsg_len)
            if len < hdrSize { break }
            if hdr.cmsg_level == SOL_SOCKET, hdr.cmsg_type == SCM_TIMESTAMP_MONOTONIC, len >= hdrSize + 8 {
                let ticks = timingControl.loadUnaligned(fromByteOffset: offset + ((hdrSize + 3) & ~3), as: UInt64.self)
                return ticks > 0 ? HostClock.seconds(ticks) : nil
            }
            offset += (len + 3) & ~3
        }
        return nil
    }

    /// Resend request (0xd5: first missing seq, count) → each packet re-sent as 0xd6 + original.
    private func handleControlPacket(_ inBuf: UnsafeMutablePointer<UInt8>, _ outBuf: UnsafeMutablePointer<UInt8>) {
        var from = sockaddr_storage()
        var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let got = withUnsafeMutablePointer(to: &from) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(controlFD, inBuf, 2048, 0, $0, &fromLen) }
        }
        guard got >= 8, inBuf[1] & 0x7f == 0x55 else { return }
        let first = getBE16(inBuf + 4)
        let count = min(Int(getBE16(inBuf + 6)), 256)
        if resendLogBudget > 0 {
            resendLogBudget -= 1
            let hex = (0..<min(got, 16)).map { String(format: "%02x", inBuf[$0]) }.joined()
            Log.debug("airplay", "resend request \(hex): first \(first) count \(count), next seq \(seq)")
        }
        var resent = 0, missed = 0, suppressed = 0, tooLate = 0
        // A resend sent now arrives after about half a round trip; frames due before that are
        // already played (or skipped) at a receiver following the timeline.
        let deadline = HostClock.now() + AirPlayTuning.resendTransitAllowance
        for i in 0..<count {
            let s = first &+ UInt16(i)
            let n = history.copyForResend(seq: s, into: outBuf + 4, capacity: 2048,
                                          maxResends: AirPlayTuning.maxResendsPerPacket, deadline: deadline)
            if n == -2 { tooLate += 1; continue }
            if n < 0 { suppressed += 1; continue }
            guard n > 0 else { missed += 1; continue }
            outBuf[0] = 0x80; outBuf[1] = 0xd6
            putBE16(s, outBuf + 2)
            let rc = withUnsafePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(controlFD, outBuf, 4 + n, 0, $0, fromLen) }
            }
            if rc > 0 { resent += 1 } else { missed += 1 }
        }
        let resentCount = resent, missedCount = missed, suppressedCount = suppressed, lateCount = tooLate
        statsLock.withLock {
            $0.resendRequests += 1; $0.packetsResent += resentCount; $0.resendMisses += missedCount
            $0.resendsSuppressed += suppressedCount; $0.resendsTooLate += lateCount; $0.resendPacketsRequested += count
        }
    }

    // MARK: - Streaming

    func beginStreaming(_ n: NegotiatedStream, context: PlaybackContext, profile: AirPlayTimingProfile,
                        syncOffset: @escaping () -> Double,
                        flush: @escaping (UInt16, UInt32) throws -> Void,
                        failure: @escaping (String) -> Void) throws {
        var audioAddr = n.receiverAddress
        audioAddr.port = n.audioPort
        var ctl = n.receiverAddress
        ctl.port = n.controlPort
        receiverControl = ctl

        let fd = socket(audioAddr.family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw AirPlayError.socketError("audio socket: \(errnoString())") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var bufSize: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        // Connected, so ICMP "port unreachable" from a vanished receiver surfaces as send errors.
        guard audioAddr.withSockAddr({ Darwin.connect(fd, $0, $1) }) == 0 else {
            let e = errno
            Darwin.close(fd)
            throw AirPlayError.socketError("audio connect: \(errnoString(e))")
        }
        audioFD = fd

        timeline = context.timeline
        self.context = context
        self.profile = profile
        encoder = n.encoder
        cipher = n.cipher
        ssrc = n.ssrc
        seq = n.firstSequence
        rtpSentEnd = Int64(n.firstRTPTime)
        syncOffsetProvider = syncOffset
        flushHandler = flush
        failureHandler = failure

        let shouldStart = control.withLock { c -> Bool in
            if c.senderRunning || c.closed { return false }
            c.senderRunning = true
            return true
        }
        guard shouldStart else { return }
        let thread = Thread { [self] in senderMain() }
        thread.name = "synccast.airplay.sender"
        thread.qualityOfService = .userInteractive
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// Stops both threads and closes every socket. Idempotent; blocks until threads exit.
    func shutdown() {
        let (wasReceiving, wasSending, alreadyClosed) = control.withLock { c -> (Bool, Bool, Bool) in
            let r = (c.receiverRunning, c.senderRunning, c.closed)
            c.stop = true
            c.closed = true
            return r
        }
        if alreadyClosed { return }
        if wasSending { senderDone.wait() }
        if wasReceiving { receiverDone.wait() }
        if audioFD >= 0 { Darwin.close(audioFD); audioFD = -1 }
        Darwin.close(controlFD)
        Darwin.close(timingFD)
    }

    /// Next sequence number / RTP time (valid after `shutdown`, for a final FLUSH).
    var resumePoint: (sequence: UInt16, rtpTime: UInt32) {
        (seq, UInt32(truncatingIfNeeded: rtpSentEnd))
    }

    private var stopRequested: Bool { control.withLock { $0.stop || $0.senderExit } }

    private func senderMain() {
        defer { senderDone.signal() }
        promoteToTimeConstraintPriority()
        guard anchor(reason: .start, flushFirst: false) else { return }
        while !stopRequested {
            let now = HostClock.now()
            let snap = timeline.snapshot()
            let delay = context.presentationDelay + syncOffsetProvider()
            if lockReal, snap.mapping.isValid, snap.mapping.epoch == lockEpoch { lockMapping = ClockMap(snap.mapping) }

            if let reason = reanchorReason(now: now, mapping: snap.mapping, delay: delay) {
                guard anchor(reason: reason, flushFirst: anythingSentSinceFlush) else { return }
                continue
            }

            // Sync before audio: after RECORD / FLUSH the receiver gets its anchor first.
            if now >= nextSyncAt {
                sendSync(now: now)
                nextSyncAt = max(nextSyncAt + AirPlayTuning.syncInterval, now + 0.2)
                publishStatistics()
            }

            var wake = now + 0.010
            while !stopRequested {
                let audibleAt = audibleTime(ofFrame: nextFrame)
                let sendAt = audibleAt - currentSendAhead
                let t = HostClock.now()
                if t < sendAt { wake = min(wake, sendAt); break }
                var lateFill = false
                if lockReal {
                    let s = timeline.snapshot()
                    let available = s.mapping.isValid && s.mapping.epoch == lockEpoch
                        && s.head >= nextFrame + Int64(Self.fpp)
                    if !available {
                        if t < audibleAt - min(AirPlayTuning.lateFillLead, currentSendAhead * 0.5) {
                            waitingForData = true
                            wake = min(wake, t + 0.002)
                            break
                        }
                        lateFill = true
                    }
                }
                let behind = t - sendAt
                sendAudioPacket(scheduledAt: sendAt, now: t, audibleAt: audibleAt, lateFill: lateFill)
                if behind > 0.004 && !waitingForDataWasSet {
                    wake = t + AirPlayTuning.catchUpInterval
                    break
                }
            }

            wake = min(wake, nextSyncAt)
            if wake > HostClock.now() { mach_wait_until(HostClock.ticks(wake)) }
        }
        publishStatistics()
    }

    /// Set by `sendAudioPacket` for the packet just sent: whether it had been waiting for capture.
    private var waitingForDataWasSet = false

    private var currentSendAhead: Double {
        min(profile.maxSendAhead, max(AirPlayTuning.minSendAhead, appliedDelay - AirPlayTuning.sendSlack))
    }

    private var declaredLatencyFrames: Int {
        let frames = Int((currentSendAhead * 44_100 / Double(Self.fpp)).rounded()) * Self.fpp
        return max(profile.renderOffsetFrames + Self.fpp, frames)
    }

    @inline(__always)
    private func audibleTime(ofFrame f: Int64) -> Double {
        lockMapping.hostTime(atFrame: Double(f)) + appliedDelay
    }

    private enum ReanchorReason: CustomStringConvertible {
        case start, timelineStarted, discontinuity(epoch: UInt64), delay(from: Double, to: Double)
        var description: String {
            switch self {
            case .start: return "start"
            case .timelineStarted: return "timeline started"
            case .discontinuity(let e): return "timeline discontinuity (epoch \(e))"
            case .delay(let a, let b): return String(format: "delay %.1f → %.1f ms", a * 1000, b * 1000)
            }
        }
    }

    /// Decides whether the stream must FLUSH and re-anchor (allocation-free).
    private func reanchorReason(now: Double, mapping: AudioTimeline.Mapping, delay: Double) -> ReanchorReason? {
        var reason: ReanchorReason?
        if lockReal {
            if mapping.isValid && mapping.epoch != lockEpoch { reason = .discontinuity(epoch: mapping.epoch) }
        } else if mapping.isValid {
            reason = .timelineStarted
        }
        // Delay / offset: small moves follow silently (the receiver slews), large ones re-anchor
        // once the value has settled.
        if abs(delay - anchorDelay) < AirPlayTuning.reanchorThreshold {
            appliedDelay = delay
            delayPendingSince = nil
        } else {
            // A speaker joining or leaving moves the engine's delay in one big step: re-anchor at
            // once, so this receiver stops on the old schedule together with the local outputs
            // (which re-lock immediately). Small steps — a trim slider being dragged — wait until
            // the value has settled.
            let jump = abs(delay - lastSeenDelay) >= AirPlayTuning.immediateReanchorStep
            if delay != lastSeenDelay { lastSeenDelay = delay; lastDelayChangeAt = now }
            if delayPendingSince == nil { delayPendingSince = now }
            if reason == nil && (jump || now - lastDelayChangeAt >= AirPlayTuning.reanchorSettle
                                 || now - delayPendingSince! >= 1.0) {
                reason = .delay(from: anchorDelay, to: delay)
            }
        }
        if reason != nil && now - lastReanchorAt < AirPlayTuning.minReanchorInterval { return nil }
        return reason
    }

    /// (Re)establishes the RTP ↔ timeline ↔ host-time relation. After the first anchor the
    /// receiver is flushed up to the next RTP time, so nothing scheduled under the old relation
    /// can play; RTP time continues contiguously, sequence numbers never repeat.
    private func anchor(reason: ReanchorReason, flushFirst: Bool) -> Bool {
        if flushFirst {
            do {
                try flushHandler(seq, UInt32(truncatingIfNeeded: rtpSentEnd))
            } catch {
                fail("FLUSH failed: \(error)")
                return false
            }
            anythingSentSinceFlush = false
        }
        let t = HostClock.now()
        let snap = timeline.snapshot()
        let delay = context.presentationDelay + syncOffsetProvider()
        let previous = (real: lockReal, epoch: lockEpoch, mapping: lockMapping, delay: appliedDelay, once: anchoredOnce)
        anchorDelay = delay; appliedDelay = delay; lastSeenDelay = delay; delayPendingSince = nil
        // Stream start: the receiver gets `restartLead` to get going. Re-anchor (FLUSH): resume
        // quickly — with the full lead a delay decrease meant that much silence plus as much
        // extra programme skipped (the frames due meanwhile were flushed and are not resent).
        let isRestart: Bool
        switch reason { case .start, .timelineStarted: isRestart = true; default: isRestart = false }
        let lead = min(isRestart ? profile.restartLead : AirPlayTuning.reanchorLead, currentSendAhead)
        if snap.mapping.isValid {
            lockReal = true
            lockEpoch = snap.mapping.epoch
            lockMapping = ClockMap(snap.mapping)
            var f0 = Int64(snap.mapping.frame(atHostTime: t + lead - delay).rounded(.up))
            // Monotonic playback, as LocalOutputSink does: within one timeline epoch never send
            // again what the receiver has already played. When the delay grows, restart at the
            // first frame not yet heard under the previous anchor (the FLUSH just stopped the
            // receiver; 50 ms covers its reaction and output buffer) — every speaker then goes
            // silent for the increase and continues with the same programme, none repeats it.
            if previous.once, previous.real, snap.mapping.epoch == previous.epoch {
                let heard = Int64(previous.mapping.frame(atHostTime: t + 0.050 - previous.delay).rounded(.up))
                if heard > f0 { f0 = heard }
            }
            let oldest = snap.head - Int64(timeline.capacityFrames) + 8192
            if f0 < oldest { f0 = oldest }
            nextFrame = f0
        } else {
            lockReal = false
            lockMapping = ClockMap(anchorFrame: Double(nextFrame), anchorHostTime: t + lead - delay,
                                   framesPerSecond: 44_100)
        }
        rtpOffset = rtpSentEnd - nextFrame
        markerPending = true
        firstSyncPending = true
        nextSyncAt = t
        lastReanchorAt = t
        lastPacketSentAt = 0
        if anchoredOnce { local.reanchors += 1 }
        anchoredOnce = true
        local.lockedToTimeline = lockReal
        local.appliedDelay = appliedDelay
        publishStatistics()
        Log.info("airplay", String(format: "anchor (%@): %@, delay %.1f ms, send-ahead %.0f ms, first rtp %u",
                                   reason.description, lockReal ? "timeline" : "silence", delay * 1000,
                                   currentSendAhead * 1000, UInt32(truncatingIfNeeded: rtpSentEnd)))
        return true
    }

    private func sendAudioPacket(scheduledAt: Double, now: Double, audibleAt: Double, lateFill: Bool) {
        let frames = Self.fpp
        let f = nextFrame
        let rtp64 = f + rtpOffset
        let rtp = UInt32(truncatingIfNeeded: rtp64)
        var fromTimeline = false
        if lockReal {
            fromTimeline = timeline.read(from: f, into: floatBuf, frameCount: frames) > 0
        } else {
            memset(floatBuf, 0, frames * 2 * MemoryLayout<Float>.size)
        }
        quantizer.quantize(floatBuf, into: pcmBuf, count: frames * 2)

        let p = packetBuf
        p[0] = 0x80
        p[1] = markerPending ? 0xE0 : 0x60
        putBE16(seq, p + 2)
        putBE32(rtp, p + 4)
        putBE32(ssrc, p + 8)
        let capacity = 4096 - 12 - (cipher?.overhead ?? 0)
        var n = encoder.encode(pcmBuf, frames: frames, into: p + 12, capacity: capacity)
        if n < 0 { n = fallbackEncoder.encode(pcmBuf, frames: frames, into: p + 12, capacity: capacity) }
        if let cipher { n = cipher.encrypt(payload: p + 12, count: n, header: p) }
        let total = 12 + n
        history.store(seq: seq, bytes: p, count: total, audibleAt: audibleAt)

        let drop = control.withLock { c -> Bool in
            if c.pendingLoss > 0 { c.pendingLoss -= 1; return true }
            return false
        }
        if drop {
            local.packetsSimulatedLost += 1
        } else {
            let rc = Darwin.send(audioFD, p, total, 0)
            if rc < 0 {
                local.sendErrors += 1
                consecutiveSendErrors += 1
                if consecutiveSendErrors == 125 { fail("audio send failed: \(errnoString())") }
            } else {
                consecutiveSendErrors = 0
            }
        }

        // Pacing bookkeeping.
        let lateness = now - scheduledAt
        waitingForDataWasSet = waitingForData
        if waitingForData {
            local.dataGatedPackets += 1
        } else if lateness > 0.004 {
            local.catchUpPackets += 1
        } else {
            let bucket = min(Self.pacingBuckets, max(0, Int(lateness / 10e-6)))
            pacingHistogram[bucket] += 1
            pacingSum += lateness
            local.pacingSamples += 1
            if lateness > local.pacingMax { local.pacingMax = lateness }
        }
        waitingForData = false
        if lateFill { local.lateFillPackets += 1 }
        if lastPacketSentAt > 0 { local.maxPacketGap = max(local.maxPacketGap, now - lastPacketSentAt) }
        lastPacketSentAt = now
        local.packetsSent += 1

        let record = AirPlayPacketRecord(frame: f, rtp: rtp, sequence: seq, audibleAt: audibleAt,
                                         sentAt: now, fromTimeline: fromTimeline)
        recordsLock.withLock { $0.append(record) }
        seq &+= 1
        nextFrame += Int64(frames)
        rtpSentEnd = rtp64 + Int64(frames)
        markerPending = false
        anythingSentSinceFlush = true
        if local.packetsSent % 32 == 0 { publishStatistics() }
    }

    /// Sync packet: pick the frame G audible about now (+E), then T = A(G) − E, rtlt = G + K,
    /// rt = G + declared latency (see TimingModel.swift).
    private func sendSync(now: Double) {
        let e = profile.outputLatency
        let g = Int64(lockMapping.frame(atHostTime: now + e - appliedDelay).rounded(.down))
        let audibleAt = audibleTime(ofFrame: g)
        let fields = TimingModel.syncFields(anchorRTP: g + rtpOffset, audibleAt: audibleAt,
                                            latencyFrames: declaredLatencyFrames, profile: profile)
        let b = syncBuf
        b[0] = firstSyncPending ? 0x90 : 0x80
        b[1] = 0xd4
        b[2] = 0x00; b[3] = 0x07
        putBE32(fields.rtpLessLatency, b + 4)
        putBE64(fields.ntp, b + 8)
        putBE32(fields.rtpNow, b + 16)
        _ = receiverControl.withSockAddr { sendto(controlFD, b, 20, 0, $0, $1) }
        let record = AirPlaySyncRecord(sentAt: now, anchorRTP: UInt32(truncatingIfNeeded: g + rtpOffset),
                                       audibleAt: audibleAt, rtpLessLatency: fields.rtpLessLatency, ntp: fields.ntp,
                                       rtpNow: fields.rtpNow, first: firstSyncPending)
        syncRecordsLock.withLock { list in
            if list.count >= 512 { list.removeFirst(256) }
            list.append(record)
        }
        firstSyncPending = false
        local.syncPackets += 1
        local.lastSync = (fields.rtpLessLatency, fields.ntp, fields.rtpNow)
        local.declaredLatencyFrames = declaredLatencyFrames
        local.sendAhead = currentSendAhead
        local.appliedDelay = appliedDelay
    }

    private func publishStatistics() {
        if local.pacingSamples > 0 {
            local.pacingMean = pacingSum / Double(local.pacingSamples)
            let target = Int((Double(local.pacingSamples) * 0.99).rounded(.up))
            var acc = 0
            for i in 0...Self.pacingBuckets {
                acc += pacingHistogram[i]
                if acc >= target { local.pacingP99 = Double(i + 1) * 10e-6; break }
            }
        }
        let snapshot = local
        statsLock.withLock { s in
            // Counters owned by the receive thread are kept.
            var merged = snapshot
            merged.timingRequests = s.timingRequests
            merged.lastTimingRequestAt = s.lastTimingRequestAt
            merged.resendRequests = s.resendRequests
            merged.packetsResent = s.packetsResent
            merged.resendMisses = s.resendMisses
            merged.resendsSuppressed = s.resendsSuppressed
            merged.resendsTooLate = s.resendsTooLate
            merged.resendPacketsRequested = s.resendPacketsRequested
            s = merged
        }
    }

    private func fail(_ reason: String) {
        Log.error("airplay", "stream failure: \(reason)")
        control.withLock { $0.senderExit = true }
        let handler = failureHandler
        DispatchQueue.global().async { handler(reason) }
    }

    private func promoteToTimeConstraintPriority() {
        let period = HostClock.ticks(Double(Self.fpp) / 44_100)
        var policy = thread_time_constraint_policy_data_t(
            period: UInt32(truncatingIfNeeded: period),
            computation: UInt32(truncatingIfNeeded: HostClock.ticks(0.0015)),
            constraint: UInt32(truncatingIfNeeded: HostClock.ticks(0.004)),
            preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size
                                           / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &policy) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()),
                                  thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
        if rc != KERN_SUCCESS { Log.warn("airplay", "time-constraint policy not granted (\(rc))") }
    }
}
