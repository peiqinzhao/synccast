import Foundation
import Network
import SyncCastCore

/// Implemented by the sender app. Called on the main actor only.
@MainActor
public protocol ControlServerDelegate: AnyObject {
    /// The state remotes should see right now. `senderID` and `revision` are filled in by the
    /// server; an empty `senderName` is replaced by the advertised name.
    func controlServerCurrentState(_ server: ControlServer) -> RemoteState
    /// Apply a remote's command. Superseded commands for the same control may have been dropped
    /// (see `RemoteCommand.coalescingKey`). The server re-reads the state afterwards, so calling
    /// `stateDidChange()` here is optional.
    func controlServer(_ server: ControlServer, perform command: RemoteCommand)
}

public enum ControlServerError: Error, LocalizedError, Equatable {
    case listenerFailed(String)
    case startTimedOut
    /// Something else already listens on the requested port (another program, or another copy of
    /// SyncCast).
    case portInUse(UInt16)

    public var errorDescription: String? {
        switch self {
        case .listenerFailed(let why): return "Remote control could not start: \(why)"
        case .startTimedOut: return "Remote control did not start in time."
        case .portInUse(let port): return "Port \(port) is already in use by another program (perhaps another copy of SyncCast)."
        }
    }
}

/// The sender side of remote control: an HTTP/1.1 + Server-Sent-Events server with Bonjour
/// advertisement, token-based access control and the built-in web remote.
///
/// Threading: every public member may be used from any thread (the host normally uses the main
/// thread). Networking runs on a private serial queue; the delegate is called on the main actor;
/// `on…` callbacks are delivered on the main queue.
public final class ControlServer: @unchecked Sendable {
    public let configuration: ControlServerConfiguration
    var limits: ControlServerLimits { configuration.limits }

    let queue = DispatchQueue(label: "synccast.control.server", qos: .userInitiated)

    private let delegateLock = NSLock()
    private weak var _delegate: ControlServerDelegate?
    public weak var delegate: ControlServerDelegate? {
        get { delegateLock.lock(); defer { delegateLock.unlock() }; return _delegate }
        set { delegateLock.lock(); _delegate = newValue; delegateLock.unlock() }
    }

    /// Pairing code or web-remote URL changed (pairing, rotation, revocation, restart). Main queue.
    public var onPairingChange: (() -> Void)?
    /// Connected or paired remotes changed. Main queue.
    public var onRemotesChange: (() -> Void)?
    /// The listener failed after a successful start (the server is stopped). Main queue.
    public var onFailure: ((Error) -> Void)?

    // ---- Queue-confined state -------------------------------------------------------------
    var listener: NWListener?
    var running = false
    var boundPort: UInt16?
    var registeredName: String?
    var connections: [Int: ServerConnection] = [:]
    var nextConnectionID = 1
    var stats = ControlServerStatistics()
    let credentials: CredentialStore
    var gate: PairingGate
    var pairingOpen = true
    var sweepTimer: DispatchSourceTimer?
    var levelTimer: DispatchSourceTimer?

    // State pipeline.
    var revision: UInt64 = 0
    var lastStateNormalized: RemoteState?
    var lastState: RemoteState?
    var lastStateJSON: Data?
    var refreshPending = false
    var refreshDirty = false
    var lastRefreshAt: Double = -1_000
    var freshStateWaiters: [(Data?) -> Void] = []

    // Command pipeline.
    var pendingCommands: [RemoteCommand] = []
    var drainScheduled = false
    var lastDrainAt: Double = -1_000

    /// Semaphores signalled when a listener reports `.cancelled` (its socket is closed), keyed by
    /// listener; `stop()` waits on one so the port is free when it returns.
    private let cancelWaiters = LockedBox<[ObjectIdentifier: DispatchSemaphore]>([:])

    // Levels (written from any thread).
    let levelBox = LockedBox<(levels: RemoteLevels, serial: UInt64)>((RemoteLevels(left: 0, right: 0), 0))
    /// `configuration.publishesLevels` (immutable).
    let levelsSupported: Bool
    var lastSentLevelSerial: UInt64 = 0

    public init(configuration: ControlServerConfiguration) {
        self.configuration = configuration
        credentials = CredentialStore(storage: configuration.storage, maxTokens: configuration.limits.maxPairedRemotes)
        gate = PairingGate(limits: configuration.limits)
        levelsSupported = configuration.publishesLevels
    }

