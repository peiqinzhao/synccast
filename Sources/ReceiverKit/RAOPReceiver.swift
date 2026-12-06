import Darwin
import Foundation
import os
import SyncCastCore

public struct ReceiverConfiguration: Sendable {
    /// Advertised speaker name.
    public var name: String
    /// RTSP port; 0 = pick a free port.
    public var port: UInt16
    public var password: String?
    /// 12 hex digits; default derived stably from this host (see `DeviceIdentity`).
    public var deviceID: String?
    /// What happens when a second sender wants to play while a session is active.
    public var sessionPolicy: SessionPolicy = .refuseWhileBusy
    /// `am=` model string in the TXT record.
    public var model: String = "SyncCastSatellite"
    /// Advertise via Bonjour (tests can connect directly instead).
    public var advertise = true
    /// A streaming session that receives no audio and no RTSP traffic for this long is ended.
    public var deadSessionTimeout: Double = 60
    /// Test-only network/clock simulation.
    public var impairment: NetworkImpairment?

    public init(name: String, port: UInt16 = 0, password: String? = nil, deviceID: String? = nil) {
        self.name = name
        self.port = port
        self.password = password
        self.deviceID = deviceID
    }
}

/// Second-sender policy.
/// `.refuseWhileBusy` (default) is what an AirPort Express and shairport-sync (classic build,
/// `allow_session_interruption = "no"`) do: ANNOUNCE from another sender gets
/// `453 Not Enough Bandwidth` while a session holds the speaker. Exceptions, so a speaker is
/// never locked by a dead or abandoned sender: the active session is pre-empted if it comes from
/// the same address as the newcomer (a restarted sender), or if it is idle (flushed/paused, or
/// no audio for `idleSeconds`). `.preempt` = shairport-sync `allow_session_interruption = "yes"`
/// / AirPlay 2 behaviour: the newest sender always wins.
public enum SessionPolicy: Sendable, Equatable {
    case refuseWhileBusy
    case preempt
}

public struct ReceiverSession: Sendable, Equatable {
    /// Best available: X-Apple-Client-Name, then User-Agent, then the address.
    public let senderName: String
    public let senderAddress: String
}

public struct TrackInfo: Sendable, Equatable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var artwork: Data?
    public init(title: String? = nil, artist: String? = nil, album: String? = nil, artwork: Data? = nil) {
        self.title = title; self.artist = artist; self.album = album; self.artwork = artwork
    }
}

/// Classic AirPlay 1 (RAOP) receiver. See `RAOPPlayout` for the timing convention it implements.
public final class RAOPReceiver {
    public let configuration: ReceiverConfiguration
    let makeSink: () -> AudioSink

    /// Main queue; nil = idle.
    public var onSessionChange: ((ReceiverSession?) -> Void)?
    /// Main queue.
    public var onTrackInfoChange: ((TrackInfo) -> Void)?
    /// Main queue. Sender volume mapped to 0…1 (also applied to the sink's `volume`).
    public var onVolumeChange: ((Float) -> Void)?
    /// Main queue. Sender's progress "start/current/end" RTP timestamps (informational).
    public var onProgressChange: ((_ start: UInt32, _ current: UInt32, _ end: UInt32) -> Void)?
    /// Main queue. The sink made for a session threw from `start` (the session keeps running
    /// silently; the app may show the error, stop the receiver, or let the sender retry).
    public var onSinkStartFailure: ((_ error: Error, _ sink: AudioSink) -> Void)?
    /// Main queue. The service name mDNSResponder actually registered — after a name conflict it
    /// renames ("ABCDEF012345@Kitchen (2)"); called on every confirmed registration.
    public var onServiceNameChange: ((String) -> Void)?

    /// The registered service name (nil until mDNSResponder confirmed it, or without Bonjour).
    public var registeredServiceName: String? {
        lock.lock(); defer { lock.unlock() }
        return advertiser?.registeredName
    }

    /// The speaker name part of `registeredServiceName` (after '@'), i.e. what senders show.
    public var registeredName: String? {
        registeredServiceName.map { n in n.firstIndex(of: "@").map { String(n[n.index(after: $0)...]) } ?? n }
    }

