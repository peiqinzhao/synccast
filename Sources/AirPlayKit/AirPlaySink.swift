import Foundation
import os
import SyncCastCore

/// Options for an `AirPlaySink`; set before `start`.
public struct AirPlaySinkOptions: Sendable {
    public enum Encryption: Sendable { case automatic, none, rsa }
    public enum Codec: Sendable {
        /// Real ALAC through AudioToolbox (falls back to uncompressed frames if unavailable).
        case alac
        /// ALAC "escape" frames carrying raw 16-bit PCM.
        case alacUncompressed
        /// Raw L16 PCM (receivers with `cn` containing 0).
        case pcm
    }

    /// `.automatic`: unencrypted when the receiver allows it (`et` contains 0), else RSA/AES;
    /// RSA/AES also for `rast=afs` receivers, whose unencrypted path re-requests every packet.
    public var encryption: Encryption = .automatic
    public var codec: Codec = .alac
    public var connectTimeout: Double = 5
    public var requestTimeout: Double = 4
    /// Reconnect attempts after a network failure while playing (0 = fail immediately).
    public var maxReconnectAttempts = 3
    /// First RTP timestamp of a session (nil: random). Diagnostics.
    public var initialRTPTime: UInt32?

    public enum ProtocolPreference: Sendable {
        /// Classic RAOP when the receiver accepts it, else AirPlay 2.
        case automatic
        case classicOnly
        case airPlay2Only
    }
    public var protocolPreference: ProtocolPreference = .automatic
    /// Sender name shown by AirPlay 2 receivers.
    public var senderName = "SyncCast"
    /// AirPlay 2 `User-Agent` (receivers read the AirPlay version token).
    public var airPlay2UserAgent = "AirPlay/550.10"
    /// AirPlay 2 stream SETUP `latencyMax` (frames).
    public var airPlay2LatencyMax = 88_200
    /// AirPlay 2: try transient pairing even when the receiver's flags ask for a code (diagnostics).
    public var forceTransientPairingAttempt = false
    /// AirPlay 2: send the DACP-ID / Active-Remote / Client-Instance headers (remote-control
    /// identity; Apple senders do). Diagnostics may turn them off.
    public var airPlay2SendsDACPHeaders = true

    public init() {}
}

/// Timing of one connect attempt (diagnostics; host seconds).
public struct AirPlayConnectDiagnostics: Sendable {
    public var startedAt: Double
    public var succeeded = false
    /// AirPlay 2: pair-verify done = session SETUP sent; its answer (nil: none).
    public var setupSessionSentAt: Double?
    public var setupSessionAnsweredAt: Double?
    /// Receive times of the receiver's NTP timing requests during the attempt.
    public var timingRequestTimes: [Double] = []
    public var error: String?

    public var setupSessionSeconds: Double? {
        guard let a = setupSessionAnsweredAt, let s = setupSessionSentAt else { return nil }
        return a - s
    }
    /// Timing requests that arrived while the session SETUP was outstanding.
    public var timingRequestsDuringSetup: Int {
        guard let s = setupSessionSentAt else { return 0 }
        let end = setupSessionAnsweredAt ?? .infinity
        return timingRequestTimes.filter { $0 >= s && $0 <= end }.count
    }
}

/// An `AudioSink` that streams the timeline to one AirPlay receiver — classic RAOP, or AirPlay 2
/// for receivers that only speak AirPlay 2 — so that timeline frame `f` is audible at
/// `mapping.hostTime(atFrame: f) + context.presentationDelay + syncOffset` on this Mac's clock.
///
/// AirPlay 2 pairing (`start` throws `SinkError.authenticationRequired`, then `requestedCredential`
/// says what is needed):
///  * `.onScreenCode` — the receiver now shows a code and waits on an open connection (parked
///    process-wide for `pairingCodeTimeout`, keyed by device id). Set `pairingCode` on this sink
///    or on a new sink for the same device and call `start` again. The resulting long-term
///    pairing is saved in `pairingStore`; later starts need no code.
///  * `.password` — pass the speaker password as `password` (init) and start again.
public final class AirPlaySink: AudioSink, @unchecked Sendable {
    public let device: AirPlayDevice
    public let descriptor: SinkDescriptor
    /// Set before `start`.
    public var options = AirPlaySinkOptions()
    /// Timing constants for this receiver (defaults by receiver kind). Thread-safe;
    /// `requiredDelay` may be changed while playing (the owner then calls
    /// `SyncEngine.refreshPresentationDelay()`; the stream re-anchors to the new delay without
    /// reconnecting). Values below `minimumRequiredDelay` are treated as that floor.
    public var timingProfile: AirPlayTimingProfile {
        get { profileLock.withLock { $0 } }
        set { profileLock.withLock { $0 = newValue } }
    }
    private let profileLock: OSAllocatedUnfairLock<AirPlayTimingProfile>

