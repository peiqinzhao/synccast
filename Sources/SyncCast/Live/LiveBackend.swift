import AirPlayKit
import AppKit
import CaptureKit
import EffectsKit
import LocalOutputKit
import SyncCastCore

/// The production `Backend`: a thin adapter over CaptureKit (sources, permissions), LocalOutputKit
/// (local speakers), AirPlayKit (network speakers) and EffectsKit (master effects).
///
/// Speaker policy (product decisions):
///  * local Core Audio outputs, default output first; virtual / aggregate devices are flagged
///    `isVirtual` (the model lists them only on request); Core Audio's own "AirPlay" device is
///    never offered — network speakers go through AirPlayKit;
///  * AirPlay receivers that speak classic RAOP or AirPlay 2 (HomeKit-style pairing) are usable;
///    AirPlay 2 ones are marked experimental (`AirPlay2Status`). Receivers that admit only their
///    owner's devices, or offer nothing this build can drive, are listed with `unsupportedReason`
///    and `makeSink` refuses them before any connection. Receivers on this Mac say so.
///  * An AirPlay 2 receiver is asked to display a pairing code only when the attempt was started
///    by a click on this Mac (`SinkOptions.mayShowPairingCode`).
@MainActor
final class LiveBackend: Backend {
    let name = "Live"
    let effects: EffectsControl
    var onSpeakersChanged: (() -> Void)?
    private(set) var speakers: [SpeakerInfo] = []

    /// Verification hooks (`--verify-live`, live snapshots). Unset in the shipping app.
    struct Hooks {
        /// Replaces CaptureKit sources (no process tap is ever created while set).
        var makeSource: ((SourceSpec, Bool) -> AudioSource)?
        /// Replaces the TCC preflight answer (the real one is attributed to the terminal in a CLI).
        var authorization: ((SourceSpec) -> CaptureAuthorization)?
        /// Extra local devices merged into the speaker list (e.g. a private aggregate used to
        /// simulate unplugging); evaluated at every device-list change.
        var extraLocalDevices: (() -> [OutputDevice])?
        /// Keep every sink made in `createdSinks`.
        var recordSinks = false
        /// Real CaptureKit sources capture only processes this accepts (verification: our own
        /// children — nothing the user plays is captured or muted).
        var processFilter: (@Sendable (pid_t) -> Bool)?
        /// Host addresses by speaker id, replacing resolution (feedback-guard simulation).
        var hostAddresses: [String: Set<String>] = [:]
        /// Speaker ids treated as being on another host although they are on this Mac.
        var treatAsRemote: Set<String> = []
        /// Extra AirPlay receivers merged into the discovered ones (e.g. an in-process loopback
        /// AirPlay 2 receiver); evaluated at every network refresh.
        var extraNetworkDevices: (() -> [AirPlayDevice])?
    }
    var hooks = Hooks()
    /// Where AirPlay 2 pairings are kept (nil: `AirPlaySink.defaultPairingStore`, i.e. the file
    /// shared with airplay-probe).
    var pairingStoreOverride: AirPlayPairingStore?
    var pairingStore: AirPlayPairingStore { pairingStoreOverride ?? AirPlaySink.defaultPairingStore }
    /// Browse for AirPlay receivers (`--no-network` turns it off: local speakers only, and no
    /// Bonjour activity — which is what raises macOS's Local Network permission alert).
    var networkDiscovery = true
    /// Calls to `requestCaptureAuthorization` (verification: must stay 0 unless the user clicks).
    private(set) var authorizationRequests = 0
    /// Sinks made so far, by speaker id, while `hooks.recordSinks` (verification inspects them).
    private(set) var createdSinks: [(id: String, sink: AudioSink)] = []

    private let catalog = OutputDeviceCatalog()
    private let browser = AirPlayBrowser()
    /// Feedback guard: keeps paused remote-desktop apps silent on this Mac.
    let suppressor = AudioSuppressor()
    private var localDevices: [String: OutputDevice] = [:]
    private var networkDevices: [String: AirPlayDevice] = [:]
    private var browsedDevices: [AirPlayDevice] = []
    /// Every receiver seen this session (kept after it leaves discovery: a reconnecting speaker's
    /// addresses are still needed by the feedback guard).
    private var lastSeenDevices: [String: AirPlayDevice] = [:]
    /// The latest AirPlay sink per speaker (its connected address feeds the feedback guard).
    private var airPlaySinks: [String: WeakAirPlaySink] = [:]
    private var discovering = false