    let deviceID: [UInt8]
    public var deviceIDString: String { DeviceIdentity.hex(deviceID) }
    public var serviceName: String { "\(deviceIDString)@\(configuration.name)" }
    /// The RTSP port actually bound (valid after `start()`).
    public private(set) var port: UInt16 = 0

    private let lock = NSLock()
    private var listener: RTSPListener?
    private var advertiser: BonjourAdvertiser?
    private var connections: [ObjectIdentifier: RTSPConnection] = [:]
    private var active: RTSPConnection?
    private var lastStatistics: StreamStatistics?
    private var watchdog: DispatchSourceTimer?
    private let watchdogQueue = DispatchQueue(label: "receiver.watchdog")

    /// `makeSink` is called (on an internal thread) for each session; the receiver starts that
    /// sink on a PlaybackContext (fresh AudioTimeline, presentationDelay 0) it owns, and stops it
    /// when the session ends.
    public init(configuration: ReceiverConfiguration, makeSink: @escaping () -> AudioSink) {
        self.configuration = configuration
        self.makeSink = makeSink
        deviceID = configuration.deviceID.flatMap(DeviceIdentity.parse) ?? DeviceIdentity.defaultDeviceID()
    }

    deinit { stop() }

    /// AirPlay volume (−144 = mute, otherwise −30…0 dB, linear in slider position) → 0…1.
    public static func volumeFraction(dB: Float) -> Float { RTSPConnection.volumeFraction(dB: dB) }

    /// Opens the RTSP socket and advertises via Bonjour. Restartable after `stop()`.
    public func start() throws {
        lock.lock(); defer { lock.unlock() }
        guard listener == nil else { return }
        let l = try RTSPListener(port: configuration.port)
        port = l.port
        l.start { [weak self] fd, peer, local in self?.accept(fd: fd, peer: peer, local: local) }
        listener = l
        if configuration.advertise {
            let adv = BonjourAdvertiser()
            adv.onRegistered = { [weak self] name in
                DispatchQueue.main.async { self?.onServiceNameChange?(name) }
            }
            adv.register(name: serviceName, port: l.port,
                         txt: RAOPAdvertisement.txt(passwordProtected: configuration.password != nil, model: configuration.model))
            advertiser = adv
        }
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkSessions() }
        timer.resume()
        watchdog = timer
        Log.info("receiver", "listening on port \(l.port) as \"\(serviceName)\"")
    }

    /// Ends any session, removes the advertisement and closes all sockets.
    public func stop() {
        lock.lock()
        let l = listener, adv = advertiser, conns = Array(connections.values), timer = watchdog
        listener = nil; advertiser = nil; watchdog = nil
        connections.removeAll()
        lock.unlock()
        guard l != nil else { return }
        timer?.cancel()
        adv?.stop()
        l?.stop()
        for c in conns { c.terminate() }
        for c in conns { c.waitUntilFinished(timeout: 3) }
        Log.info("receiver", "stopped")
    }

    /// One line: packets, lost, resent, clock offset, jitter (of the current or last session).
    public var statistics: String {
        guard let st = streamStatistics else { return "idle" }
        return st.summary
    }

    /// Full statistics of the current (or last) session, if any.
    public var streamStatistics: StreamStatistics? {
        lock.lock()
        let s = active, last = lastStatistics
        lock.unlock()
        return s?.streamStatistics ?? last
    }

    /// The timeline of the active session (diagnostics / tests).
    public var activeTimeline: AudioTimeline? {
        lock.lock(); defer { lock.unlock() }
        return active?.timeline
    }

    // MARK: - Internals used by connections

    private func accept(fd: Int32, peer: SocketAddress, local: SocketAddress) {
        let conn = RTSPConnection(fd: fd, peer: peer.unmapped(), local: local.unmapped(), receiver: self)
        lock.lock()
        guard listener != nil else { lock.unlock(); Darwin.close(fd); return }
        connections[ObjectIdentifier(conn)] = conn
        lock.unlock()
        conn.start()
    }

    func connectionFinished(_ conn: RTSPConnection) {
        lock.lock()
        connections[ObjectIdentifier(conn)] = nil
        lock.unlock()
    }

    enum Acquire { case granted, preempted, refused }

    /// Play lock (shairport-sync's principal_conn).
    func acquirePlayLock(_ conn: RTSPConnection) -> Acquire {
        lock.lock()
        guard let current = active, current !== conn else {
            active = conn
            lock.unlock()
            return .granted
        }
        let sameSender = current.peer.addressBytes == conn.peer.addressBytes
        let idle = current.isIdle(now: HostClock.now())
        guard configuration.sessionPolicy == .preempt || sameSender || idle else {
            lock.unlock()
            Log.info("receiver", "refusing \(conn.peer.ipString): busy with \(current.peer.ipString)")
            return .refused
        }
        active = conn
        lock.unlock()
        Log.info("receiver", "\(conn.peer.ipString) pre-empts \(current.peer.ipString) (\(sameSender ? "same sender" : idle ? "idle session" : "policy"))")
        current.endSession(reason: "pre-empted")
        current.terminate()
        return .preempted
    }

    func ownsPlayLock(_ conn: RTSPConnection) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return active === conn
    }

    func releasePlayLock(_ conn: RTSPConnection, statistics: StreamStatistics?) {
        lock.lock()
        if active === conn { active = nil }
        if let statistics { lastStatistics = statistics }
        lock.unlock()
    }

    func notifySession(_ s: ReceiverSession?) {
        DispatchQueue.main.async { [weak self] in self?.onSessionChange?(s) }
    }

    func notifyTrack(_ t: TrackInfo) {
        DispatchQueue.main.async { [weak self] in self?.onTrackInfoChange?(t) }
    }

    func notifyVolume(_ v: Float, sink: AudioSink?) {
        DispatchQueue.main.async { [weak self] in
            sink?.volume = v
            self?.onVolumeChange?(v)
        }
    }

    func notifySinkStartFailure(_ error: Error, sink: AudioSink) {
        DispatchQueue.main.async { [weak self] in self?.onSinkStartFailure?(error, sink) }
    }

    func notifyProgress(_ a: UInt32, _ b: UInt32, _ c: UInt32) {
        DispatchQueue.main.async { [weak self] in self?.onProgressChange?(a, b, c) }
    }

    /// True once mDNSResponder confirmed the advertisement (it keeps retrying otherwise).
    public var isAdvertised: Bool {
        lock.lock(); defer { lock.unlock() }
        return advertiser?.isRegistered ?? false
    }

    private func checkSessions() {
        lock.lock()
        let current = active
        let adv = advertiser
        lock.unlock()
        adv?.maintain()
        guard let current else { return }
        if current.isDead(now: HostClock.now(), timeout: configuration.deadSessionTimeout) {
            Log.warn("receiver", "session from \(current.peer.ipString) timed out")
            current.endSession(reason: "timeout")
            current.terminate()
        }
    }
}