    /// Sets `timingProfile.requiredDelay` atomically (any thread, also while playing). Values below
    /// `minimumRequiredDelay` act as the floor. Call `SyncEngine.refreshPresentationDelay()`
    /// afterwards: the stream then FLUSHes and re-anchors to the new delay on the same session —
    /// a decrease skips that much programme after ≈ 0.1 s of silence, an increase inserts that
    /// much silence; nothing is replayed.
    public func setRequiredDelay(_ seconds: Double) {
        profileLock.withLock { $0.requiredDelay = max(0, seconds) }
    }

    private let password: String?
    private let pairingLock = OSAllocatedUnfairLock(initialState: PairingState())
    private let stateLock = OSAllocatedUnfairLock(initialState: SinkState.idle)
    private let paramLock = OSAllocatedUnfairLock(initialState: (volume: Float(0.5), syncOffset: 0.0))
    private let sessionLock = OSAllocatedUnfairLock<ActiveSession?>(initialState: nil)
    private let inFlightLock = OSAllocatedUnfairLock<AirPlayControlSession?>(initialState: nil)
    private let lifecycleQueue: DispatchQueue
    private let commandQueue: DispatchQueue

    // lifecycleQueue-confined
    private var context: PlaybackContext?
    private var userStopped = true
    private var generation = 0
    /// Last error of the current reconnect series (typed cause for the final `.failed`).
    private var lastReconnectError: Error?
    /// The address the last successful connection used (tried first next time).
    private var lastGoodAddress: SocketAddress?
    private let audioLatencyLock = OSAllocatedUnfairLock<Int?>(initialState: nil)
    private let volumeCounter = OSAllocatedUnfairLock(initialState: 0)
    private let lastErrorLock = OSAllocatedUnfairLock<Error?>(initialState: nil)

    private let keepAliveStats = OSAllocatedUnfairLock(initialState: (ok: 0, failed: 0, lastRTT: 0.0, maxRTT: 0.0))
    private let connectDiagLock = OSAllocatedUnfairLock<AirPlayConnectDiagnostics?>(initialState: nil)

    /// Timing of the last connect attempt (successful or not).
    public var lastConnectDiagnostics: AirPlayConnectDiagnostics? { connectDiagLock.withLock { $0 } }

    /// While connecting: says what the receiver is slow to answer, once a request has been
    /// outstanding for more than 3 s (e.g. "MacBook Air is slow to answer (SETUP (session), 7 s)…";
    /// macOS receivers often take ≈ 10 s). nil otherwise.
    public var connectingNote: String? {
        guard state == .connecting, let c = inFlightLock.withLock({ $0 }) as? AirPlay2ControlSession,
              let p = c.pendingRequest else { return nil }
        let dt = HostClock.now() - p.since
        guard dt > 3 else { return nil }
        if p.label.contains("pair-pin-start") { return "Waiting for \(device.name) to show its code (\(Int(dt)) s)…" }
        return "\(device.name) is slow to answer (\(p.label), \(Int(dt)) s)…"
    }

    // commandQueue-confined
    private var volumeDirty = false
    private var volumeTimerArmed = false
    private var lastVolumeSentAt: Double = 0
    private var keepAliveTimer: DispatchSourceTimer?
    private var lastKeepAliveAt: Double = 0

    private struct PairingState {
        var code: String?
        var requested: AirPlayCredentialKind?
        var allowsPrompt = true
        var codeTimeout = 180.0
        var store: AirPlayPairingStore = AirPlaySink.defaultPairingStore
        var log: [String] = []
        var method = ""
        var transientOutcome: String?
        var dialect = ""
        var path = ""
        var pathKind: AirPlayNetworkPath?
    }

    private final class ActiveSession {
        let control: AirPlayControlSession
        let streamer: RTPStreamer
        let negotiated: NegotiatedStream
        let generation: Int
        /// Receiver address the control connection and the audio go to (no scope suffix).
        let peerAddress: String
        init(control: AirPlayControlSession, streamer: RTPStreamer, negotiated: NegotiatedStream, generation: Int,
             peerAddress: String) {
            self.control = control; self.streamer = streamer; self.negotiated = negotiated; self.generation = generation
            self.peerAddress = peerAddress
        }
    }

    /// The receiver address the active session is connected to (plain IPv4 / IPv6, no scope
    /// suffix; the RTSP connection and the RTP audio use it); nil while idle or connecting.
    public var connectedAddress: String? { sessionLock.withLock { $0 }?.peerAddress }

    public init(device: AirPlayDevice, password: String? = nil) {
        self.device = device
        self.password = password
        descriptor = SinkDescriptor(id: device.id, name: device.name, kind: .airplay, detail: device.detail)
        profileLock = OSAllocatedUnfairLock(initialState: AirPlayTimingProfile.profile(for: device.kind))
        lifecycleQueue = DispatchQueue(label: "synccast.airplay.lifecycle.\(device.id)")
        commandQueue = DispatchQueue(label: "synccast.airplay.command.\(device.id)")
    }