    private final class WeakAirPlaySink {
        weak var sink: AirPlaySink?
        init(_ sink: AirPlaySink) { self.sink = sink }
    }

    init() {
        effects = LiveEffects()
    }

    /// Test and verification modes: AirPlay 2 pairings go to `file` (nil: memory only), never to
    /// the user's store. Call before any sink exists.
    nonisolated static func isolatePairings(file: URL?) {
        AirPlaySink.defaultPairingStore = file.map { AirPlayFilePairingStore(url: $0) } ?? AirPlayMemoryPairingStore()
    }

    // MARK: Sources

    func runningApplications() -> [CapturableAppInfo] {
        CaptureCatalog.runningApplications().map {
            CapturableAppInfo(bundleID: $0.bundleID, name: $0.name, bundleURL: $0.bundleURL, pid: $0.pid,
                              isPlayingAudio: $0.isPlayingAudio, audioHostName: $0.audioHost?.name)
        }
    }

    func inputDevices() -> [InputDeviceInfo] {
        CaptureCatalog.inputDevices().map { InputDeviceInfo(uid: $0.uid, name: $0.name) }
    }

    func captureAuthorization(for spec: SourceSpec) -> CaptureAuthorization {
        if let override = hooks.authorization { return override(spec) }
        switch spec.permission {
        case .systemAudio: return Self.map(CaptureKit.CaptureAuthorization.systemAudioStatus())
        case .microphone: return Self.map(CaptureKit.CaptureAuthorization.microphoneStatus())
        }
    }

    func requestCaptureAuthorization(for spec: SourceSpec) async -> CaptureAuthorization {
        authorizationRequests += 1
        if let override = hooks.authorization { return override(spec) }
        let kind = spec.permission
        Log.info("live", "requesting \(kind == .systemAudio ? "system-audio" : "microphone") permission (user action)")
        let result: CaptureKit.CaptureAuthorization = await withCheckedContinuation { continuation in
            switch kind {
            case .systemAudio: CaptureKit.CaptureAuthorization.requestSystemAudio { continuation.resume(returning: $0) }
            case .microphone: CaptureKit.CaptureAuthorization.requestMicrophone { continuation.resume(returning: $0) }
            }
        }
        return Self.map(result)
    }

    func makeSource(_ spec: SourceSpec, muteOriginal: Bool, exclusions: ProcessSet) throws -> AudioSource {
        if let factory = hooks.makeSource { return factory(spec, muteOriginal) }
        let kitSpec: CaptureSourceSpec
        switch spec {
        case .systemWide: kitSpec = .systemWide
        case .application(let bundleID): kitSpec = .application(bundleID: bundleID)
        case .inputDevice(let uid): kitSpec = .inputDevice(uid: uid)
        }
        let source = CaptureSource(spec: kitSpec, muteOriginal: muteOriginal, exclusions: Self.selection(exclusions))
        source.processFilter = hooks.processFilter
        return source
    }

    func setExclusions(_ exclusions: ProcessSet, on source: AudioSource) -> Bool {
        guard let capture = source as? CaptureSource else { return false }
        capture.setExclusions(Self.selection(exclusions))
        return true
    }

    func audioHostName(of bundleID: String) -> String? {
        CaptureCatalog.audioHost(ofBundleID: bundleID)?.name
    }

    // MARK: Feedback guard

    func inspectProcesses(apps: Set<String>, helpers: Set<String>) async -> [ProcessFact] {
        await Task.detached(priority: .userInitiated) {
            ProcessInspector.inspect(apps: apps, helpers: helpers).map {
                ProcessFact(pid: $0.pid, bundleID: $0.bundleID, isHelper: $0.isHelper, isAudioClient: $0.isAudioClient,
                            addresses: Set($0.remoteAddresses.map(\.description)))
            }
        }.value
    }

    func mediaHelpers(of bundleID: String) -> [String] {
        ProcessInspector.mediaHelpers(of: bundleID)
    }

