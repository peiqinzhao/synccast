import Foundation
import Network
import SyncCastCore
import SystemConfiguration

/// Native remote (used by SyncCast Satellite): pairs with a sender, keeps an event stream open
/// (auto-reconnecting with backoff), exposes the live `RemoteState`, and sends commands.
///
/// Main-actor; every callback fires on the main queue.
///
/// Sliders: call `send(_:)` for every drag step. Commands are coalesced per control (latest value
/// wins, at most `minCommandInterval` apart, one request in flight) and `state` already contains
/// the local value — a pushed state never overrides a control while its value is in flight or was
/// acknowledged less than `holdAfterAck` ago, so a slider bound to `state` never jumps back.
@MainActor
public final class ControlClient {
    public enum ConnectionState: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        /// No token, or the sender rejected/revoked it: call `pair(code:)`.
        case needsPairing
        /// The stream dropped (sender quit, network change, sleep); retrying with backoff.
        case reconnecting(attempt: Int)
    }

    public enum PairingError: Error, Equatable, LocalizedError {
        case invalidCode
        case locked(retryAfter: Int)
        case closed
        case unreachable(String)
        case rejected(String)

        public var errorDescription: String? {
            switch self {
            case .invalidCode: return "That code is not correct."
            case .locked(let s): return "Too many wrong codes. Try again in \(s) s."
            case .closed: return "Pairing is turned off on the sender."
            case .unreachable(let why): return "The sender cannot be reached (\(why))."
            case .rejected(let why): return "Pairing failed (\(why))."
            }
        }
    }

    public struct Statistics: Equatable, Sendable {
        /// `send(_:)` calls.
        public var commandsRequested = 0
        /// HTTP command requests actually made.
        public var commandsSent = 0
        public var stateEvents = 0
        public var levelEvents = 0
        public var streamOpens = 0
    }

    public let endpoint: ControlEndpoint
    public let clientName: String
    public private(set) var token: String?
    public private(set) var connectionState: ConnectionState = .disconnected
    /// Last error seen while connecting (for diagnostics UI).
    public private(set) var lastError: String?
    /// The state as last pushed by the sender (without local overrides).
    public private(set) var serverState: RemoteState?
    public private(set) var levels: RemoteLevels?
    public private(set) var statistics = Statistics()

    /// Also subscribe to the level-meter stream (≈10 small events per second).
    public var wantsLevels = false {
        didSet { if oldValue != wantsLevels, running, token != nil { attempt = 0; openStream() } }
    }

    public var onStateChange: ((RemoteState?) -> Void)?
    public var onConnectionStateChange: ((ConnectionState) -> Void)?
    public var onLevels: ((RemoteLevels) -> Void)?
    /// Persist the token (keyed by `endpoint.id`) when it becomes non-nil; forget it on nil.
    public var onTokenChange: ((String?) -> Void)?

    /// Seconds between two requests for the same control.
    public var minCommandInterval: Double = 0.05
    /// Seconds a local value keeps precedence over a differing pushed value after its ack.
    public var holdAfterAck: Double = 1.5
    /// No bytes (state, levels or 15 s heartbeats) for this long = dead stream → reconnect.
    public var stallTimeout: Double = 40

    private let queue = DispatchQueue(label: "synccast.control.client", qos: .userInitiated)
    private var running = false
    private var stream: HTTPClientConnection?
    private var streamGen = 0
    private var parser = SSEParser()
    private var attempt = 0
    private var reconnectWork: DispatchWorkItem?
    private var lastBytesAt: Double = 0
    private var watchdog: DispatchSourceTimer?
    private var commandConn: HTTPClientConnection?
    private var commandInFlight = false
    private var pumpWork: DispatchWorkItem?
    private var lastPublished: RemoteState?

    private struct LocalControl {
        var latest: RemoteCommand
        var sent: RemoteCommand?
        var dirty = true
        var inflight = false
        var lastSendAt: Double = -1_000
        var lastAckAt: Double = 0
        var failures = 0
    }
    private var controls: [String: LocalControl] = [:]
    private var controlOrder: [String] = []

    public init(endpoint: ControlEndpoint, token: String? = nil, clientName: String = ControlClient.defaultClientName) {
        self.endpoint = endpoint
        self.token = token
        self.clientName = clientName
    }

    /// The Mac's user-visible computer name ("Alex's Mac mini").
    public nonisolated static var defaultClientName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    }

    /// Current state with this client's in-flight/just-sent values applied.
    public var state: RemoteState? {
        guard var s = serverState else { return nil }
        for key in controlOrder {
            if let c = controls[key] { ControlClient.apply(c.latest, to: &s) }
        }
        return s
    }

    // MARK: - Lifecycle

    public func connect() {
        running = true
        startWatchdog()
        guard token != nil else { setConnection(.needsPairing); return }
        attempt = 0
        openStream()
    }

    public func disconnect() {
        running = false
        streamGen += 1
        stream?.cancel(); stream = nil
        commandConn?.cancel(); commandConn = nil
        reconnectWork?.cancel(); reconnectWork = nil
        pumpWork?.cancel(); pumpWork = nil
        watchdog?.cancel(); watchdog = nil
        commandInFlight = false
        controls.removeAll(); controlOrder.removeAll()
        setConnection(.disconnected)
    }

    /// Exchanges the sender's 6-digit code for a token, then (if `connect()` was called) connects.
    public func pair(code: String) async throws {
        let body = ControlJSON.encode(PairRequest(code: code, ticket: nil, name: clientName))
        let conn = HTTPClientConnection(endpoint: endpoint.nwEndpoint, queue: queue)
        defer { conn.cancel() }
        let response: HTTPClientConnection.Response
        do {
            response = try await withCheckedThrowingContinuation { cont in
                conn.request(method: "POST", path: ControlProtocol.Path.pair,
                             headers: [("Content-Type", "application/json")], body: body, timeout: 8) { cont.resume(with: $0) }
            }
        } catch {
            throw PairingError.unreachable(error.localizedDescription)
        }
        switch response.status {
        case 200:
            guard let pr = try? ControlJSON.decode(PairResponse.self, from: response.body) else {
                throw PairingError.rejected("malformed response")
            }
            token = pr.token
            onTokenChange?(pr.token)
            Log.info("control", "paired with \(pr.senderName) [\(pr.senderID)]")
            if running { attempt = 0; openStream() }
        case 429:
            let retry = (response.json?["retryAfter"] as? Int) ?? Int(response.headers["retry-after"] ?? "") ?? 30
            throw PairingError.locked(retryAfter: retry)
        case 403:
            if (response.json?["error"] as? String) == ControlProtocol.ErrorCode.pairingClosed { throw PairingError.closed }
            throw PairingError.invalidCode
        default:
            throw PairingError.rejected("HTTP \(response.status)")
        }
    }

    /// Revokes this client's token on the sender (best effort) and forgets it locally.
    public func unpair() async {
        if let token {
            let conn = HTTPClientConnection(endpoint: endpoint.nwEndpoint, queue: queue)
            _ = try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPClientConnection.Response, Error>) in
                conn.request(method: "POST", path: ControlProtocol.Path.unpair,
                             headers: [("Authorization", "Bearer \(token)")], timeout: 4) { cont.resume(with: $0) }
            }
            conn.cancel()
        }
        tokenRejected()
    }

    // MARK: - Commands

    /// Sends a command (coalesced; see the type documentation). Ignored without a token.
    public func send(_ command: RemoteCommand) {
        guard token != nil else { return }
        statistics.commandsRequested += 1
        let key = command.coalescingKey
        if var c = controls[key] {
            c.latest = command
            c.dirty = true
            c.failures = 0
            controls[key] = c
        } else {
            controls[key] = LocalControl(latest: command)
            controlOrder.append(key)
        }
        publishState()
        pumpCommands()
    }

    private func pumpCommands() {
        guard !commandInFlight, running, let token else { return }
        let now = HostClock.now()
        var earliest: Double?
        for key in controlOrder {
            guard var c = controls[key], c.dirty, !c.inflight else { continue }
            let interval: Double
            if case .setSpeakerActive = c.latest { interval = 0 } else { interval = minCommandInterval }
            let wait = c.lastSendAt + interval - now
            if wait > 0 { earliest = min(earliest ?? wait, wait); continue }

            c.dirty = false
            c.inflight = true
            c.sent = c.latest
            c.lastSendAt = now
            controls[key] = c
            commandInFlight = true
            statistics.commandsSent += 1
            let conn: HTTPClientConnection
            if let existing = commandConn, existing.isReusable { conn = existing } else {
                conn = HTTPClientConnection(endpoint: endpoint.nwEndpoint, queue: queue)
                commandConn = conn
            }
            conn.request(method: "POST", path: ControlProtocol.Path.command,
                         headers: [("Authorization", "Bearer \(token)"), ("Content-Type", "application/json")],
                         body: ControlJSON.encode(c.latest), timeout: 5) { [weak self] result in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.commandFinished(key: key, conn: conn, result: result) }
                }
            }
            return
        }
        if let earliest {
            pumpWork?.cancel()
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.pumpCommands() } }
            pumpWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + earliest, execute: work)
        }
    }

    private func commandFinished(key: String, conn: HTTPClientConnection, result: Result<HTTPClientConnection.Response, Error>) {
        commandInFlight = false
        if !conn.isReusable, commandConn === conn { commandConn = nil }
        guard var c = controls[key] else { pumpCommands(); return }
        c.inflight = false
        c.lastAckAt = HostClock.now()
        switch result {
        case .success(let r) where r.status == 200:
            c.failures = 0
            controls[key] = c
        case .success(let r) where r.status == 401:
            tokenRejected()
            return
        case .success(let r) where r.status >= 500:
            retryLater(&c, key: key)
        case .success:
            // 4xx: the sender refused this value (unknown speaker, unsupported): drop the override.
            controls[key] = nil
        case .failure:
            if commandConn === conn { commandConn = nil }
            retryLater(&c, key: key)
        }
        reconcile()
        publishState()
        pumpCommands()
    }

    private func retryLater(_ c: inout LocalControl, key: String) {
        c.failures += 1
        if c.failures > 3 { controls[key] = nil; return }
        if !c.dirty { c.dirty = true }
        c.lastSendAt = HostClock.now() + 0.4 * Double(c.failures)
        controls[key] = c
    }

    /// Drops local overrides once the sender confirms them (or after `holdAfterAck`).
    private func reconcile() {
        let now = HostClock.now()
        for key in controlOrder {
            guard let c = controls[key], !c.inflight, !c.dirty else { continue }
            let confirmed = serverState.map { ControlClient.matches(c.sent ?? c.latest, $0) } ?? false
            if confirmed || now - c.lastAckAt > holdAfterAck { controls[key] = nil }
        }
        controlOrder.removeAll { controls[$0] == nil }
    }

    static func apply(_ command: RemoteCommand, to s: inout RemoteState) {
        switch command {
        case .setMasterVolume(let v):
            s.masterVolume = v
        case .setSpeakerVolume(let id, let v):
            if let i = s.speakers.firstIndex(where: { $0.id == id }) { s.speakers[i].volume = v }
        case .setSpeakerActive(let id, let on):
            if let i = s.speakers.firstIndex(where: { $0.id == id }) {
                s.speakers[i].isActive = on
                if on {
                    if s.speakers[i].state != .playing { s.speakers[i].state = .connecting }
                    s.speakers[i].failure = nil
                } else {
                    s.speakers[i].state = .off
                    s.speakers[i].failure = nil
                }
            }
        }
    }

    static func matches(_ command: RemoteCommand, _ s: RemoteState) -> Bool {
        switch command {
        case .setMasterVolume(let v): return abs(s.masterVolume - v) < 0.002
        case .setSpeakerVolume(let id, let v): return s.speaker(id).map { abs($0.volume - v) < 0.002 } ?? true
        case .setSpeakerActive(let id, let on): return s.speaker(id).map { $0.isActive == on } ?? true
        }
    }

    // MARK: - Stream

    private func setConnection(_ s: ConnectionState) {
        guard s != connectionState else { return }
        connectionState = s
        onConnectionStateChange?(s)
    }

    private func publishState() {
        let s = state
        guard s != lastPublished else { return }
        lastPublished = s
        onStateChange?(s)
    }

    private func openStream() {
        streamGen += 1
        let gen = streamGen
        stream?.cancel()
        stream = nil
        reconnectWork?.cancel()
        reconnectWork = nil
        guard running, let token else { return }
        setConnection(attempt == 0 ? (connectionState == .connected ? .reconnecting(attempt: 1) : .connecting)
                                   : .reconnecting(attempt: attempt))
        parser = SSEParser()
        let conn = HTTPClientConnection(endpoint: endpoint.nwEndpoint, queue: queue)
        stream = conn
        let path = ControlProtocol.Path.events + (wantsLevels ? "?levels=1" : "")
        conn.openStream(path: path, headers: [("Authorization", "Bearer \(token)")], onOpen: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.streamGen else { return }
                    self.attempt = 0
                    self.lastError = nil
                    self.lastBytesAt = HostClock.now()
                    self.statistics.streamOpens += 1
                    self.setConnection(.connected)
                }
            }
        }, onBytes: { [weak self] bytes in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.streamGen else { return }
                    self.lastBytesAt = HostClock.now()
                    do {
                        for e in try self.parser.feed(bytes) { self.handle(e) }
                    } catch {
                        self.streamFailed("event stream overflow")
                    }
                }
            }
        }, onEnd: { [weak self] end in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.streamGen else { return }
                    switch end {
                    case .http(let r) where r.status == 401:
                        self.tokenRejected()
                    case .http(let r):
                        self.streamFailed("HTTP \(r.status)")
                    case .failed(let error):
                        self.streamFailed(error.localizedDescription)
                    case .ended:
                        self.streamFailed("stream ended")
                    }
                }
            }
        })
    }

    private func handle(_ e: SSEEvent) {
        switch e.event {
        case ControlProtocol.Event.state:
            guard let s = try? ControlJSON.decode(RemoteState.self, from: Data(e.data.utf8)) else { return }
            statistics.stateEvents += 1
            serverState = s
            reconcile()
            publishState()
        case ControlProtocol.Event.levels:
            guard let l = try? ControlJSON.decode(RemoteLevels.self, from: Data(e.data.utf8)) else { return }
            statistics.levelEvents += 1
            levels = l
            onLevels?(l)
        case ControlProtocol.Event.revoked:
            tokenRejected()
        default:
            break
        }
    }

    private func streamFailed(_ why: String) {
        guard running else { return }
        streamGen += 1
        stream?.cancel()
        stream = nil
        lastError = why
        attempt += 1
        setConnection(.reconnecting(attempt: attempt))
        let delay = min(8, 0.25 * pow(2, Double(attempt - 1))) * Double.random(in: 0.85...1.15)
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.openStream() } }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func tokenRejected() {
        let had = token != nil
        token = nil
        streamGen += 1
        stream?.cancel(); stream = nil
        commandConn?.cancel(); commandConn = nil
        reconnectWork?.cancel(); reconnectWork = nil
        controls.removeAll(); controlOrder.removeAll()
        commandInFlight = false
        serverState = nil
        publishState()
        if had { onTokenChange?(nil) }
        setConnection(running ? .needsPairing : .disconnected)
    }

    private func startWatchdog() {
        guard watchdog == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.connectionState == .connected, HostClock.now() - self.lastBytesAt > self.stallTimeout {
                    self.streamFailed("no data for \(Int(self.stallTimeout)) s")
                }
                if !self.controls.isEmpty { self.reconcile(); self.publishState() }
            }
        }
        t.resume()
        watchdog = t
    }
}