    deinit {
        listener?.cancel()
        for c in connections.values { c.nw.cancel() }
        sweepTimer?.cancel()
        levelTimer?.cancel()
    }

    // MARK: - Public read-only state

    public var isRunning: Bool { queue.sync { running } }
    /// The bound TCP port while running.
    public var port: UInt16? { queue.sync { boundPort } }
    /// Stable identity of this sender (persisted through the storage hook).
    public var senderID: String { queue.sync { credentials.serverID } }
    /// The Bonjour name actually registered (may differ from the configured one after a conflict).
    public var advertisedName: String { queue.sync { registeredName ?? configuration.name } }

    /// The 6-digit code to show in the sender UI. Single-use: it changes after each pairing.
    public var pairingCode: String { queue.sync { gate.code } }

    /// When `false`, pairing is refused (existing remotes keep working). Hosts may open pairing
    /// only while the code is on screen, which shrinks the brute-force window to that time.
    public var isPairingEnabled: Bool {
        get { queue.sync { pairingOpen } }
        set { queue.async { self.pairingOpen = newValue } }
    }

    /// Web-remote URL for a QR code: `http://<host>.local:<port>/#t=<ticket>`. The page exchanges
    /// the single-use ticket (kept in the fragment, which browsers never send to servers) for a
    /// token of its own. `nil` while stopped.
    public var webRemoteURL: URL? { queue.sync { makeURLs(withTicket: true).first } }
    /// The plain page URL (no credential) for bookmarking / typing.
    public var webRemoteBaseURL: URL? { queue.sync { makeURLs(withTicket: false).first } }
    /// Same as `webRemoteURL` but with each IPv4 address instead of the `.local` name, for
    /// devices that cannot resolve Bonjour names. Note: browsers keep the pairing per origin.
    public var webRemoteAddressURLs: [URL] { queue.sync { Array(makeURLs(withTicket: true).dropFirst()) } }

    /// Open remote UIs (event streams).
    public var connectedRemotes: [ConnectedRemote] { queue.sync { connectedRemotesLocked() } }
    public var connectedRemoteCount: Int { queue.sync { connections.values.filter { $0.phase == .streaming }.count } }
    public var pairedRemotes: [PairedRemote] { queue.sync { credentials.pairedRemotes } }
    public var statistics: ControlServerStatistics {
        queue.sync { var s = stats; s.connectionsOpen = connections.count; return s }
    }
    /// `true` while at least one remote wants level-meter data (hosts may skip computing it otherwise).
    public var hasLevelSubscribers: Bool { queue.sync { connections.values.contains { $0.phase == .streaming && $0.wantsLevels } } }

    // MARK: - Lifecycle

    /// Starts listening (and advertising). Blocks until the listener is ready (normally a few ms).
    public func start() throws {
        if isRunning { return }
        do {
            try startListener(port: configuration.port)
        } catch {
            guard configuration.port != 0, configuration.allowPortFallback else { throw error }
            Log.warn("control", "port \(configuration.port) unavailable (\(error.localizedDescription)); using an automatic port")
            try startListener(port: 0)
        }
    }

    private func startListener(port: UInt16) throws {
        let params = NWParameters.tcp
        // The port is exclusive: a second listener (another SyncCast, the probe's demo server)
        // must fail rather than share it. Restarting on the same port right after a stop still
        // works without reuse (verified with server-closed connections in TIME_WAIT).
        params.allowLocalEndpointReuse = false
        params.includePeerToPeer = false
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 30
            tcp.keepaliveInterval = 10
            tcp.keepaliveCount = 3
        }
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let l: NWListener
        do { l = try NWListener(using: params, on: nwPort) } catch {
            throw ControlServerError.listenerFailed(error.localizedDescription)
        }
        if configuration.advertise {
            let txt = NWTXTRecord([
                ControlProtocol.TXT.protocolVersion: String(ControlProtocol.version),
                ControlProtocol.TXT.senderID: credentials.serverID,
                ControlProtocol.TXT.model: "SyncCast",
            ])
            l.service = NWListener.Service(name: configuration.name, type: ControlProtocol.serviceType, domain: nil, txtRecord: txt)
        }