    /// Everything AirPlayKit knows about the receiver's host: the addresses mDNS reported on every
    /// interface, a fresh resolution of its host name, and the address the active sink is
    /// connected to — normalised like the process table's peers (CaptureKit `IPAddress`). The
    /// model keeps the union over time.
    func resolveAddresses(of speaker: SpeakerInfo) async -> Set<String> {
        if let override = hooks.hostAddresses[speaker.id] { return override }
        guard let device = networkDevices[speaker.id] ?? lastSeenDevices[speaker.id] else { return [] }
        let connected = airPlaySinks[speaker.id]?.sink?.connectedAddress
        let found = await Task.detached(priority: .userInitiated) { device.resolveAddresses() }.value
        return Self.normalizedAddresses(found + (connected.map { [$0] } ?? []))
    }

    nonisolated static func normalizedAddresses(_ list: [String]) -> Set<String> {
        Set(list.compactMap { CaptureKit.IPAddress($0)?.description })
    }

    func applySuppression(_ processes: ProcessSet) async -> SuppressionStatus {
        let suppressor = self.suppressor
        let selection = Self.selection(processes)
        return await withCheckedContinuation { continuation in
            suppressor.update(selection) { st in
                continuation.resume(returning: SuppressionStatus(mutedPIDs: st.mutedPIDs, problem: st.problem))
            }
        }
    }

    private nonisolated static func selection(_ set: ProcessSet) -> ProcessSelection {
        ProcessSelection(bundleIDs: set.bundleIDs, pids: set.pids)
    }

    func setMuteOriginal(_ mute: Bool, on source: AudioSource) -> Bool {
        if let capture = source as? CaptureSource {
            capture.setMuteOriginal(mute)
            return true
        }
        if let switchable = source as? MuteSwitchable {
            switchable.setMuteOriginal(mute)
            return true
        }
        return false
    }

    func observeStatus(of source: AudioSource, _ handler: @escaping @MainActor (SourceStatus) -> Void) -> Bool {
        guard let capture = source as? CaptureSource else { return false }
        capture.onStateChange = { state in
            let status: SourceStatus?
            switch state {
            case .idle, .starting: status = nil
            case .running: status = .running
            case .waiting(let why): status = .waiting(Self.sentence(why))
            case .recovering(let why): status = .recovering(why)
            case .failed(let why): status = .failed(why)
            }
            guard let status else { return }
            Task { @MainActor in handler(status) }
        }
        return true
    }

    // MARK: Speakers

