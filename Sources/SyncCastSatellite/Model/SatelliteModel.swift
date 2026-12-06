import AppKit
import Foundation
import LocalOutputKit
import Observation
import ReceiverKit
import SyncCastCore
import SystemConfiguration

/// What the model is built from. The app uses `live(...)`; the self-test swaps in a safe device
/// list, silent output and its own receiver identity; snapshots use `preview(...)` (nothing real
/// is started).
struct SatelliteEnvironment {
    var defaults: UserDefaults
    var secrets: SecretStore
    var deviceProvider: DeviceProvider
    var makeSink: (OutputDevice) -> AudioSink = { LocalOutputSink(device: $0) }
    /// Self-test safety: real output devices play at volume 0.
    var forceSilentOutput = false
    /// Receiver device id (12 hex digits); nil = derived from this Mac (ReceiverKit default).
    var deviceID: String?
    var computerName: () -> String = SatelliteEnvironment.systemComputerName
    /// false: snapshots — no receiver, no browsing, no devices are touched.
    var live = true
    var outputStartTimeout: Double = 6
    /// Seconds without Bonjour confirmation before "not visible on the network" is shown.
    var advertiseTimeout: Double = 10

    static func systemComputerName() -> String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
    }

    @MainActor
    static func live(defaults: UserDefaults = .standard) -> SatelliteEnvironment {
        SatelliteEnvironment(defaults: defaults, secrets: KeychainSecretStore(), deviceProvider: CoreAudioDeviceProvider())
    }

    @MainActor
    static func preview(defaults: UserDefaults, devices: [OutputDevice]) -> SatelliteEnvironment {
        var env = SatelliteEnvironment(defaults: defaults, secrets: InMemorySecretStore(), deviceProvider: StaticDeviceProvider(devices))
        env.live = false
        env.computerName = { "Mac mini" }
        return env
    }
}

/// The output's lock to the timeline, as the UI shows it.
struct SyncLock: Equatable {
    var isLocked: Bool
    var meanAbsErrorSeconds: Double
    var ratePPM: Double
}

/// A problem worth interrupting the calm UI for. `kind` decides the actions the views offer.
struct SatelliteProblem: Identifiable, Equatable {
    enum Kind: String {
        case receiverFailed, portInUse, localNetwork, noClock, noOutput, outputFailed, notAdvertised
    }
    enum Severity { case warning, danger }
    var kind: Kind
    var severity: Severity
    var title: String
    var message: String
    var id: String { kind.rawValue }
}

/// The Satellite app model: one AirPlay (RAOP) receiver that plays every session on the chosen
/// output, plus the settings, status and problems the UI shows. Main-actor; the receiver and the
/// output sinks do their real work on their own threads.
///
/// **Volume policy** (one slider, two writers, no fighting): the slider is the speaker's volume.
/// A sender's volume request moves it unless (a) the user is dragging it or let go less than
/// `userHoldSeconds` ago, or (b) the request merely repeats the sender's previous value after the
/// user changed the slider locally (classic AirPlay has no way to tell the sender about local
/// changes, so a re-sent stale value must not undo them). Any *new* value from the sender wins —
/// last deliberate change wins on either side. The first request of a session always applies.
@MainActor
@Observable
final class SatelliteModel {
    enum ReceiverPhase: Equatable {
        case stopped
        case starting
        case running
        case failed(String)
    }

    enum PlaybackPhase: Equatable { case connecting, playing, paused }

    enum VolumeOrigin: Equatable { case local, sender }

    struct Session: Equatable {
        var senderName: String
        var product: String?
        var address: String
        var rawName: String
        var startedAt: Date
        var serial: Int
    }

    struct Track: Equatable {
        var title: String?
        var artist: String?
        var album: String?
        var artworkData: Data?
        var artwork: NSImage?