    // MARK: - AirPlay 2 pairing

    /// Where long-term AirPlay 2 pairings are kept unless a sink is given another store.
    public static var defaultPairingStore: AirPlayPairingStore = AirPlayFilePairingStore()

    public var pairingStore: AirPlayPairingStore {
        get { pairingLock.withLock { $0.store } }
        set { pairingLock.withLock { $0.store = newValue } }
    }

    /// The code an AirPlay 2 receiver is displaying (after `requestedCredential == .onScreenCode`).
    /// Used once by the next `start`, and only for the connection on which that code was shown.
    public var pairingCode: String? {
        get { pairingLock.withLock { $0.code } }
        set { pairingLock.withLock { $0.code = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) } }
    }

    /// What the last `SinkError.authenticationRequired` asked for (nil before / after success).
    public var requestedCredential: AirPlayCredentialKind? { pairingLock.withLock { $0.requested } }

    /// False: `start` never makes the receiver display a code (automatic, unattended attempts);
    /// it throws `authenticationRequired` instead. Reconnects after a dropout never prompt.
    public var allowsPairingPrompt: Bool {
        get { pairingLock.withLock { $0.allowsPrompt } }
        set { pairingLock.withLock { $0.allowsPrompt = newValue } }
    }

    /// How long the receiver keeps showing its code / the connection waits for it, seconds.
    public var pairingCodeTimeout: Double {
        get { pairingLock.withLock { $0.codeTimeout } }
        set { pairingLock.withLock { $0.codeTimeout = max(10, newValue) } }
    }

    /// Pairing steps of the last connect (diagnostics), the method used, the transient outcome.
    public var pairingLog: [String] { pairingLock.withLock { $0.log } }
    public var pairingMethod: String { pairingLock.withLock { $0.method } }
    public var transientPairingOutcome: String? { pairingLock.withLock { $0.transientOutcome } }
    /// "RAOP" / "AirPlay 2" — the dialect chosen for this device.
    public var protocolDialect: String { pairingLock.withLock { $0.dialect } }
    /// Network path of the current connection ("192.0.2.10:7000 via en0 (wired)").
    public var networkPath: String { pairingLock.withLock { $0.path } }

    /// The credential an AirPlay 2 receiver is waiting for right now (a code it is displaying).
    public static func pendingPairingKind(deviceID: String) -> AirPlayCredentialKind? {
        guard let p = AirPlayPairingRegistry.peek(deviceID), p.isUsable else { return nil }
        return .onScreenCode
    }

    /// Closes a connection waiting for a pairing code (the user cancelled the prompt); the
    /// receiver stops showing the code.
    public static func cancelPendingPairing(deviceID: String) {
        AirPlayPairingRegistry.cancel(deviceID)
    }

    /// Forgets the long-term pairing with a receiver (the next start asks for a code again).
    public static func forgetPairing(deviceID: String, store: AirPlayPairingStore = AirPlaySink.defaultPairingStore) {
        try? store.removeReceiver(deviceID: deviceID)
    }

    /// Whether a long-term pairing with this receiver is stored.
    public var isPaired: Bool { pairingStore.receiver(deviceID: device.id) != nil }

    /// Event-channel requests received from an AirPlay 2 receiver (diagnostics).
    public var receiverEvents: [String] {
        (sessionLock.withLock { $0 }?.control as? AirPlay2ControlSession)?.eventSummary ?? []
    }

    deinit {
        keepAliveTimer?.cancel()
        if let s = sessionLock.withLock({ $0 }) {
            s.streamer.shutdown()
            s.control.teardown()
        }
    }

    // MARK: - AudioSink

    public var state: SinkState { stateLock.withLock { $0 } }
    public var onStateChange: ((SinkState) -> Void)?

    public var volume: Float {
        get { paramLock.withLock { $0.volume } }
        set {
            let v = min(max(newValue, 0), 1)
            paramLock.withLock { $0.volume = v }
            commandQueue.async { [weak self] in
                self?.volumeDirty = true
                self?.pumpVolume()
            }
        }
    }

    public var syncOffset: Double {
        get { paramLock.withLock { $0.syncOffset } }
        set { paramLock.withLock { $0.syncOffset = newValue } }
    }

    /// `timingProfile.requiredDelay`, never below `minimumRequiredDelay`; a RECORD
    /// `Audio-Latency` larger than K raises it.
    public var requiredDelay: Double {
        let profile = timingProfile
        let base = max(profile.requiredDelay, minimumRequiredDelay)
        // `Audio-Latency: 11025` is the conventional answer (shairport-sync, SyncCast Satellite):
        // it restates K, which the timing model already accounts for. Only a receiver asking for
        // more than K tells us something about its buffering.
        guard let frames = audioLatencyLock.withLock({ $0 }), frames > profile.renderOffsetFrames else { return base }
        return max(base, Double(frames) / 44_100 + 0.25)
    }

    /// The lowest `requiredDelay` this sender supports for this receiver (structural floor, see
    /// `AirPlayLatency`); lower settings are raised to it.
    public var minimumRequiredDelay: Double {
        // A receiver's stated arrival-to-render latency plus transit is a hard lower bound too.
        max(AirPlayLatency.floor(kind: device.kind, airPlay2: !device.supportsClassicRAOP),
            (receiverArrivalToRenderLatency ?? 0) + 0.05)
    }

    /// Suggested `requiredDelay` for this receiver over the path it is (or would be) reached by
    /// (never below its stated arrival-to-render latency + 0.2 s of margin).
    public var recommendedRequiredDelay: Double {
        max(AirPlayLatency.recommended(kind: device.kind, airPlay2: !device.supportsClassicRAOP, path: pathKind),
            (receiverArrivalToRenderLatency ?? 0) + 0.2, minimumRequiredDelay)
    }

    /// The receiver's own statement of its latency, seconds: AirPlay 2 stream SETUP
    /// `arrivalToRenderLatencyMs` (least time a packet must arrive before it is rendered; Apple TV
    /// HD tvOS 18.3: 0.108). nil when not stated / not connected.
    public var receiverArrivalToRenderLatency: Double? {
        (sessionLock.withLock { $0 }?.control as? AirPlay2ControlSession)?.arrivalToRenderLatency
    }

    /// RECORD reply `Audio-Latency`, frames (Apple TV: 3579 ≈ 81 ms; shairport-sync: 11025).
    public var receiverAudioLatencyFrames: Int? { audioLatencyLock.withLock { $0 } }

    /// How the current (or last) session reaches the receiver: loopback / wired / Wi-Fi (nil before
    /// the first connect).
    public var pathKind: AirPlayNetworkPath? { pairingLock.withLock { $0.pathKind } }

    public var statistics: String {
        guard let s = sessionLock.withLock({ $0 }) else {
            switch state {
            case .failed(let r): return "failed: \(r)"
            case .connecting: return connectingNote ?? "connecting…"
            default: return "idle"
            }
        }
        let st = s.streamer.statistics
        var parts = [
            "\(s.control.protocolName)\(s.negotiated.encrypted ? "+" + s.negotiated.cipherName : "")",
            "sent \(st.packetsSent)",
            "resent \(st.packetsResent)/\(st.resendPacketsRequested) asked in \(st.resendRequests) req",
            "timing \(st.timingRequests)",
            String(format: "RTT %.1f ms", s.control.lastRTT * 1000),
            String(format: "buffer %.2f s", st.sendAhead),
        ]
        if st.resendsTooLate > 0 { parts.append("too late to resend \(st.resendsTooLate)") }
        if st.resendMisses > 0 { parts.append("unrecoverable \(st.resendMisses)") }
        if st.lateFillPackets > 0 { parts.append("late \(st.lateFillPackets)") }
        if st.reanchors > 0 { parts.append("re-sync \(st.reanchors)") }
        if !st.lockedToTimeline { parts.append("silence") }
        return parts.joined(separator: " · ")
    }

    public func start(context: PlaybackContext) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lifecycleQueue.async { [self] in
                do {
                    try startOnQueue(context: context)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func stop() async {
        // Unblock a connect in progress first so the lifecycle queue frees up quickly.
        inFlightLock.withLock { $0 }?.abort()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lifecycleQueue.async { [self] in
                userStopped = true
                generation += 1
                teardownOnQueue(polite: true)
                setState(.idle)
                cont.resume()
            }
        }
    }

    /// Why the sink last went to `.failed`: the error `start` threw, or what ended playback after
    /// the reconnect attempts ran out. `SinkError` wherever the cause matters to the owner.
    public var lastError: Error? { lastErrorLock.withLock { $0 } }

    /// Maps transport / RTSP errors onto the contract's `SinkError`; protocol errors and
    /// cancellation pass through unchanged.
    public static func sinkError(for error: Error) -> Error {
        guard let e = error as? AirPlayError else { return error }
        switch e {
        case .passwordRequired: return SinkError.authenticationRequired
        case .authenticationFailed: return SinkError.authenticationFailed
        case .receiverBusy: return SinkError.busy
        case .unsupportedDevice(let why): return SinkError.unsupported(why)
        case .pairingRequired: return SinkError.authenticationRequired
        case .pairingRefused: return SinkError.authenticationFailed
        // Not a network problem: retrying on a schedule would only add refused attempts.
        case .pairingBlocked(let why): return SinkError.unsupported("The speaker refuses pairing for now: \(why).")
        case .resolveFailed: return SinkError.unreachable("The speaker cannot be found on the network.")
        case .connectFailed, .timeout: return SinkError.unreachable("The speaker is not responding.")
        case .connectionClosed: return SinkError.unreachable("The speaker closed the connection.")
        case .socketError(let why): return SinkError.unreachable("Network error: \(why)")
        case .rejected, .protocolError, .cancelled: return e
        }
    }

    private func recordFailure(_ error: Error) -> String {
        let mapped = Self.sinkError(for: error)
        lastErrorLock.withLock { $0 = mapped }
        // SinkError.authenticationRequired reads "requires a password"; say what is really wanted.
        if case AirPlayError.pairingRequired(.onScreenCode) = error {
            return AirPlaySink.pendingPairingKind(deviceID: device.id) == .onScreenCode
                ? "Enter the code shown on \(device.name)."
                : "\(device.name) needs to be paired: it will show a code to enter here."
        }
        return (mapped as? LocalizedError)?.errorDescription ?? "\(mapped)"
    }

    // MARK: - Extras (diagnostics)

    /// Full counters of the current stream, if any.
    public var streamStatistics: AirPlayStreamStatistics? {
        sessionLock.withLock { $0 }?.streamer.statistics
    }

    /// Facts negotiated with the receiver (server, Audio-Latency, Apple-Response check, codec).
    public var sessionNotes: [String] {
        guard let s = sessionLock.withLock({ $0 }) else { return [] }
        return s.negotiated.notes + ["codec \(s.negotiated.encoder.name)"]
    }

    /// Withholds the next `count` audio packets from the network (kept in the resend history) to
    /// exercise the receiver's retransmission requests. Diagnostics only.
    public func simulatePacketLoss(count: Int) {
        sessionLock.withLock { $0 }?.streamer.simulatePacketLoss(count)
    }

    /// Recent packets with their intended audible times (diagnostics / probe evidence).
    public func recentPackets() -> [AirPlayPacketRecord] {
        sessionLock.withLock { $0 }?.streamer.packetRecords() ?? []
    }

    /// Recent sync packets (what each one asserted).
    public func recentSyncPackets() -> [AirPlaySyncRecord] {
        sessionLock.withLock { $0 }?.streamer.syncRecords() ?? []
    }

    /// Recent timing requests from the receiver (its clock vs our receive time).
    public func recentTimingRequests() -> [AirPlayTimingRequestRecord] {
        sessionLock.withLock { $0 }?.streamer.timingRecords() ?? []
    }

    /// Keep-alives (RAOP OPTIONS / AirPlay 2 POST /feedback) answered and failed, last/max RTT.
    public var keepAliveStatistics: (ok: Int, failed: Int, lastRTT: Double, maxRTT: Double) { keepAliveStats.withLock { $0 } }

    /// AirPlay 2: GET /info keys and the SETUP replies of the current session (diagnostics).
    public var airPlay2Details: [String] {
        guard let c = sessionLock.withLock({ $0 })?.control as? AirPlay2ControlSession else { return [] }
        var out = c.setupReplies
        let info = c.info
        if !info.isEmpty {
            let keys = ["statusFlags", "model", "sourceVersion", "protocolVersion", "initialVolume", "volumeControlType", "keepAliveSendStatsAsBody"]
            out.insert("info: " + keys.compactMap { k in info[k].map { "\(k)=\(AirPlay2ControlSession.describe($0))" } }.joined(separator: ", "), at: 0)
        }
        out.append("event channel requests: \(c.eventCount) \(c.eventSummary)")
        return out
    }

    /// SET_PARAMETER volume requests sent so far (rate limiting evidence).
    public var volumeCommandsSent: Int { volumeCounter.withLock { $0 } }

    /// Intended audible host time of an RTP timestamp sent recently, if known.
    public func intendedAudibleTime(rtp: UInt32) -> Double? {
        sessionLock.withLock { $0 }?.streamer.intendedAudibleTime(rtp: rtp)
    }

    // MARK: - Lifecycle (lifecycleQueue)

    private func setState(_ s: SinkState) {
        let changed = stateLock.withLock { old -> Bool in
            if old == s { return false }
            old = s
            return true
        }
        if changed {
            Log.info("airplay", "\(device.name): \(s)")
            onStateChange?(s)
        }
    }

    private func startOnQueue(context: PlaybackContext) throws {
        if sessionLock.withLock({ $0 }) != nil { teardownOnQueue(polite: true) }
        self.context = context
        userStopped = false
        generation += 1
        lastErrorLock.withLock { $0 = nil }
        setState(.connecting)
        do {
            try connectOnQueue(generation: generation, reconnecting: false)
            setState(.playing)
        } catch {
            teardownOnQueue(polite: false)
            if case AirPlayError.cancelled = error {
                setState(.idle)
                throw error
            }
            if case AirPlayError.passwordRequired = error { pairingLock.withLock { $0.requested = .password } }
            if case AirPlayError.pairingRequired(let kind) = error {
                pairingLock.withLock { $0.requested = kind }
                Log.info("airplay", "\(device.name): needs \(kind == .password ? "its password" : "the code it shows")")
            }
            Log.warn("airplay", "\(device.name): start failed: \(error)")
            setState(.failed(recordFailure(error)))
            throw Self.sinkError(for: error)
        }
    }

    /// Addresses to try, best first. A receiver on this Mac is reached over loopback only: every
    /// RAOP receiver listens on the wildcard address, and loopback is never subject to the
    /// application firewall (which, in stealth mode, silently drops SYNs to this Mac's LAN
    /// addresses while the receiver's port is closed — 5 s per address per attempt). Otherwise
    /// the resolved addresses ranked by `Net.rankForStreaming`: wired paths first (a receiver
    /// seen on Ethernet and on Wi-Fi is streamed to — and timed — over the cable), then the last
    /// address that worked, IPv4 before IPv6.
    private func candidateAddresses(port: Int) throws -> [(address: SocketAddress, path: Net.PathKind, interface: String?)] {
        if device.isThisMac { return SocketAddress.loopback(port: port).map { ($0, .loopback, "lo0") } }
        let list = try SocketAddress.resolve(host: device.hostName, port: port)
        return Net.rankForStreaming(list, preferred: lastGoodAddress)
    }

    private func connectOnQueue(generation gen: Int, reconnecting: Bool) throws {
        guard let context else { throw AirPlayError.protocolError("no playback context") }
        let started = HostClock.now()
        let dialect = try AirPlayProtocolSelector.dialect(for: device, options: options)
        let port = dialect == .airPlay2 ? device.airPlay2ControlPort : device.port
        var pending: PendingPairing?
        let control: AirPlayControlSession
        let pairingState = pairingLock.withLock { p -> PairingState in
            p.dialect = dialect == .airPlay2 ? "AirPlay 2" : "RAOP"
            return p
        }
        switch dialect {
        case .classic:
            control = AirPlayProtocolSelector.makeClassicSession(for: device, password: password, options: options)
        case .airPlay2:
            // Unattended attempt, never paired, and the receiver advertises that it wants a code:
            // nothing a connection could achieve — answer at once instead of after a round trip.
            if (!pairingState.allowsPrompt || reconnecting) && AirPlayPairingRegistry.peek(device.id) == nil
                && pairingState.store.receiver(deviceID: device.id) == nil
                && device.airPlay2Pairing == .onScreenCode && !options.forceTransientPairingAttempt {
                pairingLock.withLock { p in
                    p.log = ["not paired yet and this attempt may not show a code: not connecting"]
                    p.method = ""
                }
                throw AirPlayError.pairingRequired(.onScreenCode)
            }
            pending = AirPlayPairingRegistry.take(device.id)
            if let pending {
                // The code belongs to the connection on which the receiver showed it — never to
                // anything else (a stale code would count as a failed pairing attempt).
                let code = pairingLock.withLock { p -> String? in
                    let c = p.code
                    p.code = nil
                    return c
                }
                if let code, !code.isEmpty { pending.submit(code: code) }
            } else if pairingState.code != nil {
                pairingLock.withLock { $0.code = nil }
                Log.info("airplay", "\(device.name): no connection is waiting for a pairing code; the entered code is not used")
            }
            let ctx = AirPlay2PairingContext(store: pairingState.store, password: password,
                                             allowCodePrompt: pairingState.allowsPrompt && !reconnecting,
                                             forceTransientAttempt: options.forceTransientPairingAttempt,
                                             codeTimeout: pairingState.codeTimeout)
            control = AirPlay2ControlSession(device: device, options: options, pairing: ctx, resuming: pending)
        }
        inFlightLock.withLock { $0 = control }
        defer {
            inFlightLock.withLock { $0 = nil }
            if let s = control as? AirPlay2ControlSession {
                pairingLock.withLock { p in
                    p.log = s.pairing.log
                    p.method = s.pairing.method
                    p.transientOutcome = s.pairing.transientOutcome
                }
            }
        }
        if userStopped { pending?.close(); throw AirPlayError.cancelled }
        let tcp: TCPByteStream, address: SocketAddress
        if let pending {
            tcp = pending.stream
            address = pending.address
            pairingLock.withLock { $0.path = "\(address) (pairing connection)" }
        } else {
            let ranked = try candidateAddresses(port: port)
            var attempts: [ConnectAttempt] = []
            var policyRetries = 0
            let fd: Int32
            do {
                // IPv4 gets a head start: every Apple-receiver session that streamed went over IPv4;
                // the one that connected over IPv6 link-local (the IPv4 SYN was slow while the
                // receiver woke) stalled at stream SETUP. Same path class only.
                let v4 = ranked.filter { !$0.address.isIPv6 && $0.path == ranked.first?.path }.map(\.address)
                if !v4.isEmpty && v4.count < ranked.count, let won = try? Net.connectFirstRidingOutPolicy(
                    v4, timeout: min(options.connectTimeout, AirPlayTuning.ipv4HeadStart), grace: AirPlayTuning.localNetworkPolicyGrace,
                    isCancelled: { control.isAborted }, attempts: &attempts, retries: &policyRetries) {
                    (fd, address) = won
                } else {
                    if control.isAborted { throw AirPlayError.cancelled }
                    (fd, address) = try Net.connectFirstRidingOutPolicy(ranked.map(\.address), timeout: options.connectTimeout,
                                                                        grace: AirPlayTuning.localNetworkPolicyGrace,
                                                                        isCancelled: { control.isAborted },
                                                                        attempts: &attempts, retries: &policyRetries)
                }
                let chosen = ranked.first { $0.address.sameEndpoint(address) }
                let path = "\(address) via \(chosen?.interface ?? "?") (\(chosen?.path.description ?? "?"))"
                pairingLock.withLock { p in
                    p.path = path
                    p.pathKind = chosen.map { AirPlayNetworkPath($0.path) }
                }
                Log.info("airplay", String(format: "%@: TCP connected in %.0f ms%@, %@ — candidates %@ — %@", device.name,
                                           (HostClock.now() - started) * 1000,
                                           policyRetries > 0 ? " (after \(policyRetries) instant 'No route to host' round(s))" : "", path,
                                           ranked.map { "\($0.address)[\($0.interface ?? "?") \($0.path)]" }.joined(separator: ", "),
                                           attempts.map(\.description).joined(separator: "; ")))
            } catch {
                Log.warn("airplay", String(format: "%@: no connection after %.0f ms — %@", device.name, (HostClock.now() - started) * 1000,
                                           attempts.map(\.description).joined(separator: "; ")))
                throw error
            }
            tcp = TCPByteStream(connectedFD: fd)
        }
        let streamer: RTPStreamer
        do { streamer = try RTPStreamer(family: address.family) } catch { tcp.abort(); throw error }
        streamer.startServing()
        func recordDiagnostics(_ error: Error?) {
            var d = AirPlayConnectDiagnostics(startedAt: started)
            d.succeeded = error == nil
            d.error = error.map { "\($0)" }
            if let s = control as? AirPlay2ControlSession {
                d.setupSessionSentAt = s.setupSessionSentAt
                d.setupSessionAnsweredAt = s.setupSessionAnsweredAt
            }
            d.timingRequestTimes = streamer.timingRecords().map(\.receivedAt)
            // Receivers appear to answer the session SETUP once their NTP sync with us converged
            // (Apple TV: 7 exchanges in 2.8 s; Mac: 1 exchange, ~15 ms) — log the evidence.
            if let sent = d.setupSessionSentAt {
                let first = d.timingRequestTimes.first { $0 >= sent }.map { String(format: "%.0f ms", ($0 - sent) * 1000) } ?? "none"
                Log.info("airplay", String(format: "%@: session SETUP %@; receiver timing requests while waiting: %d (first after %@), %d in the whole attempt",
                                           device.name, d.setupSessionSeconds.map { String(format: "answered after %.0f ms", $0 * 1000) } ?? "not answered",
                                           d.timingRequestsDuringSetup, first, d.timingRequestTimes.count))
            }
            let snapshot = d
            connectDiagLock.withLock { $0 = snapshot }
        }
        let firstSeq = UInt16.random(in: 0...UInt16.max)
        let firstRTP = options.initialRTPTime ?? UInt32.random(in: 0...UInt32.max)
        do {
            let negotiated = try control.connect(stream: tcp, localControlPort: streamer.controlPort,
                                                 localTimingPort: streamer.timingPort,
                                                 firstSequence: firstSeq, firstRTPTime: firstRTP)
            pairingLock.withLock { $0.requested = nil }
            recordDiagnostics(nil)
            audioLatencyLock.withLock { $0 = negotiated.audioLatencyFrames }
            // Volume before any audio, so the speaker never starts at its default level.
            try control.setVolume(AirPlayVolume.airplayDB(fromSlider: volume))
            volumeCounter.withLock { $0 += 1 }
            commandQueue.async { [weak self] in self?.lastVolumeSentAt = HostClock.now() }
            if !streamer.waitForFirstTimingRequest(timeout: 1.0) {
                Log.warn("airplay", "\(device.name): no timing request yet; starting anyway")
            }
            try streamer.beginStreaming(
                negotiated, context: context, profile: timingProfile,
                syncOffset: { [weak self] in self?.syncOffset ?? 0 },
                flush: { [weak control] seq, rtp in
                    guard let control else { throw AirPlayError.connectionClosed("session gone") }
                    try control.flush(nextSequence: seq, nextRTPTime: rtp)
                },
                failure: { [weak self] reason in self?.handleFailure(generation: gen, reason: reason) })
            let session = ActiveSession(control: control, streamer: streamer, negotiated: negotiated, generation: gen,
                                        peerAddress: negotiated.receiverAddress.ipString)
            sessionLock.withLock { $0 = session }
            lastGoodAddress = address
            Log.info("airplay", String(format: "%@: streaming to %@ %.0f ms after the connect began — %@", device.name, "\(address)",
                                       (HostClock.now() - started) * 1000, negotiated.notes.joined(separator: ", ")))
            startKeepAlive(generation: gen)
        } catch {
            recordDiagnostics(error)
            streamer.shutdown()
            control.teardown()
            throw error
        }
    }

    private func teardownOnQueue(polite: Bool) {
        let session = sessionLock.withLock { s -> ActiveSession? in
            let old = s
            s = nil
            return old
        }
        commandQueue.sync {
            keepAliveTimer?.cancel()
            keepAliveTimer = nil
        }
        guard let session else { return }
        session.streamer.shutdown()
        if polite, session.control.isAlive {
            // Stop what is buffered right away, then end the session.
            let next = session.streamer.resumePoint
            try? session.control.flush(nextSequence: next.sequence, nextRTPTime: next.rtpTime)
        }
        session.control.teardown()
    }

    private func handleFailure(generation gen: Int, reason: String) {
        lifecycleQueue.async { [self] in
            guard gen == generation, !userStopped else { return }
            Log.warn("airplay", "\(device.name): \(reason)")
            teardownOnQueue(polite: false)
            lastReconnectError = nil
            reconnect(generation: gen, attempt: 1, reason: reason)
        }
    }

    private func reconnect(generation gen: Int, attempt: Int, reason: String) {
        guard gen == generation, !userStopped else { return }
        guard attempt <= options.maxReconnectAttempts else {
            setState(.failed(recordFailure(lastReconnectError ?? SinkError.unreachable(reason))))
            return
        }
        setState(.connecting)
        let backoff = pow(2.0, Double(attempt - 1))
        lifecycleQueue.asyncAfter(deadline: .now() + backoff) { [self] in
            guard gen == generation, !userStopped else { return }
            Log.info("airplay", "\(device.name): reconnect attempt \(attempt)/\(options.maxReconnectAttempts) (after \(reason))")
            do {
                try connectOnQueue(generation: gen, reconnecting: true)
                lastReconnectError = nil
                setState(.playing)
            } catch {
                Log.warn("airplay", "\(device.name): reconnect attempt \(attempt) failed: \(error)")
                teardownOnQueue(polite: false)
                if case AirPlayError.pairingRequired(let kind) = error { pairingLock.withLock { $0.requested = kind } }
                switch error {
                case AirPlayError.passwordRequired, AirPlayError.authenticationFailed,
                     AirPlayError.unsupportedDevice, AirPlayError.cancelled,
                     AirPlayError.pairingRequired, AirPlayError.pairingRefused, AirPlayError.pairingBlocked:
                    setState(.failed(recordFailure(error)))
                default:
                    lastReconnectError = error
                    reconnect(generation: gen, attempt: attempt + 1, reason: "\(error)")
                }
            }
        }
    }

    // MARK: - Volume & keep-alive (commandQueue)

    private func pumpVolume() {
        guard volumeDirty, let session = sessionLock.withLock({ $0 }) else { return }
        let since = HostClock.now() - lastVolumeSentAt
        if since < AirPlayTuning.volumeUpdateInterval {
            if !volumeTimerArmed {
                volumeTimerArmed = true
                commandQueue.asyncAfter(deadline: .now() + (AirPlayTuning.volumeUpdateInterval - since)) { [weak self] in
                    self?.volumeTimerArmed = false
                    self?.pumpVolume()
                }
            }
            return
        }
        volumeDirty = false
        lastVolumeSentAt = HostClock.now()
        let db = AirPlayVolume.airplayDB(fromSlider: volume)
        do {
            try session.control.setVolume(db)
            volumeCounter.withLock { $0 += 1 }
        } catch {
            Log.warn("airplay", "\(device.name): volume update failed: \(error)")
        }
    }

    private func startKeepAlive(generation gen: Int) {
        commandQueue.sync {
            keepAliveTimer?.cancel()
            lastKeepAliveAt = HostClock.now()
            let timer = DispatchSource.makeTimerSource(queue: commandQueue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.keepAliveTick(generation: gen) }
            keepAliveTimer = timer
            timer.resume()
        }
    }

    private func keepAliveTick(generation gen: Int) {
        guard let session = sessionLock.withLock({ $0 }), session.generation == gen else { return }
        if !session.control.isAlive {
            handleFailure(generation: gen, reason: "speaker closed the connection")
            return
        }
        let now = HostClock.now()
        if now - lastKeepAliveAt >= session.control.keepAliveInterval {
            lastKeepAliveAt = now
            do {
                let rtt = try session.control.keepAlive()
                keepAliveStats.withLock { $0.ok += 1; $0.lastRTT = rtt; $0.maxRTT = max($0.maxRTT, rtt) }
            } catch {
                keepAliveStats.withLock { $0.failed += 1 }
                handleFailure(generation: gen, reason: "keep-alive failed: \(error)")
            }
        }
    }
}