    func startDiscovery() {
        guard !discovering else { return }
        discovering = true
        catalog.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.refreshLocal() }
        }
        catalog.startMonitoring()
        if networkDiscovery {
            browser.onChange = { [weak self] devices in
                MainActor.assumeIsolated { self?.refreshNetwork(devices) }
            }
            browser.start()
        } else {
            Log.info("live", "network discovery off (--no-network)")
        }
        refreshLocal()
    }

    func stopDiscovery() {
        guard discovering else { return }
        discovering = false
        catalog.stopMonitoring()
        catalog.onChange = nil
        browser.onChange = nil
        browser.stop()
    }

    /// Re-reads the local device list now (verification: after creating / destroying a device
    /// whose notification may arrive late).
    func refreshLocalDevices() { refreshLocal() }

    private func refreshLocal() {
        var devices = catalog.devices().filter { $0.transport != .airplay }
        if let extra = hooks.extraLocalDevices?() {
            devices.removeAll { d in extra.contains { $0.uid == d.uid } }
            devices += extra
        }
        let updated = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        let added = updated.keys.filter { localDevices[$0] == nil }.compactMap { updated[$0]?.name }
        let removed = localDevices.keys.filter { updated[$0] == nil }.compactMap { localDevices[$0]?.name }
        if !added.isEmpty || !removed.isEmpty {
            Log.info("live", "output devices" + (added.isEmpty ? "" : " +\(added.sorted())") + (removed.isEmpty ? "" : " −\(removed.sorted())"))
        }
        localDevices = updated
        publish()
    }

    private func refreshNetwork(_ devices: [AirPlayDevice]) {
        browsedDevices = devices
        rebuildNetwork()
    }

    /// Re-reads `hooks.extraNetworkDevices` now (verification: after adding a loopback receiver).
    func refreshNetworkDevices() { rebuildNetwork() }

    private func rebuildNetwork() {
        let all = browsedDevices + (hooks.extraNetworkDevices?() ?? [])
        networkDevices = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for d in all { lastSeenDevices[d.id] = d }
        publish()
    }

    private func publish() {
        let local = localDevices.values.map(Self.speakerInfo(local:))
        let remoteOverride = hooks.treatAsRemote
        let network = networkDevices.values.map(Self.speakerInfo(network:)).map { info -> SpeakerInfo in
            var info = info
            if remoteOverride.contains(info.id) { info.isThisMac = false }
            return info
        }
        let list = (local + network).sorted { a, b in
            if a.isLocal != b.isLocal { return a.isLocal }
            if a.sortRank != b.sortRank { return a.sortRank < b.sortRank }
            return a.descriptor.name.localizedStandardCompare(b.descriptor.name) == .orderedAscending
        }
        guard list != speakers else { return }
        speakers = list
        onSpeakersChanged?()
    }

    func makeSink(for speaker: SpeakerInfo, options: SinkOptions) throws -> AudioSink {
        let sink: AudioSink
        switch speaker.descriptor.kind {
        case .local:
            let extra = hooks.extraLocalDevices?().first { $0.uid == speaker.id }
            guard let device = extra ?? OutputDevice.lookup(uid: speaker.id) else {
                throw SinkError.unreachable("\(speaker.descriptor.name) is not connected.")
            }
            sink = LocalOutputSink(device: device)
        case .airplay:
            guard let device = networkDevices[speaker.id] else {
                throw SinkError.unreachable("\(speaker.descriptor.name) is not on the network right now.")
            }
            // Never open a connection to a receiver this build cannot (or may not) play to.
            if let reason = Self.unsupportedReason(device) { throw SinkError.unsupported(reason) }
            let airplay = AirPlaySink(device: device, password: options.password)
            airplay.pairingStore = pairingStore
            airplay.allowsPairingPrompt = options.mayShowPairingCode
            airplay.pairingCode = options.pairingCode
            // The receiver buffer the user chose (latency preset or per-speaker setting).
            if let buffer = options.networkBuffer { airplay.setRequiredDelay(buffer) }
            airPlaySinks[speaker.id] = WeakAirPlaySink(airplay)
            sink = airplay
        case .chromecast:
            throw SinkError.unsupported("Chromecast is not supported yet.")
        }
        if hooks.recordSinks { createdSinks.append((speaker.id, sink)) }
        return sink
    }

    // MARK: Pairing (AirPlay 2)

    func isAwaitingPairingCode(_ speaker: SpeakerInfo) -> Bool {
        speaker.descriptor.kind == .airplay && AirPlaySink.pendingPairingKind(deviceID: speaker.id) == .onScreenCode
    }

    func cancelPairing(_ speaker: SpeakerInfo) {
        guard speaker.descriptor.kind == .airplay else { return }
        AirPlaySink.cancelPendingPairing(deviceID: speaker.id)
    }

    func hasStoredPairing(_ speaker: SpeakerInfo) -> Bool {
        speaker.descriptor.kind == .airplay && pairingStore.receiver(deviceID: speaker.id) != nil
    }

    func forgetPairing(_ speaker: SpeakerInfo) {
        guard speaker.descriptor.kind == .airplay else { return }
        AirPlaySink.forgetPairing(deviceID: speaker.id, store: pairingStore)
        Log.info("live", "forgot the AirPlay pairing with \(speaker.descriptor.name) [\(speaker.id)]")
    }

    func pairingCodeHint(for speaker: SpeakerInfo) -> String? { nil }

    func isProtocolError(_ error: Error) -> Bool {
        switch error as? AirPlayError {
        case .rejected?, .protocolError?: return true
        default: return false
        }
    }

    /// Preflight only (never prompts): "authorized" / "denied" / "undetermined".
    nonisolated static func preflightDescription(_ spec: SourceSpec) -> String {
        let a: CaptureKit.CaptureAuthorization
        switch spec.permission {
        case .systemAudio: a = CaptureKit.CaptureAuthorization.systemAudioStatus()
        case .microphone: a = CaptureKit.CaptureAuthorization.microphoneStatus()
        }
        switch a {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .undetermined: return "undetermined"
        }
    }

    // MARK: Mapping

    private static func map(_ a: CaptureKit.CaptureAuthorization) -> CaptureAuthorization {
        switch a {
        case .authorized: return .authorized
        case .denied: return .denied
        case .undetermined: return .undetermined
        }
    }

    /// CaptureKit's lower-case fragments ("Spotify is not running") as a UI sentence.
    private static func sentence(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }

    static func speakerInfo(local d: OutputDevice) -> SpeakerInfo {
        let virtual = d.transport == .virtual || d.transport == .aggregate
        let rank: Int
        switch d.transport {
        case .builtIn: rank = 1
        case .hdmi, .displayPort: rank = 2
        case .usb: rank = 3
        case .bluetooth: rank = 4
        case .virtual, .aggregate: rank = 6
        default: rank = 5
        }
        var detail = d.transport.displayName
        if d.isDefaultOutput { detail += " · Default output" }
        return SpeakerInfo(descriptor: SinkDescriptor(id: d.uid, name: d.name, kind: .local, detail: detail),
                           icon: localIcon(d), isDefaultOutput: d.isDefaultOutput,
                           sortRank: d.isDefaultOutput ? 0 : rank, isVirtual: virtual)
    }

    private static func localIcon(_ d: OutputDevice) -> SpeakerIcon {
        let n = d.name.lowercased()
        switch d.transport {
        case .builtIn:
            if n.contains("headphone") { return .headphones }
            if n.contains("macbook") { return .laptop }
            if n.contains("mac mini") || n.contains("mac studio") || n.contains("mac pro") { return .mac }
            return .desktop
        case .hdmi, .displayPort: return .display
        case .usb: return .usb
        case .bluetooth:
            if n.contains("airpods") { return .airpods }
            let phones = ["headphone", "beats", "buds", "wh-", "qc"]
            return phones.contains { n.contains($0) } ? .headphones : .bluetooth
        default: return .speaker
        }
    }

    /// Why `makeSink` refuses the receiver (nil: it can be played to). Classic RAOP wins when
    /// offered (it is what `AirPlaySink` chooses); otherwise AirPlay 2, unless the receiver admits
    /// only its owner's devices.
    static func unsupportedReason(_ d: AirPlayDevice) -> String? {
        if d.supportsClassicRAOP { return nil }
        guard d.supportsAirPlay2Audio else { return d.isAirPlay2 ? SpeakerText.unsupportedAirPlay2 : SpeakerText.unsupportedAirPlay }
        if d.airPlay2Pairing == .ownerAccountOnly { return SpeakerText.ownerOnly(isMac: d.kind == .macReceiver) }
        return nil
    }

    static func speakerInfo(network d: AirPlayDevice) -> SpeakerInfo {
        let unsupported = unsupportedReason(d)
        let airPlay2 = !d.supportsClassicRAOP && (d.isAirPlay2 || d.supportsAirPlay2Audio)
        // An AirPlay 2 receiver's password is a pairing password; a code-pairing receiver never
        // gets the password sheet even if its flags also mention a password.
        let requiresPassword = unsupported == nil && (d.supportsClassicRAOP ? d.requiresPassword : d.airPlay2Pairing == .password)
        var parts = [airPlay2 ? "AirPlay 2" : "AirPlay"]
        // On this Mac the user knows what it is; keep the line short enough for "Playing · …".
        let what = receiverDescription(d)
        if !what.isEmpty && !d.isThisMac { parts.append(what) }
        if requiresPassword { parts.append("Password") }
        if unsupported == nil, airPlay2, AirPlay2Status.isExperimental { parts.append(AirPlay2Status.detailTag) }
        if unsupported != nil, d.airPlay2Pairing == .ownerAccountOnly { parts.append(SpeakerText.ownerOnlyTag) }
        if d.isThisMac { parts.append("On this Mac") }
        let icon: SpeakerIcon
        switch d.kind {
        case .homePod: icon = (d.model ?? "").hasPrefix("AudioAccessory5") ? .homepodMini : .homepod
        case .appleTV: icon = .appleTV
        case .airportExpress: icon = .airportExpress
        case .syncCastSatellite: icon = .satellite
        case .macReceiver, .afsReceiver: icon = d.name.lowercased().contains("macbook") ? .laptop : .mac
        case .shairportSync, .unknown: icon = d.isThisMac ? .mac : .airplay
        }
        return SpeakerInfo(descriptor: SinkDescriptor(id: d.id, name: d.name, kind: .airplay, detail: parts.joined(separator: " · ")),
                           icon: icon, requiresPassword: requiresPassword, sortRank: unsupported == nil ? 0 : 10,
                           isThisMac: d.isThisMac, unsupportedReason: unsupported, usesAirPlay2: airPlay2,
                           pairsWithCode: airPlay2 && unsupported == nil && d.airPlay2Pairing == .onScreenCode,
                           isTelevision: d.kind == .appleTV,
                           experimentalNote: airPlay2 && unsupported == nil ? AirPlay2Status.experimentalNote : nil,
                           networkClass: d.kind == .syncCastSatellite ? .satellite : .otherAirPlay,
                           minimumNetworkBuffer: minimumBuffer(d))
    }

    /// The smallest buffer AirPlayKit lets this receiver run at (its structural floor, not a
    /// promise that the network copes); nil for receivers this build cannot play to.
    static func minimumBuffer(_ d: AirPlayDevice) -> Double? { d.minimumRequiredDelay }

    /// "AirPort Express", "Apple TV", … — never a raw hardware identifier like "Mac14,3".
    private static func receiverDescription(_ d: AirPlayDevice) -> String {
        switch d.kind {
        case .airportExpress: return "AirPort Express"
        case .appleTV: return "Apple TV"
        case .homePod: return "HomePod"
        case .macReceiver, .afsReceiver: return "Mac"
        case .shairportSync: return "Shairport Sync"
        case .syncCastSatellite: return "SyncCast Satellite"
        case .unknown:
            guard let model = d.model, !model.isEmpty else { return "" }
            if model.range(of: #"^[A-Za-z]+[0-9]+,[0-9]+$"#, options: .regularExpression) != nil {
                return model.lowercased().contains("mac") ? "Mac" : ""
            }
            return model
        }
    }
}