        var hasText: Bool { [title, artist, album].contains { !($0 ?? "").isEmpty } }
        var subtitle: String? {
            let parts = [artist, album].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " — ")
        }
    }

    static let userHoldSeconds = 1.0

    let settings: SatelliteSettings
    let remote: RemoteController
    @ObservationIgnored let environment: SatelliteEnvironment
    @ObservationIgnored let output: OutputController
    @ObservationIgnored private(set) var receiver: RAOPReceiver?
    @ObservationIgnored private let network = RAOPNetworkMonitor()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var receiverOp: Task<Void, Never>?
    @ObservationIgnored private var receiverStartedAt = 0.0
    @ObservationIgnored private var sessionStartedAt = 0.0
    @ObservationIgnored private var appliedConfig: ReceiverSignature?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var loggedProblems: [String] = []
    @ObservationIgnored private lazy var localDeviceID: String = environment.deviceID?.uppercased()
        ?? RAOPReceiver(configuration: ReceiverConfiguration(name: "probe")) { ProxySink(controller: self.output, shared: self.output.shared) }.deviceIDString

    // Volume policy state.
    @ObservationIgnored private(set) var lastSenderVolume: Float?
    @ObservationIgnored private var localChangeSinceSender = false
    @ObservationIgnored private var userHoldUntil = 0.0

    // Counters (diagnostics and the self-test).
    @ObservationIgnored private(set) var senderVolumeEvents = 0
    @ObservationIgnored private(set) var ignoredSenderVolumes = 0
    @ObservationIgnored private(set) var sessionStarts = 0
    @ObservationIgnored private(set) var sessionEnds = 0
    @ObservationIgnored private(set) var receiverStarts = 0

    // MARK: Observable state

    var receiverPhase: ReceiverPhase = .stopped
    /// The name we asked Bonjour to advertise (after automatic collision avoidance).
    var advertisedName = ""
    /// The configured name that collided and was changed automatically, if any.
    var autoRenamedFrom: String?
    var isAdvertised = false
    /// The speaker name mDNSResponder actually registered (`RAOPReceiver.onServiceNameChange`);
    /// differs from `advertisedName` after it renamed us on a conflict ("Kitchen (2)").
    var registeredName: String?
    var advertisementOverdue = false
    var port: UInt16 = 0
    var deviceID = ""
    var session: Session?
    var playback: PlaybackPhase = .connecting
    var track = Track()
    var localNetwork: LocalNetworkAccess = .unknown
    var clockMissing = false
    /// Other speakers on the network that senders will list under our name.
    var nameConflicts: [String] = []
    /// Name/password/policy/port changes waiting for the current session to end.
    var pendingRestart = false
    var outputStatus = OutputController.Status()
    var pickerDevices: [OutputDevice] = []
    var volume: Float
    var isAdjustingVolume = false
    var lastVolumeOrigin: VolumeOrigin = .local
    var trimMs: Int
    var receiverStatistics = "idle"
    var sinkStatistics = "idle"
    var lock: SyncLock?
    var loginItem: LoginItem.State = .off
    var loginItemError: String?

    init(environment: SatelliteEnvironment) {
        self.environment = environment
        settings = SatelliteSettings(defaults: environment.defaults)
        remote = RemoteController(secrets: environment.secrets, settings: settings, live: environment.live)
        output = OutputController(provider: environment.deviceProvider, makeSink: environment.makeSink)
        volume = settings.volume
        trimMs = settings.syncTrimMs
        output.startTimeout = environment.outputStartTimeout
        output.forceSilent = environment.forceSilentOutput
        output.volume = settings.volume
        output.syncOffset = Double(settings.syncTrimMs) / 1000
        output.includeVirtual = settings.showVirtualDevices
        output.selection = settings.output
        output.onChange = { [weak self] in self?.outputChanged() }
        network.onChange = { [weak self] in self?.networkChanged() }
        loginItem = LoginItem.state()
    }

    var secrets: SecretStore { environment.secrets }

    // MARK: Names

    var computerName: String { environment.computerName() }
    /// What the user asked for (custom name or the computer name).
    var configuredName: String { settings.customName ?? computerName }

    var currentPassword: String? {
        guard settings.requirePassword, let pw = secrets.secret(SecretAccount.receiverPassword), !pw.isEmpty else { return nil }
        return pw
    }

    var hasPassword: Bool { currentPassword != nil }

    /// Other receivers whose display name equals `name` (case-insensitive).
    func otherSpeakers(named name: String) -> [String] {
        let own = localDeviceID.uppercased()
        return network.instances.filter { instance in
            let parts = RAOPNetworkMonitor.split(instance)
            return parts.name.caseInsensitiveCompare(name) == .orderedSame && parts.id.uppercased() != own
        }
    }

    /// The name to advertise. A custom name is used as typed (a collision is only reported); the
    /// default computer name gets " (SyncCast)" appended when another speaker already uses it.
    func resolveAdvertisedName() -> (name: String, autoRenamedFrom: String?) {
        let base = configuredName
        guard settings.customName == nil, !otherSpeakers(named: base).isEmpty else { return (base, nil) }
        var candidate = "\(base) (SyncCast)"
        var n = 2
        while !otherSpeakers(named: candidate).isEmpty, n < 20 {
            candidate = "\(base) (SyncCast \(n))"
            n += 1
        }
        return (candidate, base)
    }

    /// The name actually registered with Bonjour, if it differs from the requested one
    /// (mDNSResponder appends " (2)" when the full service name is taken, e.g. by a second copy).
    /// Straight from the registration callback — no browse involved.
    var registeredNameIfDifferent: String? {
        guard receiver != nil, let name = registeredName, name != advertisedName else { return nil }
        return name
    }

    // MARK: Lifecycle

    func start() {
        guard environment.live, !started else { return }
        started = true
        output.start()
        network.start()
        localNetwork = network.access
        remote.ownSpeakerID = localDeviceID
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        enqueueReceiverOp { [weak self] in
            // Give the browse a moment so a colliding default name is avoided from the start.
            let deadline = HostClock.now() + 2
            while let self, !self.network.isSettled, HostClock.now() < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            await self?.startReceiverNow()
        }
    }

    /// Clean quit: stops advertising, ends the session politely, releases the output device.
    func shutdown() async {
        timer?.invalidate()
        timer = nil
        let previous = receiverOp
        receiverOp = nil
        await previous?.value
        await stopReceiverNow()
        await output.shutdown()
        network.stop()
        remote.shutdown()
        started = false
        Log.info("app", "shut down")
    }

    func restartReceiver() {
        enqueueReceiverOp { [weak self] in
            await self?.stopReceiverNow()
            await self?.startReceiverNow()
        }
    }

    /// Waits until queued receiver restarts have finished (tests).
    func waitForReceiverOps() async {
        while let op = receiverOp {
            await op.value
            if receiverOp == op { break }
        }
    }

    private func enqueueReceiverOp(_ op: @escaping @MainActor () async -> Void) {
        let previous = receiverOp
        receiverOp = Task { @MainActor in
            await previous?.value
            await op()
        }
    }

    private struct ReceiverSignature: Equatable {
        var name: String
        /// A custom name is advertised as typed; the default one may be adjusted for collisions.
        var isCustomName: Bool
        var password: String?
        var allowTakeover: Bool
        var port: UInt16
    }

    private var desiredSignature: ReceiverSignature {
        ReceiverSignature(name: configuredName, isCustomName: settings.customName != nil, password: currentPassword, allowTakeover: settings.allowTakeover, port: settings.port)
    }

    private func startReceiverNow() async {
        guard environment.live, receiver == nil else { return }
        receiverPhase = .starting
        let signature = desiredSignature
        let (name, autoFrom) = resolveAdvertisedName()
        var ports: [UInt16] = []
        if signature.port != 0 {
            ports = [signature.port]
        } else {
            if settings.lastBoundPort != 0 { ports.append(settings.lastBoundPort) }
            ports.append(0)
        }
        for (index, port) in ports.enumerated() {
            var config = ReceiverConfiguration(name: name, port: port, password: signature.password, deviceID: environment.deviceID)
            config.sessionPolicy = signature.allowTakeover ? .preempt : .refuseWhileBusy
            let output = self.output
            let shared = output.shared
            let r = RAOPReceiver(configuration: config) { ProxySink(controller: output, shared: shared) }
            r.onSessionChange = { [weak self, weak r] s in
                MainActor.assumeIsolated {
                    guard let self, let r, self.receiver === r else { return }
                    self.sessionChanged(s)
                }
            }
            r.onTrackInfoChange = { [weak self, weak r] t in
                MainActor.assumeIsolated {
                    guard let self, let r, self.receiver === r else { return }
                    self.trackChanged(t)
                }
            }
            r.onVolumeChange = { [weak self, weak r] v in
                MainActor.assumeIsolated {
                    guard let self, let r, self.receiver === r else { return }
                    self.senderVolumeChanged(v)
                }
            }
            r.onServiceNameChange = { [weak self, weak r] serviceName in
                MainActor.assumeIsolated {
                    guard let self, let r, self.receiver === r else { return }
                    let shown = serviceName.firstIndex(of: "@").map { String(serviceName[serviceName.index(after: $0)...]) } ?? serviceName
                    if shown != self.registeredName {
                        self.registeredName = shown
                        Log.info("app", "Bonjour registered \"\(serviceName)\"")
                    }
                }
            }
            // Assign before start: callbacks are delivered on the main queue, after this returns.
            registeredName = nil
            receiver = r
            do {
                try await Self.offMain { try r.start() }
            } catch {
                receiver = nil
                let text = String(describing: error)
                if index < ports.count - 1 {
                    Log.warn("app", "port \(port) unavailable (\(text)); trying an automatic port")
                    continue
                }
                Log.error("app", "receiver failed to start: \(text)")
                receiverPhase = .failed(Self.friendlyStartError(text, port: port))
                appliedConfig = signature
                return
            }
            self.port = r.port
            settings.lastBoundPort = r.port
            deviceID = r.deviceIDString
            advertisedName = name
            autoRenamedFrom = autoFrom
            receiverStartedAt = HostClock.now()
            isAdvertised = r.isAdvertised
            advertisementOverdue = false
            receiverPhase = .running
            receiverStarts += 1
            appliedConfig = signature
            pendingRestart = false
            Log.info("app", "speaker \"\(name)\" on port \(r.port)\(autoFrom.map { " (renamed from \"\($0)\": name taken)" } ?? "")"
                     + "\(signature.password != nil ? ", password protected" : "")")
            updateNameConflicts()
            return
        }
    }

    private func stopReceiverNow() async {
        guard let r = receiver else {
            if case .failed = receiverPhase { receiverPhase = .stopped }
            return
        }
        receiver = nil
        registeredName = nil
        await Self.offMain { r.stop() }
        if session != nil {
            sessionEnds += 1
            endSessionState()
        }
        isAdvertised = false
        receiverPhase = .stopped
    }

    private static func friendlyStartError(_ raw: String, port: UInt16) -> String {
        if raw.contains("Address already in use") {
            return "Port \(port) is already used by another app."
        }
        if raw.contains("Permission denied") {
            return "macOS refused to open port \(port)."
        }
        return raw
    }

    nonisolated private static func offMain<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(with: Result { try work() }) }
        }
    }

    nonisolated private static func offMain(_ work: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { work(); cont.resume() }
        }
    }

    // MARK: Settings that re-advertise

    /// Applies name/password/policy/port changes: now when idle, after the session otherwise
    /// (or now if `force`). Changing them restarts the receiver, which ends any session.
    func applyReceiverSettings(force: Bool = false) {
        guard environment.live, started else { return }
        guard desiredSignature != appliedConfig else {
            pendingRestart = false
            return
        }
        if session != nil && !force {
            pendingRestart = true
            Log.info("app", "receiver settings changed; applying when the current session ends")
            return
        }
        pendingRestart = false
        restartReceiver()
    }

    func setName(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let custom: String? = (name.isEmpty || name == computerName) ? nil : String(name.prefix(60))
        guard custom != settings.customName else { return }
        settings.customName = custom
        applyReceiverSettings()
    }

    func setPassword(enabled: Bool, password: String?) {
        if let password { secrets.setSecret(password.isEmpty ? nil : password, for: SecretAccount.receiverPassword) }
        settings.requirePassword = enabled && !(secrets.secret(SecretAccount.receiverPassword) ?? "").isEmpty
        applyReceiverSettings()
    }

    func setAllowTakeover(_ allow: Bool) {
        settings.allowTakeover = allow
        applyReceiverSettings()
    }

    func setPortSetting(_ port: UInt16) {
        settings.port = port
        applyReceiverSettings()
    }

    // MARK: Session events

    private func sessionChanged(_ s: ReceiverSession?) {
        if let s {
            sessionStarts += 1
            let d = SenderNaming.describe(senderName: s.senderName, address: s.senderAddress)
            let serial = sessionStarts
            session = Session(senderName: d.name, product: d.product, address: s.senderAddress, rawName: s.senderName,
                              startedAt: Date(), serial: serial)
            sessionStartedAt = HostClock.now()
            playback = .connecting
            clockMissing = false
            Log.info("app", "receiving from \(d.name) (\(s.senderName) @ \(s.senderAddress))")
            if d.product != nil || s.senderName == s.senderAddress {
                Task { [weak self] in
                    guard let host = await SenderNaming.resolveHostName(s.senderAddress) else { return }
                    guard let self, self.session?.serial == serial else { return }
                    let better = SenderNaming.describe(senderName: s.senderName, address: s.senderAddress, hostName: host)
                    self.session?.senderName = better.name
                }
            }
        } else {
            guard session != nil else { return }
            sessionEnds += 1
            Log.info("app", "session from \(session?.senderName ?? "?") ended")
            endSessionState()
            if pendingRestart { applyReceiverSettings() }
        }
    }

    private func endSessionState() {
        session = nil
        track = Track()
        clockMissing = false
        playback = .connecting
        lastSenderVolume = nil
        localChangeSinceSender = false
    }

    private func trackChanged(_ t: TrackInfo) {
        var new = Track(title: t.title, artist: t.artist, album: t.album, artworkData: t.artwork, artwork: nil)
        if let data = t.artwork {
            new.artwork = (data == track.artworkData) ? track.artwork : NSImage(data: data)
        }
        if new != track { track = new }
    }

    // MARK: Volume

    /// The user moved the slider (or a menu/keyboard control).
    func setVolume(_ value: Float) {
        let v = min(max(value, 0), 1)
        applyVolume(v, origin: .local)
        localChangeSinceSender = true
        userHoldUntil = HostClock.now() + Self.userHoldSeconds
    }

    func setVolumeAdjusting(_ adjusting: Bool) {
        isAdjustingVolume = adjusting
        if !adjusting { userHoldUntil = HostClock.now() + Self.userHoldSeconds }
    }

    /// `RAOPReceiver.onVolumeChange` (main queue).
    func senderVolumeChanged(_ value: Float) {
        senderVolumeEvents += 1
        let previous = lastSenderVolume
        lastSenderVolume = value
        if isAdjustingVolume || HostClock.now() < userHoldUntil {
            ignoredSenderVolumes += 1
            Log.info("app", String(format: "sender volume %.2f ignored: the slider is being adjusted here", value))
            return
        }
        if let previous, abs(previous - value) < 0.001, localChangeSinceSender {
            ignoredSenderVolumes += 1
            Log.info("app", String(format: "sender volume %.2f ignored: repeats its previous request after a local change", value))
            return
        }
        applyVolume(value, origin: .sender)
        localChangeSinceSender = false
    }

    private func applyVolume(_ v: Float, origin: VolumeOrigin) {
        if volume != v { volume = v }
        lastVolumeOrigin = origin
        output.volume = v
        settings.volume = v
    }

    // MARK: Output

    func selectOutput(_ selection: OutputSelection) {
        settings.output = selection
        output.selection = selection
    }

    func setShowVirtualDevices(_ show: Bool) {
        settings.showVirtualDevices = show
        output.includeVirtual = show
    }

    func setTrim(ms: Int) {
        let clamped = min(max(ms, SatelliteSettings.trimRangeMs.lowerBound), SatelliteSettings.trimRangeMs.upperBound)
        trimMs = clamped
        settings.syncTrimMs = clamped
        output.syncOffset = Double(clamped) / 1000
    }

    private func outputChanged() {
        if outputStatus != output.status { outputStatus = output.status }
        let picker = output.pickerDevices
        if picker != pickerDevices { pickerDevices = picker }
    }

    // MARK: Network / periodic

    private func networkChanged() {
        if localNetwork != network.access { localNetwork = network.access }
        updateNameConflicts()
    }

    private func updateNameConflicts() {
        let list = receiver == nil ? [] : otherSpeakers(named: advertisedName)
        if list != nameConflicts { nameConflicts = list }
    }

    private func tick() {
        guard let r = receiver else { return }
        let now = HostClock.now()
        let advertised = r.isAdvertised
        if advertised != isAdvertised {
            isAdvertised = advertised
            if !advertised { receiverStartedAt = now }   // lost (mDNSResponder restart): restart the grace period
            else { Log.info("app", "Bonjour confirmed \"\(advertisedName)\" after \(String(format: "%.1f", now - receiverStartedAt)) s") }
        }
        // Our own registration going through proves mDNS works for this process.
        if advertised && localNetwork == .unknown { localNetwork = .granted }
        let overdue = !advertised && now - receiverStartedAt > environment.advertiseTimeout
        if overdue != advertisementOverdue { advertisementOverdue = overdue }

        if session != nil, let st = r.streamStatistics {
            let phase: PlaybackPhase
            if st.packets == 0 { phase = .connecting } else if now - st.lastAudioTime > 2.0 { phase = .paused } else { phase = .playing }
            if phase != playback { playback = phase }
            let missing = now - sessionStartedAt > 5 && st.clockSamples == 0
            if missing != clockMissing {
                clockMissing = missing
                if missing { Log.warn("app", "no timing replies from \(session?.senderName ?? "the sender") after 5 s") }
            }
        }
        refreshStatistics()
        let ids = problems.map(\.id)
        if ids != loggedProblems {
            loggedProblems = ids
            Log.warn("app", ids.isEmpty ? "problems cleared" : "problems: " + problems.map { "\($0.title) — \($0.message)" }.joined(separator: " | "))
        }
    }

    func refreshStatistics() {
        guard environment.live else { return }
        let rs = receiver?.statistics ?? "idle"
        if rs != receiverStatistics { receiverStatistics = rs }
        output.refreshStatistics()
        let ss = output.shared.statistics
        if ss != sinkStatistics { sinkStatistics = ss }
        let l = output.lockStatus.map { SyncLock(isLocked: $0.isLocked, meanAbsErrorSeconds: $0.meanAbsErrorSeconds, ratePPM: $0.ratePPM) }
        if l != lock { lock = l }
    }

    // MARK: Login item

    func refreshLoginItem() { loginItem = LoginItem.state() }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            try LoginItem.setEnabled(on)
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
            Log.warn("app", "login item: \(error)")
        }
        refreshLoginItem()
    }

    // MARK: Problems

    var problems: [SatelliteProblem] {
        var list: [SatelliteProblem] = []
        if case .failed(let why) = receiverPhase {
            if why.hasPrefix("Port ") && settings.port != 0 {
                list.append(.init(kind: .portInUse, severity: .danger, title: "This Mac can't be a speaker right now",
                                  message: "\(why) Switch to an automatic port to fix it."))
            } else {
                list.append(.init(kind: .receiverFailed, severity: .danger, title: "This Mac can't be a speaker right now",
                                  message: why))
            }
        }
        if localNetwork == .denied {
            list.append(.init(kind: .localNetwork, severity: .danger, title: "Local Network access is off",
                              message: "Senders may not find this Mac, and audio can't play without it. Turn on SyncCast Satellite in System Settings › Privacy & Security › Local Network."))
        } else if clockMissing, let s = session {
            list.append(.init(kind: .noClock, severity: .danger, title: "No timing from \(s.senderName)",
                              message: "Audio is arriving, but the sender doesn't answer timing requests, so nothing can be scheduled. Usually Local Network access is off for SyncCast Satellite, or a firewall blocks UDP."))
        }
        switch outputStatus.phase {
        case .noDevice:
            list.append(.init(kind: .noOutput, severity: .danger, title: "No audio output",
                              message: "Connect speakers or headphones, or turn on virtual devices in Settings."))
        case .failed(let reason):
            let name = outputStatus.device?.name ?? "The output"
            list.append(.init(kind: .outputFailed, severity: .danger, title: "Can't play on \(name)",
                              message: "\(name) \(reason). Choose another output, or reconnect it."))
        default:
            break
        }
        if receiverPhase == .running && advertisementOverdue && localNetwork == .unknown {
            // Nothing from Bonjour at all: almost always the Local Network prompt is unanswered.
            list.append(.init(kind: .localNetwork, severity: .danger, title: "Allow Local Network access",
                              message: "macOS needs your permission before senders can see this Mac. If a dialog asked about SyncCast Satellite, choose Allow; otherwise turn it on in System Settings › Privacy & Security › Local Network."))
        } else if receiverPhase == .running && advertisementOverdue {
            list.append(.init(kind: .notAdvertised, severity: .warning, title: "Not visible on the network yet",
                              message: "Bonjour hasn't confirmed “\(advertisedName)”. Satellite keeps retrying; senders that know this Mac's address can still connect."))
        }
        return list
    }

    // MARK: Diagnostics

    func diagnosticsReport() -> String {
        refreshStatistics()
        let df = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("SyncCast Satellite diagnostics — \(df.string(from: Date()))")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        lines.append("Version \(version), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("")
        lines.append("Receiver")
        lines.append("  state: \(receiverPhase)  advertised: \(isAdvertised ? "yes" : "no")\(advertisementOverdue ? " (overdue)" : "")")
        lines.append("  name: \(advertisedName)\(autoRenamedFrom.map { " (auto-renamed from \($0))" } ?? "")  service: \(deviceID)@\(advertisedName)  port: \(port)")
        lines.append("  password: \(hasPassword ? "on" : "off")  second sender: \(settings.allowTakeover ? "takes over" : "refused while busy")")
        lines.append("  local network: \(localNetwork)  name conflicts: \(nameConflicts.isEmpty ? "none" : nameConflicts.joined(separator: ", "))")
        if let s = session {
            lines.append("  session: \(s.senderName) — \(s.rawName) @ \(s.address), since \(df.string(from: s.startedAt)), \(playback)\(clockMissing ? ", NO CLOCK" : "")")
        } else {
            lines.append("  session: none")
        }
        lines.append("  stats: \(receiverStatistics)")
        lines.append("")
        lines.append("Output")
        lines.append("  selection: \(settings.output)  status: \(outputStatus.phase)  device: \(outputStatus.device.map { "\($0.name) [\($0.uid)] \($0.transport.displayName) \(Int($0.nominalSampleRate)) Hz" } ?? "none")")
        if let f = outputStatus.fallback { lines.append("  fallback: \(f.wantedName) \(f.reason)") }
        if let lat = (output.activeSink as? LocalOutputSink)?.latency {
            lines.append(String(format: "  device latency: %.1f ms presentation, %.1f ms IO lead", lat.presentationSeconds * 1000, lat.ioLeadSeconds * 1000))
        }
        lines.append(String(format: "  volume: %.0f%% (last set by %@)  sync trim: %+d ms  switches: %d", volume * 100,
                            lastVolumeOrigin == .sender ? "sender" : "this Mac", trimMs, output.switchCount))
        lines.append("  stats: \(sinkStatistics)")
        return lines.joined(separator: "\n")
    }

    // MARK: Preview (snapshots)

    /// Snapshot driver hook: sets observable state directly (nothing real runs in preview).
    func preview(_ update: (SatelliteModel) -> Void) {
        update(self)
        pickerDevices = output.pickerDevices
    }

    func previewOutput(_ status: OutputController.Status) {
        outputStatus = status
        pickerDevices = output.pickerDevices
    }

    func refreshPreviewDevices() {
        output.devicesChanged()
        outputChanged()
    }
}