        let ready = DispatchSemaphore(value: 0)
        let outcome = LockedBox<Result<UInt16, Error>?>(nil)
        let key = ObjectIdentifier(l)
        l.stateUpdateHandler = { [weak self, weak l] state in
            if case .cancelled = state {
                self?.cancelWaiters.mutate { $0.removeValue(forKey: key) }?.signal()
                return
            }
            guard let self, let l else { return }
            switch state {
            case .ready:
                if outcome.value == nil {
                    outcome.value = .success(l.port?.rawValue ?? 0)
                    ready.signal()
                }
            case .failed(let error):
                if outcome.value == nil {
                    if case .posix(let code) = error, code == .EADDRINUSE, port != 0 {
                        outcome.value = .failure(ControlServerError.portInUse(port))
                    } else {
                        outcome.value = .failure(ControlServerError.listenerFailed(error.localizedDescription))
                    }
                    ready.signal()
                } else if self.listener === l {
                    Log.error("control", "listener failed: \(error)")
                    self.stopLocked()
                    let cb = self.onFailure
                    DispatchQueue.main.async { cb?(ControlServerError.listenerFailed(error.localizedDescription)) }
                }
                l.cancel()
            default:
                break
            }
        }
        l.serviceRegistrationUpdateHandler = { [weak self] change in
            guard let self else { return }
            if case .add(let endpoint) = change, case .service(let name, _, _, _) = endpoint {
                self.registeredName = name
                Log.info("control", "advertised as \"\(name)\" (\(ControlProtocol.serviceType))")
            }
        }
        l.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
        l.start(queue: queue)