// MARK: - TCP listener

final class RTSPListener {
    let fd: Int32
    let port: UInt16
    private var thread: Thread?
    private let runFlag = OSAllocatedUnfairLock(initialState: true)
    private let done = DispatchSemaphore(value: 0)

    init(port: UInt16) throws {
        let sock = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { throw SocketError.system("socket", errno) }
        var one: Int32 = 1, zero: Int32 = 0
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        a.sin6_port = port.bigEndian
        a.sin6_addr = in6addr_any
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        guard rc == 0, listen(sock, 16) == 0 else {
            let e = errno
            Darwin.close(sock)
            throw SocketError.system("bind/listen port \(port)", e)
        }
        var ss = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        fd = sock
        self.port = SocketAddress(storage: ss, length: len).port
    }

    func start(onAccept: @escaping (Int32, SocketAddress, SocketAddress) -> Void) {
        let t = Thread { [self] in
            while runFlag.withLock({ $0 }) {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, 200) > 0 else { continue }
                var ss = sockaddr_storage()
                var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let c = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) } }
                guard c >= 0 else { continue }
                var ls = sockaddr_storage()
                var llen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                _ = withUnsafeMutablePointer(to: &ls) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(c, $0, &llen) } }
                onAccept(c, SocketAddress(storage: ss, length: len), SocketAddress(storage: ls, length: llen))
            }
            Darwin.close(fd)
            done.signal()
        }
        t.name = "receiver.rtsp-listen"
        thread = t
        t.start()
    }

    func stop() {
        runFlag.withLock { $0 = false }
        _ = done.wait(timeout: .now() + 1)
    }
}