/// A source whose "mute original" can be switched while it runs (verification sources).
protocol MuteSwitchable: AnyObject {
    func setMuteOriginal(_ mute: Bool)
}

extension AirPlaySink: SinkFailureCause {
    var failureCause: Error? { lastError }
}

// The buffer is `timingProfile.requiredDelay` (what e2e-probe sets). `requiredDelay` reads it on
// every call, and the stream follows the engine's presentation delay while it plays (FLUSH and
// re-anchor; when the delay grows it resumes at the first frame not yet heard), so a change needs
// no restart. `setRequiredDelay` is atomic, so writing from the main actor while the sink's
// lifecycle queue reads the profile is safe.
extension AirPlaySink: NetworkBufferAdjustable {
    var networkBuffer: Double? {
        get { timingProfile.requiredDelay }
        set { if let newValue { setRequiredDelay(newValue) } }
    }
}

extension AirPlaySink: StreamHealthReporting {
    var streamHealth: StreamHealth? {
        guard let st = streamStatistics else { return nil }
        // The `rast=afs` Mac receiver re-requests every packet 3–4 times whatever arrives.
        return StreamHealth(packetsSent: st.packetsSent, packetsResent: st.packetsResent, unrecovered: st.resendMisses,
                            lateFilled: st.lateFillPackets, reanchors: st.reanchors, resendsAreNoise: device.kind == .afsReceiver)
    }
}

extension AirPlaySink: CredentialRequesting {
    var credentialRequest: SpeakerCredential? {
        switch requestedCredential {
        case .password?: return .password
        case .onScreenCode?: return .pairingCode
        case nil: return nil
        }
    }
}

/// `EffectsControl` over EffectsKit's chain. Main-actor setters, real-time `process`.
final class LiveEffects: EffectsControl {
    let chain = EffectsChain(sampleRate: MasterFormat.sampleRate)

    var audioEffect: AudioEffect { chain }
    var masterVolume: Float {
        get { chain.masterVolume }
        set { chain.masterVolume = newValue }
    }
    var balance: Float {
        get { chain.balance }
        set { chain.balance = newValue }
    }
    var eqEnabled: Bool {
        get { chain.eqEnabled }
        set { chain.eqEnabled = newValue }
    }
    var eqGains: [Float] {
        get { chain.eqGains }
        set { chain.eqGains = newValue }
    }
    var bandFrequencies: [Double] { EffectsChain.bandFrequencies }
    let presets: [EQPresetInfo] = EffectsChain.presets.map { EQPresetInfo(name: $0.name, gains: $0.gains) }
}