        if ready.wait(timeout: .now() + 5) == .timedOut {
            l.cancel()
            throw ControlServerError.startTimedOut
        }
        switch outcome.value {
        case .success(let bound):
            queue.sync {
                self.listener = l
                self.running = true
                self.boundPort = bound
                self.startTimers()
            }
            Log.info("control", "listening on port \(bound)")
            notifyPairingChange()
            stateDidChange()
        case .failure(let error):
            throw error
        case .none:
            throw ControlServerError.startTimedOut
        }
    }

    /// Stops listening and closes every connection (remotes reconnect when it starts again).
    /// Returns once the listening socket is closed (bounded wait), so the same port can be bound
    /// again right away — a listener is cancelled asynchronously and an immediate rebind would
    /// otherwise fail with EADDRINUSE.
    public func stop() {
        let closed = DispatchSemaphore(value: 0)
        let hadListener: Bool = queue.sync {
            if let l = listener { cancelWaiters.mutate { $0[ObjectIdentifier(l)] = closed } }
            let had = listener != nil
            stopLocked()
            return had
        }
        if hadListener, closed.wait(timeout: .now() + 1) == .timedOut {
            Log.warn("control", "listener did not report cancellation within 1 s")
        }
        notifyRemotesChange()
    }

    func stopLocked() {
        guard running || listener != nil else { return }
        running = false
        listener?.cancel()
        listener = nil
        boundPort = nil
        registeredName = nil
        sweepTimer?.cancel(); sweepTimer = nil
        levelTimer?.cancel(); levelTimer = nil
        for c in Array(connections.values) { close(c) }
        pendingCommands.removeAll()
        let waiters = freshStateWaiters
        freshStateWaiters.removeAll()
        waiters.forEach { $0(nil) }
        Log.info("control", "stopped")
    }

    // MARK: - Host notifications

    /// Tell the server that something remotes can see has changed. Cheap; call it on every change.
    /// Reads are coalesced (at most one per `minPushInterval`, trailing edge guaranteed) and a push
    /// happens only if the state actually differs from the last one sent.
    public func stateDidChange() {
        queue.async { self.requestRefresh() }
    }

    /// Latest level-meter sample. Callable from any thread except real-time audio threads (it takes
    /// a lock); a no-op unless a remote subscribed (the server samples it at `levelRate`). Whether
    /// remotes show a meter is declared up front with `ControlServerConfiguration.publishesLevels`.
    public func publishLevels(_ levels: RemoteLevels) {
        levelBox.mutate { $0.levels = levels; $0.serial &+= 1 }
    }

    /// Replaces the pairing code and ticket (e.g. a "New Code" button) and clears any lockout.
    public func regeneratePairingCode() {
        queue.sync { gate.regenerate(resetThrottle: true) }
        notifyPairingChange()
    }

    /// Forgets every paired remote. Open streams receive a `revoked` event and are closed; any
    /// further request with an old token gets 401. The pairing code/ticket are replaced too.
    public func revokeAllRemotes() {
        queue.sync {
            credentials.revokeAll()
            gate.regenerate(resetThrottle: true)
            disconnect(where: { _ in true })
        }
        notifyPairingChange()
        notifyRemotesChange()
    }

    /// Forgets one paired remote.
    public func revokeRemote(id: String) {
        queue.sync {
            credentials.revoke(id: id)
            disconnect(where: { $0 == id })
        }
        notifyRemotesChange()
    }

    // MARK: - URLs

    func makeURLs(withTicket: Bool) -> [URL] {
        guard running, let port = boundPort else { return [] }
        let fragment = withTicket ? "#t=\(gate.ticket)" : ""
        var hosts: [String] = []
        if let h = HostInfo.localHostName() { hosts.append(h) }
        hosts += HostInfo.ipv4Addresses()
        if hosts.isEmpty { hosts = ["127.0.0.1"] }
        return hosts.compactMap { URL(string: "http://\($0):\(port)/\(fragment)") }
    }

    func connectedRemotesLocked() -> [ConnectedRemote] {
        connections.values.filter { $0.phase == .streaming }.sorted { $0.id < $1.id }.map {
            ConnectedRemote(id: $0.id, remoteID: $0.remoteID ?? "", name: credentials.name(of: $0.remoteID ?? "") ?? "Remote",
                            address: $0.address, connectedAt: Date(timeIntervalSinceNow: $0.openedAt - HostClock.now()),
                            receivesLevels: $0.wantsLevels)
        }
    }

    func notifyPairingChange() {
        let cb = onPairingChange
        DispatchQueue.main.async { cb?() }
    }

    func notifyRemotesChange() {
        let cb = onRemotesChange
        DispatchQueue.main.async { cb?() }
    }

    /// Sends `revoked` to matching streams and forgets the credential on every matching connection.
    func disconnect(where match: (String) -> Bool) {
        for c in Array(connections.values) {
            guard let rid = c.remoteID, match(rid) else { continue }
            if c.phase == .streaming {
                c.phase = .closing
                c.lastActivity = HostClock.now()
                send(c, sseEvent(ControlProtocol.Event.revoked, data: Data("{}".utf8)), final: true)
            }
            c.remoteID = nil
        }
    }

    // MARK: - State pipeline (queue)

    func requestRefresh() {
        guard running else { return }
        if refreshPending { refreshDirty = true; return }
        refreshPending = true
        let delay = max(0, lastRefreshAt + limits.minPushInterval - HostClock.now())
        if delay == 0 { performRefresh() } else {
            queue.asyncAfter(deadline: .now() + delay) { self.performRefresh() }
        }
    }

    private func performRefresh() {
        refreshDirty = false
        readStateOnMain { [self] state in
            refreshPending = false
            lastRefreshAt = HostClock.now()
            apply(state)
            let waiters = freshStateWaiters
            freshStateWaiters.removeAll()
            waiters.forEach { $0(lastStateJSON) }
            if refreshDirty { refreshDirty = false; requestRefresh() }
        }
    }

    /// Calls back on the queue with an up-to-date state JSON (nil if no delegate / stopped).
    func withFreshState(_ body: @escaping (Data?) -> Void) {
        guard running else { body(nil); return }
        freshStateWaiters.append(body)
        if refreshPending { refreshDirty = true } else { requestRefresh() }
    }

    /// Reads the state now, bypassing the push throttle (used by `GET /api/state`); a changed state
    /// is also broadcast.
    func readFreshNow(_ body: @escaping (Data?) -> Void) {
        guard running else { body(nil); return }
        readStateOnMain { [self] state in
            apply(state)
            body(running ? lastStateJSON : nil)
        }
    }

    private func readStateOnMain(_ completion: @escaping (RemoteState?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let state: RemoteState? = MainActor.assumeIsolated {
                guard let d = self.delegate else { return nil }
                return d.controlServerCurrentState(self)
            }
            self.queue.async {
                if state != nil { self.stats.stateReads += 1 }
                completion(state)
            }
        }
    }

    func apply(_ incoming: RemoteState?) {
        guard running, var s = incoming else { return }
        s.senderID = credentials.serverID
        if s.senderName.isEmpty { s.senderName = registeredName ?? configuration.name }
        if levelsSupported && !s.capabilities.contains(RemoteCapability.levels) { s.capabilities.append(RemoteCapability.levels) }
        s.revision = 0
        if let last = lastStateNormalized, last == s { return }
        lastStateNormalized = s
        revision += 1
        s.revision = revision
        lastState = s
        let json = ControlJSON.encode(s)
        lastStateJSON = json
        stats.statePushes += 1
        let event = sseEvent(ControlProtocol.Event.state, id: revision, data: json)
        for c in connections.values where c.phase == .streaming {
            // State events are snapshots: a reader that has fallen behind skips intermediate
            // ones and receives the latest when its queue drains (see `send`).
            if c.pendingSendBytes > limits.streamBacklogBytes { c.stateBacklogged = true; continue }
            send(c, event)
            c.lastSentRevision = revision
            stats.eventsDelivered += 1
        }
    }

    func sseEvent(_ name: String, id: UInt64? = nil, data: Data) -> Data {
        var head = "event: \(name)\n"
        if let id { head += "id: \(id)\n" }
        head += "data: "
        var out = Data(head.utf8)
        out.append(data)        // compact JSON never contains a raw newline
        out.append(contentsOf: [10, 10])
        return out
    }

    // MARK: - Command pipeline (queue)

    func enqueue(_ command: RemoteCommand) {
        stats.commandsReceived += 1
        if let i = pendingCommands.firstIndex(where: { $0.coalescingKey == command.coalescingKey }) {
            pendingCommands[i] = command
            stats.commandsCoalesced += 1
        } else {
            pendingCommands.append(command)
        }
        scheduleDrain()
    }

    private func scheduleDrain() {
        guard !drainScheduled, running else { return }
        drainScheduled = true
        let delay = max(0, lastDrainAt + limits.minCommandInterval - HostClock.now())
        if delay == 0 { drain() } else {
            queue.asyncAfter(deadline: .now() + delay) { self.drain() }
        }
    }

    private func drain() {
        let batch = pendingCommands
        pendingCommands.removeAll()
        lastDrainAt = HostClock.now()
        guard running, !batch.isEmpty else { drainScheduled = false; return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let applied: Int = MainActor.assumeIsolated {
                guard let d = self.delegate else { return 0 }
                for command in batch { d.controlServer(self, perform: command) }
                return batch.count
            }
            self.queue.async {
                self.stats.commandsApplied += applied
                self.drainScheduled = false
                if !self.pendingCommands.isEmpty { self.scheduleDrain() }
                self.requestRefresh()
            }
        }
    }

    // MARK: - Timers (queue)

    private func startTimers() {
        let sweep = DispatchSource.makeTimerSource(queue: queue)
        sweep.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
        sweep.setEventHandler { [weak self] in self?.sweep() }
        sweep.resume()
        sweepTimer = sweep
    }

    func updateLevelTimer() {
        let wanted = connections.values.contains { $0.phase == .streaming && $0.wantsLevels }
        if wanted && levelTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            let interval = 1.0 / max(1, min(limits.levelRate, 30))
            t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(10))
            t.setEventHandler { [weak self] in self?.sendLevels() }
            t.resume()
            levelTimer = t
        } else if !wanted, let t = levelTimer {
            t.cancel()
            levelTimer = nil
        }
    }

    private func sendLevels() {
        let (levels, serial) = levelBox.value
        guard serial != lastSentLevelSerial else { return }
        lastSentLevelSerial = serial
        let json = String(format: "{\"l\":%.3f,\"r\":%.3f}", min(max(levels.left, 0), 1), min(max(levels.right, 0), 1))
        let event = sseEvent(ControlProtocol.Event.levels, data: Data(json.utf8))
        for c in connections.values where c.phase == .streaming && c.wantsLevels && c.pendingSendBytes <= limits.streamBacklogBytes {
            send(c, event)
            stats.eventsDelivered += 1
        }
    }
}
