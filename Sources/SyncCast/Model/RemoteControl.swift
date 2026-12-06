import AppKit
import ControlKit
import Observation
import SyncCastCore

/// Remote control of this sender through ControlKit: an HTTP + Server-Sent-Events server with the
/// built-in web remote, `_synccast._tcp` Bonjour advertisement and code / QR pairing.
///
/// * Off by default; the switch is persisted. The bound port is persisted so web-remote bookmarks
///   keep working; if it is taken at launch the server moves to a free port and says so.
/// * Pairing is accepted only while the Remote Control settings are on screen (that is where the
///   code and the QR code are shown); paired remotes keep working regardless.
/// * Remote commands go through exactly the model paths the UI uses (auto-reconnect, password
///   handling, persistence and the mute rule apply), except that a remote never makes the
///   password sheet appear on this Mac, nor a pairing code appear on a speaker's screen (it could
///   only be typed here): such a speaker fails visibly with "… — enter it / pair it on the Mac".
@MainActor
@Observable
final class RemoteControl: ControlServerDelegate {
    /// Port tried first when no port has been used before.
    static let preferredPort: UInt16 = 7655

    private(set) var isRunning = false
    private(set) var port: UInt16?
    private(set) var pairingCode = ""
    /// QR-code URL (carries a single-use pairing ticket in the fragment).
    private(set) var pairingURL: URL?
    /// The plain page URL (no credential) to type or bookmark.
    private(set) var pageURL: URL?
    /// The same page by IPv4 address, for devices that cannot resolve `.local` names.
    private(set) var addressPageURLs: [URL] = []
    private(set) var connectedCount = 0
    private(set) var pairedCount = 0
    /// Remote control could not start, or stopped after a failure.
    private(set) var problem: String?
    /// Non-fatal note (the remembered port was taken).
    private(set) var notice: String?
    private(set) var isPairingOpen = false
    /// QR code of `pairingURL` (rendered once per URL).
    @ObservationIgnored private(set) var qrImage: CGImage?
    /// Bumped when `qrImage` changes (observable stand-in for the non-Sendable image).
    private(set) var qrRevision = 0

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            model.prefs.remoteControlEnabled = isEnabled
            if isEnabled { start() } else { stop() }
        }
    }

    /// Advertise over Bonjour (the self-test turns it off: loopback only).
    @ObservationIgnored var advertise = true
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private(set) var server: ControlServer?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var settingsVisible = false
    @ObservationIgnored private var levelSubscribers = false
    @ObservationIgnored private var observing = false

    init(model: AppModel) {
        self.model = model
        isEnabled = model.prefs.remoteControlEnabled
    }

    // MARK: - Lifecycle

    /// Starts the server if the user enabled remote control (called once the model started).
    func startIfEnabled() {
        if isEnabled { start() }
    }

    /// Pairing is open while the Remote Control settings are visible.
    func setSettingsVisible(_ visible: Bool) {
        settingsVisible = visible
        updatePairingGate()
    }

    /// "Try Again" after a failure.
    func restart() {
        stop()
        if isEnabled { start() }
    }

    func revokeAll() {
        server?.revokeAllRemotes()
        refreshInfo()
    }

    func newPairingCode() {
        server?.regeneratePairingCode()
        refreshInfo()
    }

    func shutdown() {
        stop()
    }

    private func start() {
        guard server == nil, !model.isShutDown else { return }
        problem = nil
        notice = nil
        let saved = model.prefs.remoteControlPort
        var started: ControlServer?
        var lastError: Error?
        // Remembered port first (exactly; bookmarks point at it), else any free port.
        for candidate in (saved != 0 ? [saved, 0] : [Self.preferredPort, 0]) {
            let s = makeServer(port: candidate)
            do {
                try s.start()
                started = s
                if candidate == 0 && saved != 0 {
                    notice = "Port \(saved) is in use by another app, so remote control moved to port \(s.port ?? 0). Bookmarks made before need the new address."
                    Log.warn("remote", "remembered port \(saved) unavailable; now on \(s.port ?? 0)")
                }
                break
            } catch {
                lastError = error
                Log.warn("remote", "could not listen on port \(candidate == 0 ? "auto" : String(candidate)): \(error.localizedDescription)")
            }
        }
        guard let s = started else {
            problem = lastError.map(describeError) ?? "Remote control could not start."
            Log.error("remote", "not started: \(problem ?? "")")
            return
        }
        server = s
        isRunning = true
        if let p = s.port { model.prefs.remoteControlPort = p }
        Log.info("remote", "remote control on port \(s.port ?? 0) (\(advertise ? "advertised" : "not advertised"))")
        updatePairingGate()
        refreshInfo()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        observeState()
    }

    private func makeServer(port: UInt16) -> ControlServer {
        let config = ControlServerConfiguration(
            name: ControlClient.defaultClientName, port: port, allowPortFallback: false, advertise: advertise,
            storage: .userDefaults(model.prefs.defaults, key: Preferences.remoteCredentialsKey), publishesLevels: true)
        let s = ControlServer(configuration: config)
        s.isPairingEnabled = false
        s.delegate = self
        s.onPairingChange = { [weak self] in MainActor.assumeIsolated { self?.refreshInfo() } }
        s.onRemotesChange = { [weak self] in MainActor.assumeIsolated { self?.refreshInfo() } }
        s.onFailure = { [weak self] error in
            MainActor.assumeIsolated { self?.failed(error) }
        }
        return s
    }

    private func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let s = server {
            s.delegate = nil
            s.stop()
            Log.info("remote", "remote control off")
        }
        server = nil
        isRunning = false
        port = nil
        pairingURL = nil
        qrImage = nil
        qrRevision += 1
        pageURL = nil
        addressPageURLs = []
        connectedCount = 0
        isPairingOpen = false
        setLevelSubscribers(false)
    }

    private func failed(_ error: Error) {
        Log.error("remote", "remote control stopped: \(error.localizedDescription)")
        stop()
        problem = describeError(error)
    }

    private func updatePairingGate() {
        let open = isRunning && settingsVisible
        server?.isPairingEnabled = open
        if isPairingOpen != open { isPairingOpen = open }
    }

    private func poll() {
        refreshInfo()
        setLevelSubscribers(server?.hasLevelSubscribers ?? false)
    }

    private func setLevelSubscribers(_ wanted: Bool) {
        guard wanted != levelSubscribers else { return }
        levelSubscribers = wanted
        model.setRemoteLevelsWanted(wanted)
    }

    private func refreshInfo() {
        guard let s = server else { return }
        let code = s.pairingCode
        if code != pairingCode { pairingCode = code }
        if s.port != port { port = s.port }
        let qr = s.webRemoteURL
        if qr != pairingURL {
            pairingURL = qr
            qrImage = qr.flatMap { ControlQRCode.image(for: $0, pixelsPerModule: 8) }
            qrRevision += 1
        }
        let page = s.webRemoteBaseURL
        if page != pageURL { pageURL = page }
        let byAddress = s.webRemoteAddressURLs.compactMap(Self.withoutFragment)
        if byAddress != addressPageURLs { addressPageURLs = byAddress }
        let connected = s.connectedRemoteCount
        if connected != connectedCount { connectedCount = connected }
        let paired = s.pairedRemotes.count
        if paired != pairedCount { pairedCount = paired }
        setLevelSubscribers(s.hasLevelSubscribers)
    }

    private static func withoutFragment(_ url: URL) -> URL? {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.fragment = nil
        return c?.url
    }

    /// Latest meter peak (linear, post master volume) for the optional level stream.
    func publishLevels(left: Float, right: Float) {
        server?.publishLevels(RemoteLevels(left: left, right: right))
    }

    /// Tells the server whenever anything a remote can see changes (cheap; it coalesces and
    /// pushes only real differences).
    private func observeState() {
        guard server != nil, !observing else { return }
        observing = true
        withObservationTracking {
            _ = makeState()
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.observing = false
                    guard self.server != nil else { return }
                    self.server?.stateDidChange()
                    self.observeState()
                }
            }
        }
    }

    // MARK: - ControlServerDelegate

    func controlServerCurrentState(_ server: ControlServer) -> RemoteState {
        makeState()
    }

    func controlServer(_ server: ControlServer, perform command: RemoteCommand) {
        switch command {
        case .setSpeakerActive(let id, let active):
            guard let s = model.speaker(id: id), !s.hidden else { return }
            Log.info("remote", "\(active ? "on" : "off"): \(s.name)")
            if active {
                if !s.isOn { model.turnOn(s, mayPrompt: false) }
            } else if s.isOn || s.failureReason != nil {
                model.turnOff(s)
            }
        case .setSpeakerVolume(let id, let volume):
            guard let s = model.speaker(id: id), !s.hidden else { return }
            model.setVolume(s, volume)
        case .setMasterVolume(let volume):
            model.effects.masterVolume = min(max(volume, 0), 1)
        }
    }

    /// What remotes see: the source, the visible speakers (unsupported and not-yet-seen ones
    /// unavailable), master volume.
    func makeState() -> RemoteState {
        let (detail, icon): (String, String?)
        switch model.source?.spec {
        case .systemWide: (detail, icon) = ("Everything this Mac plays", "system")
        case .application: (detail, icon) = ("Application audio", "app")
        case .inputDevice: (detail, icon) = ("Input device", "input")
        case nil: (detail, icon) = ("", nil)
        }
        let capturing: Bool
        switch model.sourceState {
        case .capturing, .waiting: capturing = true
        default: capturing = false
        }
        let speakers = model.speakers.filter { !$0.hidden }.map { s -> RemoteSpeaker in
            var descriptor = s.info.descriptor
            let phase: RemoteSpeakerState
            var failure: String?
            switch s.phase {
            case .off: phase = .off
            case .connecting: phase = .connecting
            case .waiting: phase = .waiting
            case .reconnecting(let reason):
                phase = .reconnecting
                // Remotes show "Reconnecting…" themselves; the detail says why.
                descriptor.detail = s.isAvailable ? reason : (s.isLocal ? "not connected" : "not on the network")
            case .playing: phase = .playing
            case .failed(let reason):
                phase = .failed
                failure = reason
            case .passwordNeeded:
                phase = .failed
                failure = "Password needed — enter it on the Mac"
            case .pairingNeeded:
                // Same treatment as a password: only the Mac can show the code prompt.
                phase = .failed
                failure = "Pairing needed — pair it on the Mac"
            }
            return RemoteSpeaker(descriptor: descriptor, phase: phase, failure: failure, volume: s.volume,
                                 icon: s.info.icon.rawValue, isAvailable: s.isAvailable && s.isActivatable)
        }
        return RemoteState(sourceName: model.source?.name ?? "", sourceDetail: detail, sourceIcon: icon,
                           isCapturing: capturing, masterVolume: model.effects.masterVolume, speakers: speakers)
    }
}
