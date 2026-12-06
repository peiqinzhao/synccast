import AppKit
import Observation
import os
import SyncCastCore

struct PasswordReply: Sendable {
    var password: String
    var remember: Bool
}

/// What the pairing-code prompt shows. The speaker displays the code while the prompt is up.
struct PairingCodeRequest: Equatable, Sendable {
    var speakerName: String
    /// The code is on a television (Apple TV).
    var isTelevision: Bool
    /// One sentence while the speaker's path is experimental (`AirPlay2Status`).
    var experimentalNote: String?
    /// An earlier prompt in this attempt could not be used (the code expired): a new code is shown.
    var isRetry: Bool
    /// Demo backend only: the code its simulated screen shows.
    var hint: String?
}

/// A sink stopped playing without a typed cause (treated as transient).
struct SinkDropout: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// The app's state and the only place that drives `SyncEngine`. Talks to the audio side through
/// `Backend` and SyncCastCore's protocols only.
///
/// Policies:
///  * **Muting follows speakers**: capture starts un-muted; the original output is muted once a
///    speaker actually plays (and the "mute original" setting is on), and stays muted while any
///    speaker that played this session is only temporarily away (reconnecting, device gone) — a
///    Wi-Fi blip must not make the Mac play aloud. It un-mutes when no wanted speaker is left or
///    every wanted one failed for good. The switch is live (no capture restart).
///  * **Auto-reconnect**: a speaker the user switched on stays wanted. Transient failures are
///    retried with backoff and at once when the device / service reappears; password and
///    "unsupported" failures are not retried; "busy" is retried slowly.
///  * **Wanted speakers survive relaunches**: a speaker that was on at quit stays wanted until the
///    user switches it off; until it appears it is a placeholder row.
///  * **No permission prompt without a click**: restoring a source whose permission was never
///    requested shows the call to action instead; granting it elsewhere starts capture.
///  * **No feedback through remote-desktop apps** (see FeedbackGuard.swift): decided before a
///    speaker on another host starts, then re-checked twice a second while one is on.
///  * **Pairing codes only on a click**: a speaker that pairs with a code shown on its own screen
///    (AirPlay 2, e.g. an Apple TV) is asked to show one only by an attempt the user started here
///    with a click — never at launch restore, auto-reconnect or for a remote-control command (the
///    code could only be typed on this Mac; nobody may be there, and a code popping up on a TV in
///    use is the worst surprise). Those attempts end in "Pairing needed". The code is never stored.
@MainActor
@Observable
final class AppModel {
    /// Code-prompt rounds per click (the first code, plus a new one if it expired before it was typed).
    static let maxPairingRounds = 3

    enum SourceState: Equatable {
        case none
        case requestingPermission
        /// `canAsk`: never requested yet — the call to action triggers the system prompt.
        case needsPermission(CapturePermissionKind, canAsk: Bool)
        case starting
        case capturing
        /// Capturing (silence) until something external happens, e.g. "Spotify is not running".
        case waiting(String)
        case failed(String)
    }

    /// Timing of reconnect attempts, start timeouts and the permission poll (seconds; everything
    /// is multiplied by `timeScale`, which the self-test shrinks).
    struct RetryPolicy {
        var first = 2.0
        var maximum = 30.0
        var busyFirst = 15.0
        var busyMaximum = 120.0
        var localStartTimeout = 15.0
        /// Longer than the worst case inside AirPlaySink (connect + info + its 25 s SETUP timeout
        /// for slow Mac receivers), so the sink's own, more specific error comes first.
        var networkStartTimeout = 45.0
        var authorizationPoll = 2.0
        /// Feedback guard: how often process connections are re-checked while a speaker on
        /// another host is on, and how long a resolved host address list is reused.
        var feedbackPoll = 0.5
        var addressRefresh = 15.0
        /// Delay / stream-health poll while any sink is registered; the window the latency hint
        /// judges a stream over, how long the hint stays after the last sign of trouble, and how
        /// long after a (re)start counters are ignored (start-up catch-up).
        var delayRefresh = 1.0
        var healthWindow = 20.0
        var hintHold = 60.0
        var healthSettle = 3.0
        var timeScale = 1.0

        func delay(attempt: Int, busy: Bool) -> Double {
            let base = busy ? busyFirst : first
            let cap = busy ? busyMaximum : maximum
            return min(cap, base * pow(2, Double(max(0, attempt - 1)))) * timeScale
        }
    }

    /// Sync trim limits (seconds). Trims beyond ±1 s mean the device latency is badly reported;
    /// that is a sink bug, not something to dial in by hand.
    static let syncOffsetRange: ClosedRange<Double> = -1.0...1.0

    @ObservationIgnored let backend: Backend
    @ObservationIgnored let engine: SyncEngine
    @ObservationIgnored let prefs: Preferences
    @ObservationIgnored let passwords: PasswordStore
    @ObservationIgnored var retryPolicy = RetryPolicy()
    let meter = MeterModel()
    let effects: EffectsModel
    /// Remote control (ControlKit server); off unless the user enabled it.
    @ObservationIgnored private(set) var remote: RemoteControl!

    private(set) var source: SourceSelection?
    private(set) var sourceState: SourceState = .none
    /// Discovered speakers (plus wanted ones that vanished from discovery), in display order.
    private(set) var speakers: [SpeakerModel] = []
    /// `SyncEngine.context.presentationDelay` as of the last engine call (seconds).
    private(set) var presentationDelay: Double
    private(set) var recents: [SourceSelection]
    /// Network browsing has had time to find something.
    private(set) var networkSearchSettled = false
    /// Whether the running capture keeps the source off the Mac's normal output right now.
    private(set) var originalMuted = false
    /// The selected application's audio is rendered by this other app, together with everything
    /// else that app plays (a browser behind a web-app shim). Shown with the source.
    private(set) var sourceAudioHost: String?
    /// Remote-desktop apps currently carrying an active speaker's sound back (their audio is
    /// paused). Shown near the source.
    private(set) var feedbackLinks: [FeedbackLink] = []
    /// Why the guard cannot pause them, if it cannot.
    private(set) var feedbackProblem: String?

    // Settings (persisted).
    var muteOriginal: Bool {
        didSet {
            guard muteOriginal != oldValue else { return }
            prefs.muteOriginal = muteOriginal
            updateMute()
        }
    }
    var restoreOnLaunch: Bool {
        didSet { prefs.restoreOnLaunch = restoreOnLaunch }
    }
    var showStatusItem: Bool {
        didSet { prefs.showStatusItem = showStatusItem }
    }
    var showVirtualDevices: Bool {
        didSet {
            guard showVirtualDevices != oldValue else { return }
            prefs.showVirtualDevices = showVirtualDevices
            if !showVirtualDevices {
                for s in speakers where s.info.isVirtual && (s.isOn || s.failureReason != nil) { turnOff(s) }
            }
            syncSpeakers()
        }
    }
    /// The feedback guard is on (default).
    var preventFeedback: Bool {
        didSet {
            guard preventFeedback != oldValue else { return }
            prefs.preventFeedback = preventFeedback
            Log.info("feedback", "prevent feedback \(preventFeedback ? "on" : "off")")
            feedbackSettingsChanged()
        }
    }
    /// "Network speaker latency": the buffer network speakers get (unless set per speaker).
    /// Applies to playing speakers at once.
    var networkLatency: NetworkLatency {
        didSet {
            guard networkLatency != oldValue else { return }
            prefs.networkLatency = networkLatency
            Log.info("speakers", "network speaker latency → \(networkLatency.title)")
            applyNetworkBuffers()
        }
    }
    /// The speaker that dictates the presentation delay right now, and why (nil: nothing active
    /// needs more than the base delay).
    private(set) var delaySource: DelaySource?
    /// Every active speaker's requirement, largest first.
    private(set) var delayEntries: [DelayEntry] = []
    /// Bundle ids the user added to the built-in remote-desktop apps.
    private(set) var userRemoteDesktopApps: [String]
    /// Apps never captured by System-Wide Audio.
    private(set) var neverCaptureApps: [String]

    /// UI hook asking the user for a speaker password; nil = cancelled.
    @ObservationIgnored var passwordPrompt: ((SpeakerModel) async -> PasswordReply?)?
    /// UI hook asking for the code a speaker shows on its screen (digits); nil = cancelled.
    /// Without it no speaker is ever asked to show a code.
    @ObservationIgnored var pairingCodePrompt: ((SpeakerModel, PairingCodeRequest) async -> String?)?
    /// Every pairing-code prompt shown, oldest first (diagnostics / tests).
    @ObservationIgnored private(set) var pairingPrompts: [PairingCodeRequest] = []
    /// Every mute state the capture was switched to, oldest first (diagnostics / tests).
    @ObservationIgnored private(set) var muteHistory: [Bool] = []

    @ObservationIgnored private var pendingRestore: Set<String> = []
    @ObservationIgnored private var sourceGeneration = 0
    @ObservationIgnored private var currentSource: GatedSource?
    @ObservationIgnored private var retiredSourceStops: [Task<Void, Never>] = []
    @ObservationIgnored private var authPollTask: Task<Void, Never>?
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var uiMeterWanted = false
    @ObservationIgnored private var remoteLevelsWanted = false
    @ObservationIgnored private var remotePeak: (left: Float, right: Float) = (0, 0)
    @ObservationIgnored private var remoteTicks = 0
    @ObservationIgnored private var delayTimer: Timer?
    @ObservationIgnored private var lastMeterTick: Double = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private(set) var isShutDown = false
    @ObservationIgnored private var feedbackChain: Task<Void, Never>?
    @ObservationIgnored private var feedbackPollTask: Task<Void, Never>?
    @ObservationIgnored private var hostAddresses: [String: (addresses: Set<String>, resolvedAt: Double)] = [:]
    @ObservationIgnored private var resolving: Set<String> = []
    /// Suppression currently in place (muted + excluded from capture).
    @ObservationIgnored private(set) var appliedSuppression = ProcessSet()
    /// Every suppression applied, oldest first, with the host time (diagnostics / tests).
    @ObservationIgnored private(set) var suppressionHistory: [(time: Double, set: ProcessSet)] = []
    /// Host time each speaker's sink was created (tests check the guard came first).
    @ObservationIgnored private(set) var sinkCreatedAt: [String: Double] = [:]

    init(backend: Backend, prefs: Preferences, passwords: PasswordStore) {
        self.backend = backend
        self.prefs = prefs
        self.passwords = passwords
        engine = SyncEngine()
        effects = EffectsModel(control: backend.effects, prefs: prefs)
        engine.effects = backend.effects.audioEffect
        presentationDelay = engine.context.presentationDelay
        recents = prefs.recents
        muteOriginal = prefs.muteOriginal
        restoreOnLaunch = prefs.restoreOnLaunch
        showStatusItem = prefs.showStatusItem
        showVirtualDevices = prefs.showVirtualDevices
        preventFeedback = prefs.preventFeedback
        networkLatency = prefs.networkLatency
        userRemoteDesktopApps = prefs.remoteDesktopApps
        neverCaptureApps = prefs.neverCaptureApps
        remote = RemoteControl(model: self)
    }

    // MARK: - Derived

    var visibleSpeakers: [SpeakerModel] { speakers.filter { !$0.hidden } }
    var localSpeakers: [SpeakerModel] { visibleSpeakers.filter(\.isLocal) }
    var networkSpeakers: [SpeakerModel] { visibleSpeakers.filter { !$0.isLocal } }
    var playingCount: Int { speakers.filter { $0.phase == .playing }.count }
    var connectingCount: Int { speakers.filter { $0.phase == .connecting }.count }
    var reconnectingCount: Int { speakers.filter(\.isReconnecting).count }
    /// Network browsing started recently (shown as "Searching" next to the Network header).
    var isDiscoveringNetwork: Bool { !networkSearchSettled }
    /// What "mute original" should be right now.
    private var desiredMute: Bool { muteOriginal && speakers.contains(where: \.holdsMute) }

    /// Speakers that keep the Mac muted although nothing plays right now (shown in the footer).
    var mutedWhileReconnecting: [SpeakerModel] {
        guard originalMuted, playingCount == 0 else { return [] }
        return speakers.filter { $0.holdsMute && $0.phase != .playing }
    }

    func speaker(id: String) -> SpeakerModel? { speakers.first { $0.id == id } }

    /// The remote-desktop app the feedback guard keeps silent because of this speaker, if any
    /// (marked on the speaker's row).
    func feedbackLink(for s: SpeakerModel) -> FeedbackLink? { feedbackLinks.first { $0.speakerID == s.id } }

    // MARK: - Lifecycle

    /// Starts discovery and (optionally) restores the last source and transmitting speakers.
    func start(restore: Bool = true) {
        guard !started else { return }
        started = true
        Log.info("app", "starting with \(backend.name) backend")
        backend.onSpeakersChanged = { [weak self] in self?.syncSpeakers() }
        backend.startDiscovery()
        syncSpeakers()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            self?.networkSearchSettled = true
        }
        if restore && restoreOnLaunch { restoreState() }
        remote.startIfEnabled()
    }

    private func restoreState() {
        if let saved = prefs.source {
            Log.info("app", "restoring source \(saved.name)")
            // Never a permission prompt the user did not ask for: an undetermined permission ends
            // in the call-to-action state.
            selectSource(saved, userInitiated: false)
        }
        // Wanted until the user switches them off: speakers not discovered yet get placeholder rows.
        pendingRestore = Set(prefs.speakers.filter { $0.value.transmitting && !$0.value.hidden }.keys)
        guard !pendingRestore.isEmpty else { return }
        Log.info("app", "restoring \(pendingRestore.count) speaker(s)")
        syncSpeakers()
    }

    /// Stops every speaker and the source; keeps the persisted "transmitting" flags so the next
    /// launch restores them. Never waits more than ~3 s on a stuck speaker or source.
    func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        remote.shutdown()
        uiMeterWanted = false
        remoteLevelsWanted = false
        updateMeterTimer()
        delayTimer?.invalidate()
        delayTimer = nil
        authPollTask?.cancel()
        feedbackPollTask?.cancel()
        feedbackPollTask = nil
        pendingRestore.removeAll()
        var teardowns: [Task<Void, Never>] = []
        for s in speakers {
            s.generation += 1
            s.retryTask?.cancel()
            s.retryTask = nil
            if backend.isAwaitingPairingCode(s.info) { backend.cancelPairing(s.info) }     // the code leaves its screen
            if let managed = s.handle {
                teardowns.append(managed.beginStop())
                s.handle = nil
            }
            if let r = s.retiredStop { teardowns.append(r) }
            if s.isOn { s.phase = .off }
        }
        await engine.deactivateAll()
        detachSource()
        teardowns += retiredSourceStops
        retiredSourceStops.removeAll()
        backend.stopDiscovery()
        if !appliedSuppression.isEmpty {
            appliedSuppression = ProcessSet()
            teardowns.append(Task { [backend] in _ = await backend.applySuppression(ProcessSet()) })
        }
        let clean = await Self.wait(for: teardowns, timeout: 3)
        Log.info("app", clean ? "shut down cleanly" : "shut down; some speakers or the source did not stop within 3 s")
    }

    // MARK: - Source

    /// Starts capturing `selection` (nil stops capture). Re-selecting the source that is already
    /// capturing does nothing unless `restart`. Only `userInitiated` calls may show the system
    /// permission prompt.
    func selectSource(_ selection: SourceSelection?, restart: Bool = false, userInitiated: Bool = true) {
        guard !isShutDown else { return }
        if !restart, let selection, selection == source, isSourceActive {
            return
        }
        sourceGeneration += 1
        let gen = sourceGeneration
        authPollTask?.cancel()
        authPollTask = nil
        guard let selection else {
            Log.info("app", "capture stopped")
            source = nil
            prefs.source = nil
            sourceState = .none
            sourceAudioHost = nil
            meter.reset()
            detachSource()
            return
        }
        Log.info("app", "source → \(selection.name)")
        source = selection
        prefs.source = selection
        prefs.noteRecent(selection)
        recents = prefs.recents
        if case .application(let bundleID) = selection.spec {
            sourceAudioHost = backend.audioHostName(of: bundleID)
            if let host = sourceAudioHost { Log.info("app", "\(selection.name) runs inside \(host): everything \(host) plays is included") }
        } else {
            sourceAudioHost = nil
        }
        Task { await startCapture(selection, gen, userInitiated: userInitiated) }
        // The source may conflict with a playing speaker (it is the remote-desktop app showing it).
        if speakers.contains(where: needsFeedbackGuard) { scheduleFeedbackEvaluation() }
    }

    /// The call to action under a capture problem ("Try Again" / "Allow…"): a user action, so it
    /// may show the permission prompt.
    func retryCapture() {
        if let source { selectSource(source, restart: true, userInitiated: true) }
    }

    private var isSourceActive: Bool {
        switch sourceState {
        case .capturing, .starting, .requestingPermission, .waiting: return true
        case .none, .needsPermission, .failed: return false
        }
    }

    private func startCapture(_ selection: SourceSelection, _ gen: Int, userInitiated: Bool) async {
        let spec = selection.spec
        var auth = backend.captureAuthorization(for: spec)
        if auth == .undetermined && userInitiated {
            sourceState = .requestingPermission
            auth = await backend.requestCaptureAuthorization(for: spec)
            guard gen == sourceGeneration else { return }
        }
        guard auth == .authorized else {
            Log.warn("app", "capture permission \(auth == .undetermined ? "not requested yet" : "missing") for \(selection.name)")
            sourceState = .needsPermission(spec.permission, canAsk: auth == .undetermined)
            meter.reset()
            detachSource()
            pollAuthorization(gen, spec)
            return
        }
        sourceState = .starting
        let mute = desiredMute
        do {
            let inner = try backend.makeSource(spec, muteOriginal: mute, exclusions: captureExclusions)
            inner.onFailure = { [weak self] error in
                Task { @MainActor in self?.sourceFailed(gen, error) }
            }
            let reports = backend.observeStatus(of: inner) { [weak self] status in
                self?.sourceStatusChanged(gen, status)
            }
            let gated = GatedSource(inner)
            let previous = currentSource
            try engine.setSource(gated)
            if let stop = previous?.stopped { retiredSourceStops.append(stop) }
            currentSource = gated
            guard gen == sourceGeneration else { return }
            if originalMuted != mute { originalMuted = mute }
            muteHistory.append(mute)
            if !reports { sourceState = .capturing }
            Log.info("app", "capturing \(selection.name) (original output \(mute ? "muted" : "not muted"))")
        } catch {
            guard gen == sourceGeneration else { return }
            detachSource()
            sourceState = .failed(describeError(error))
            Log.error("app", "could not start \(selection.name): \(error)")
        }
    }

    private func sourceStatusChanged(_ gen: Int, _ status: SourceStatus) {
        guard gen == sourceGeneration, currentSource != nil else { return }
        switch (status, sourceState) {
        case (.running, .starting), (.running, .waiting):
            sourceState = .capturing
        case (.waiting(let why), .starting), (.waiting(let why), .capturing), (.waiting(let why), .waiting):
            sourceState = .waiting(why)
        case (.failed(let why), _):
            sourceFailed(gen, SinkDropout(reason: why))
        default:
            break       // `.recovering` is brief and silent; keep showing the current state
        }
    }

    private func sourceFailed(_ gen: Int, _ error: Error) {
        guard gen == sourceGeneration, isSourceActive else { return }
        Log.error("app", "source failed: \(error)")
        detachSource()
        sourceState = .failed(describeError(error))
    }

    /// Takes the current source out of the engine (non-blocking; see `GatedSource`).
    private func detachSource() {
        let previous = currentSource
        currentSource = nil
        try? engine.setSource(nil)
        if let stop = previous?.stopped { retiredSourceStops.append(stop) }
        if retiredSourceStops.count > 8 { retiredSourceStops.removeFirst(retiredSourceStops.count - 8) }
    }

    /// While a permission is missing, notices when the user grants it (System Settings, or the
    /// pending system dialog) and starts capturing without another click.
    private func pollAuthorization(_ gen: Int, _ spec: SourceSpec) {
        authPollTask?.cancel()
        let interval = retryPolicy.authorizationPoll * retryPolicy.timeScale
        authPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self, gen == self.sourceGeneration else { return }
                guard case .needsPermission = self.sourceState else { return }
                if self.backend.captureAuthorization(for: spec) == .authorized, let source = self.source {
                    Log.info("app", "capture permission granted; starting \(source.name)")
                    self.selectSource(source, restart: true, userInitiated: false)
                    return
                }
            }
        }
    }

    // MARK: - Muting follows speakers

    /// Applies `desiredMute` to the running source (live switch; restart only as a fallback).
    private func updateMute() {
        guard !isShutDown else { return }
        let want = desiredMute
        guard want != originalMuted else { return }
        originalMuted = want
        guard let current = currentSource else { return }      // the next start applies it
        muteHistory.append(want)
        Log.info("capture", want ? "muting the original output (a speaker plays)"
                                 : "un-muting the original output (no speaker wanted, or all failed for good)")
        if !backend.setMuteOriginal(want, on: current.inner), let source {
            selectSource(source, restart: true, userInitiated: false)
        }
    }

    private func setPhase(_ s: SpeakerModel, _ phase: SpeakerModel.Phase) {
        guard s.phase != phase else { return }
        let wasGuarded = isGuardedNow(s)
        s.phase = phase
        if phase == .playing && !s.hasPlayed { s.hasPlayed = true }
        if phase == .playing {
            s.playingSince = HostClock.now()
        } else {
            resetHealth(s)          // the hint is about the stream that is playing
        }
        updateMute()
        if wasGuarded != isGuardedNow(s) { scheduleFeedbackEvaluation() }
    }

    // MARK: - Speakers

    private func syncSpeakers() {
        let offered = backend.speakers
        let infos = offered.filter { showVirtualDevices || !$0.isVirtual }
        var existing = Dictionary(speakers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var result: [SpeakerModel] = []
        var reappeared: [SpeakerModel] = []
        var seen = Set<String>()
        for info in infos where seen.insert(info.id).inserted {
            if let model = existing.removeValue(forKey: info.id) {
                if model.info != info { model.info = info }
                if !model.isAvailable {
                    model.isAvailable = true
                    reappeared.append(model)
                }
                result.append(model)
            } else {
                result.append(SpeakerModel(info: info, prefs: prefs.speaker(info.id)))
            }
        }
        // Keep rows the user still wants although discovery lost them: an active sink reports the
        // outcome itself; a reconnecting speaker comes back when it reappears.
        for model in existing.values where model.handle != nil || model.isReconnecting || model.isWaiting {
            if model.isAvailable {
                model.isAvailable = false
                if model.handle == nil {
                    model.retryTask?.cancel()        // no point retrying until it is back
                    model.retryTask = nil
                }
            }
            result.append(model)
        }
        // Placeholders for speakers wanted since an earlier session that are not offered (yet).
        // (Offered-but-filtered ones — virtual devices while those are hidden — get none.)
        let present = Set(result.map(\.id))
        let offeredIDs = Set(offered.map(\.id))
        for id in pendingRestore.sorted() where !present.contains(id) && !offeredIDs.contains(id) {
            let p = prefs.speaker(id)
            let placeholder = SpeakerModel(info: Self.placeholderInfo(id, p), prefs: p)
            placeholder.isAvailable = false
            placeholder.wantsTransmit = true
            placeholder.phase = .waiting
            result.append(placeholder)
        }
        result.sort(by: Self.displayOrder)
        if result.map(ObjectIdentifier.init) != speakers.map(ObjectIdentifier.init) {
            speakers = result
        }
        // Back on the network / plugged in again: connect now rather than waiting for a backoff
        // timer or for the sink's own reconnect series (which may be sleeping between attempts).
        for model in reappeared where model.isReconnecting && model.wantsTransmit {
            Log.info("speakers", "\(model.name) is back: reconnecting now")
            model.generation += 1
            retire(model)
            beginAttempt(model, mayPrompt: false)
        }
        activatePendingRestores()
    }

    private static func displayOrder(_ a: SpeakerModel, _ b: SpeakerModel) -> Bool {
        if a.isLocal != b.isLocal { return a.isLocal }
        if a.info.sortRank != b.info.sortRank { return a.info.sortRank < b.info.sortRank }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    /// Remembered name / kind of a wanted speaker that has not appeared yet this session.
    private static func placeholderInfo(_ id: String, _ p: SpeakerPrefs) -> SpeakerInfo {
        let looksLikeAirPlay = id.range(of: "^[0-9A-Fa-f]{12}$", options: .regularExpression) != nil
        let kind = p.kind ?? (looksLikeAirPlay ? .airplay : .local)
        return SpeakerInfo(descriptor: SinkDescriptor(id: id, name: p.name ?? id, kind: kind, detail: SpeakerModel.waitingText),
                           icon: p.icon ?? (kind == .local ? .speaker : .airplay), sortRank: 20)
    }

    private func activatePendingRestores() {
        guard !pendingRestore.isEmpty else { return }
        for s in speakers where pendingRestore.contains(s.id) && s.isAvailable {
            pendingRestore.remove(s.id)
            if s.isWaiting {
                guard s.isActivatable else {
                    s.wantsTransmit = false
                    prefs.updateSpeaker(s.id) { $0.transmitting = false }
                    setPhase(s, .off)
                    continue
                }
                Log.info("app", "\(s.name) appeared: connecting")
                s.retryAttempt = 0
                setPhase(s, .connecting)
                // Not a user action: a missing password ends in "Password needed", never a sheet.
                beginAttempt(s, mayPrompt: false)
            } else if !s.isOn && s.isActivatable {
                Log.info("app", "restoring speaker \(s.name)")
                turnOn(s, mayPrompt: false)
            }
        }
    }

    func toggle(_ s: SpeakerModel) {
        if s.isOn { turnOff(s) } else { turnOn(s) }
    }

    /// Starts transmitting to the speaker (also used to retry after a failure). `mayPrompt`:
    /// the password sheet may appear on this Mac and the speaker may be asked to show a pairing
    /// code — only for a direct user action here (a click on the toggle or a menu item); false
    /// for launch restore and remote-control commands.
    func turnOn(_ s: SpeakerModel, mayPrompt: Bool = true) {
        guard !isShutDown, s.isAvailable, s.isActivatable, !s.isOn else { return }
        pendingRestore.remove(s.id)
        s.wantsTransmit = true
        s.hasPlayed = false
        let kind = s.info.descriptor.kind, icon = s.info.icon
        prefs.updateSpeaker(s.id) { $0.transmitting = true; $0.name = s.name; $0.kind = kind; $0.icon = icon }
        s.retryAttempt = 0
        s.pairingRounds = 0
        s.codePromptsThisClick = 0
        setPhase(s, .connecting)
        Log.info("speakers", "on: \(s.name) [\(s.id)]")
        beginAttempt(s, mayPrompt: mayPrompt)
    }

    func turnOff(_ s: SpeakerModel) {
        s.generation += 1
        s.retryTask?.cancel()
        s.retryTask = nil
        s.retryAttempt = 0
        pendingRestore.remove(s.id)
        s.wantsTransmit = false
        s.hasPlayed = false
        prefs.updateSpeaker(s.id) { $0.transmitting = false }
        if s.phase != .off { Log.info("speakers", "off: \(s.name)") }
        if backend.isAwaitingPairingCode(s.info) { backend.cancelPairing(s.info) }     // the code leaves its screen
        setPhase(s, .off)
        retire(s)
        if !s.isAvailable { syncSpeakers() }        // drop the row of a speaker that is gone
    }

    /// Forgets the speaker's stored AirPlay 2 pairing (it is switched off first); the next click
    /// makes it show a new code.
    func forgetPairing(_ s: SpeakerModel) {
        if s.isOn || s.failureReason != nil { turnOff(s) }
        backend.cancelPairing(s.info)
        backend.forgetPairing(s.info)
        s.hasStoredPairing = backend.hasStoredPairing(s.info)
        Log.info("speakers", "\(s.name): pairing forgotten")
    }

    /// Re-reads which speakers have a stored pairing (cheap; AirPlay 2 speakers only).
    func refreshPairingStatus() {
        for s in speakers where s.info.usesAirPlay2 {
            let paired = backend.hasStoredPairing(s.info)
            if s.hasStoredPairing != paired { s.hasStoredPairing = paired }
        }
    }

    func stopAllSpeakers() {
        for s in speakers where s.isOn || s.handle != nil || s.failureReason != nil { turnOff(s) }
    }

    func setVolume(_ s: SpeakerModel, _ volume: Float) {
        let v = min(max(volume, 0), 1)
        guard v != s.volume else { return }
        s.volume = v
        s.handle?.volume = v
        prefs.updateSpeaker(s.id) { $0.volume = v; $0.name = s.name }
    }

    func setSyncOffset(_ s: SpeakerModel, _ seconds: Double) {
        let v = min(max(seconds, Self.syncOffsetRange.lowerBound), Self.syncOffsetRange.upperBound)
        guard v != s.syncOffset else { return }
        s.syncOffset = v
        s.handle?.syncOffset = v
        prefs.updateSpeaker(s.id) { $0.syncOffset = v; $0.name = s.name }
        // A negative trim can raise the sink's requiredDelay.
        if s.handle != nil { refreshDelay() }
    }

    /// Hidden speakers leave the main list and stop transmitting.
    func setHidden(_ s: SpeakerModel, _ hidden: Bool) {
        guard hidden != s.hidden else { return }
        s.hidden = hidden
        prefs.updateSpeaker(s.id) { $0.hidden = hidden; $0.name = s.name }
        if hidden, s.isOn || s.failureReason != nil { turnOff(s) }
    }

    /// One connection attempt (first, retry, or after a reappearance). The phase is set by the caller.
    private func beginAttempt(_ s: SpeakerModel, mayPrompt: Bool) {
        s.retryTask?.cancel()
        s.retryTask = nil
        s.generation += 1
        let gen = s.generation
        s.connected = false
        s.attemptMayPrompt = mayPrompt
        s.attemptPassword = nil
        s.attemptUsedCode = false
        Task { await connect(s, gen) }
    }

    private func connect(_ s: SpeakerModel, _ gen: Int) async {
        var password: String?
        if s.info.requiresPassword || s.needsPassword {
            password = passwords.password(for: s.id)
            if password == nil {
                guard s.attemptMayPrompt, let prompt = passwordPrompt else {
                    needPassword(s, gen, describeError(SinkError.authenticationRequired))
                    return
                }
                guard let reply = await prompt(s) else {
                    guard s.generation == gen else { return }
                    s.generation += 1
                    s.wantsTransmit = false
                    prefs.updateSpeaker(s.id) { $0.transmitting = false }
                    setPhase(s, .off)
                    return
                }
                guard s.generation == gen else { return }
                password = reply.password
                passwords.setPassword(reply.password, for: s.id, remember: reply.remember)
            }
        }
        guard s.generation == gen else { return }
        s.attemptPassword = password

        // The speaker is showing a pairing code because the user's click asked for one (see
        // handleFailure): ask for it now. The waiting connection lives in the kit, so the new
        // sink below continues the pairing the old one started.
        var code: String?
        if s.attemptMayPrompt, let prompt = pairingCodePrompt, backend.isAwaitingPairingCode(s.info) {
            let request = PairingCodeRequest(speakerName: s.name, isTelevision: s.info.isTelevision,
                                             experimentalNote: s.info.experimentalNote,
                                             isRetry: s.codePromptsThisClick > 0,
                                             hint: backend.pairingCodeHint(for: s.info))
            pairingPrompts.append(request)
            s.codePromptsThisClick += 1
            Log.info("speakers", "\(s.name) shows a pairing code — asking for it")
            let reply = await prompt(s, request)?.filter(\.isNumber)
            guard s.generation == gen else { return }
            guard let reply, !reply.isEmpty else {
                Log.info("speakers", "\(s.name): pairing cancelled")
                backend.cancelPairing(s.info)
                s.generation += 1
                s.wantsTransmit = false
                prefs.updateSpeaker(s.id) { $0.transmitting = false }
                setPhase(s, .off)
                return
            }
            code = reply
        }
        s.attemptUsedCode = code != nil

        if let previous = s.retiredStop {
            await previous.value
            guard s.generation == gen else { return }
        }

        // Feedback guard first: a remote-desktop app that carries this speaker's sound back must
        // be paused (or the speaker refused) before the speaker can make a sound.
        if needsFeedbackGuard(s) && preventFeedback {
            await scheduleFeedbackEvaluation().value
            guard s.generation == gen, !isShutDown else { return }
        }

        let inner: AudioSink
        do {
            // Never make a speaker show a code nobody here can be asked for.
            let options = SinkOptions(networkBuffer: networkBuffer(for: s), password: password, pairingCode: code,
                                      mayShowPairingCode: s.attemptMayPrompt && pairingCodePrompt != nil)
            inner = try backend.makeSink(for: s.info, options: options)
            sinkCreatedAt[s.id] = HostClock.now()
        } catch {
            handleFailure(s, gen, error)
            return
        }
        inner.volume = s.volume
        inner.syncOffset = s.syncOffset
        let timeout = s.isLocal ? retryPolicy.localStartTimeout : retryPolicy.networkStartTimeout
        let managed = ManagedSink(inner: inner, startTimeout: timeout)
        inner.onStateChange = { [weak self, weak s] state in
            Task { @MainActor in
                guard let self, let s else { return }
                self.sinkStateChanged(s, gen, state)
            }
        }
        managed.onConnectResult = { [weak self, weak s, weak managed] error in
            guard let self, let s, let managed else { return }
            self.connectFinished(s, gen, managed, error)
        }
        s.handle = managed
        startDelayRefresh()
        do {
            try await engine.activate(managed)
            noteDelay()
        } catch {
            guard s.generation == gen else { return }
            handleFailure(s, gen, error)
        }
    }

    private func connectFinished(_ s: SpeakerModel, _ gen: Int, _ managed: ManagedSink, _ error: Error?) {
        guard s.generation == gen, s.handle === managed else { return }
        if let error {
            handleFailure(s, gen, error)
            return
        }
        if case .failed(let reason) = managed.state {
            // Failed between returning from start and this callback.
            handleFailure(s, gen, managed.failureCause ?? SinkDropout(reason: reason))
            return
        }
        Log.info("speakers", "playing: \(s.name)")
        s.connected = true
        s.retryAttempt = 0
        s.needsPassword = false
        s.pairingRounds = 0
        if s.info.usesAirPlay2 { s.hasStoredPairing = backend.hasStoredPairing(s.info) }
        setPhase(s, .playing)
        refreshDelay()
    }

    private func sinkStateChanged(_ s: SpeakerModel, _ gen: Int, _ state: SinkState) {
        // Before the initial `start` returned, `connectFinished` decides.
        guard s.generation == gen, let managed = s.handle, s.connected else { return }
        switch state {
        case .failed(let reason):
            handleFailure(s, gen, managed.failureCause ?? SinkDropout(reason: reason))
        case .connecting:
            // The sink re-establishes its connection by itself.
            if s.phase == .playing { setPhase(s, .reconnecting("Connection interrupted")) }
        case .playing:
            if s.isReconnecting {
                Log.info("speakers", "playing again: \(s.name)")
                s.retryAttempt = 0
                setPhase(s, .playing)
                refreshDelay()
            }
        case .idle:
            handleFailure(s, gen, SinkDropout(reason: "Disconnected"))
        }
    }

    /// Decides what a failed attempt / dropped speaker does next (typed `SinkError` causes).
    private func handleFailure(_ s: SpeakerModel, _ gen: Int, _ error: Error) {
        guard s.generation == gen, !isShutDown else { return }
        s.generation += 1
        // An AirPlay 2 speaker without a password pairs with a code even when the sink cannot say
        // so (its own reconnect after a dropout found the pairing gone).
        let credential = s.handle?.credentialRequest
            ?? (s.info.usesAirPlay2 && !s.info.requiresPassword ? .pairingCode : nil)
        // Failed after it had started playing: what follows is an automatic reconnect.
        let wasPlaying = s.connected
        retire(s)
        let reason = describeError(error)
        switch error as? SinkError {
        case .authenticationRequired? where credential == .pairingCode:
            // A user-started attempt made the speaker show a code (or found it had forgotten this
            // Mac): go round again — the next attempt asks for the code first. A stop() of the old
            // sink keeps the waiting connection for the new one.
            if s.attemptMayPrompt && !wasPlaying && pairingCodePrompt != nil && s.pairingRounds < Self.maxPairingRounds {
                s.pairingRounds += 1
                beginAttempt(s, mayPrompt: true)
                return
            }
            settlePairingNeeded(s, s.pairingRounds >= Self.maxPairingRounds ? SpeakerModel.pairingUnfinishedText : SpeakerModel.pairingNeededText)
        case .authenticationFailed? where s.attemptUsedCode || credential == .pairingCode:
            // Wrong code. The speaker counts failed attempts: nothing is retried by itself; the
            // next click shows a new code.
            settlePairingNeeded(s, s.attemptUsedCode && !wasPlaying ? SpeakerModel.codeRejectedText : SpeakerModel.pairingNeededText)
        case .authenticationRequired?:
            s.needsPassword = true
            if s.attemptMayPrompt && s.attemptPassword == nil && passwordPrompt != nil {
                Log.info("speakers", "\(s.name) needs a password")
                beginAttempt(s, mayPrompt: true)
                return
            }
            settlePasswordNeeded(s, reason)
        case .authenticationFailed?:
            passwords.removePassword(for: s.id)
            s.needsPassword = true
            settlePasswordNeeded(s, reason)
        case .unsupported?:
            s.wantsTransmit = false
            prefs.updateSpeaker(s.id) { $0.transmitting = false }
            settleFailed(s, reason)
        case .busy?:
            scheduleRetry(s, reason, busy: true)
        case nil where s.info.usesAirPlay2 && backend.isProtocolError(error):
            // The AirPlay 2 path is not proven on Apple hardware yet: a reply it does not expect
            // is shown on the row, never retried by itself against the real device.
            s.wantsTransmit = false
            prefs.updateSpeaker(s.id) { $0.transmitting = false }
            settleFailed(s, reason)
        default:
            scheduleRetry(s, reason, busy: false)
        }
    }

    /// The speaker needs a password that only the user can give: wait in "Password needed".
    private func needPassword(_ s: SpeakerModel, _ gen: Int, _ reason: String) {
        guard s.generation == gen else { return }
        s.generation += 1
        retire(s)
        settlePasswordNeeded(s, reason)
    }

    private func settlePasswordNeeded(_ s: SpeakerModel, _ reason: String) {
        Log.info("speakers", "\(s.name): password needed (\(reason)) — waiting for the user")
        s.retryAttempt = 0
        setPhase(s, .passwordNeeded(reason))
    }

    private func settlePairingNeeded(_ s: SpeakerModel, _ reason: String) {
        Log.info("speakers", "\(s.name): \(reason) — waiting for the user to pair it")
        // Nobody will be asked for a code now: it must not stay on the speaker's screen.
        if backend.isAwaitingPairingCode(s.info) { backend.cancelPairing(s.info) }
        s.retryAttempt = 0
        s.pairingRounds = 0
        setPhase(s, .pairingNeeded(reason))
    }

    private func settleFailed(_ s: SpeakerModel, _ reason: String) {
        Log.warn("speakers", "failed: \(s.name): \(reason)")
        s.retryAttempt = 0
        setPhase(s, .failed(reason))
    }

    private func scheduleRetry(_ s: SpeakerModel, _ reason: String, busy: Bool) {
        s.retryAttempt += 1
        setPhase(s, .reconnecting(reason))
        s.retryTask?.cancel()
        s.retryTask = nil
        guard s.isAvailable else {
            Log.info("speakers", "\(s.name) is gone (\(reason)); reconnecting when it reappears")
            return
        }
        let delay = retryPolicy.delay(attempt: s.retryAttempt, busy: busy)
        Log.info("speakers", String(format: "%@: %@ — retry %d in %.1f s", s.name, reason, s.retryAttempt, delay))
        let gen = s.generation
        s.retryTask = Task { [weak self, weak s] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let s, s.generation == gen, s.isReconnecting, s.wantsTransmit,
                  s.isAvailable else { return }
            self.beginAttempt(s, mayPrompt: false)
        }
    }

    /// Detaches the current sink: starts its teardown now and removes it from the engine.
    private func retire(_ s: SpeakerModel) {
        guard let managed = s.handle else { return }
        s.handle = nil
        s.connected = false
        Log.debug("speakers", "detaching \(s.name) sink (\(ObjectIdentifier(managed.inner).debugDescription))")
        s.retiredStop = managed.beginStop()
        let id = managed.descriptor.id
        Task {
            if engine.activeSinks[id] === managed { await engine.deactivate(id: id) }
            noteDelay()
        }
    }

    // MARK: - Feedback guard

    /// Built-in remote-desktop apps plus the user's additions.
    var remoteDesktopApps: [RemoteDesktopApp] {
        RemoteDesktopApp.builtIn + userRemoteDesktopApps
            .filter { id in !RemoteDesktopApp.builtIn.contains { $0.bundleID == id } }
            .map { RemoteDesktopApp(bundleID: $0, name: Self.appName($0), mediaHelpers: backend.mediaHelpers(of: $0)) }
    }

    /// Adds a remote-desktop app by bundle id. False if it is not a plausible id or already listed.
    @discardableResult
    func addRemoteDesktopApp(_ bundleID: String) -> Bool {
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FeedbackGuard.isValidBundleID(id), !remoteDesktopApps.contains(where: { $0.bundleID == id }) else { return false }
        userRemoteDesktopApps.append(id)
        prefs.remoteDesktopApps = userRemoteDesktopApps
        Log.info("feedback", "remote-desktop app added: \(id)")
        feedbackSettingsChanged()
        return true
    }

    func removeRemoteDesktopApp(_ bundleID: String) {
        guard userRemoteDesktopApps.contains(bundleID) else { return }
        userRemoteDesktopApps.removeAll { $0 == bundleID }
        prefs.remoteDesktopApps = userRemoteDesktopApps
        feedbackSettingsChanged()
    }

    /// Adds an app that System-Wide Audio never captures. False if implausible or already listed.
    @discardableResult
    func addNeverCaptureApp(_ bundleID: String) -> Bool {
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FeedbackGuard.isValidBundleID(id), !neverCaptureApps.contains(id) else { return false }
        neverCaptureApps.append(id)
        prefs.neverCaptureApps = neverCaptureApps
        Log.info("capture", "never capture in System-Wide Audio: \(id)")
        applyCaptureExclusions()
        return true
    }

    func removeNeverCaptureApp(_ bundleID: String) {
        guard neverCaptureApps.contains(bundleID) else { return }
        neverCaptureApps.removeAll { $0 == bundleID }
        prefs.neverCaptureApps = neverCaptureApps
        applyCaptureExclusions()
    }

    static func appName(_ bundleID: String) -> String {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName { return running }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    /// What the current source must not capture: paused remote-desktop apps, and for
    /// System-Wide Audio the user's never-capture list.
    private var captureExclusions: ProcessSet {
        var set = appliedSuppression
        if source?.spec == .systemWide { set.bundleIDs.formUnion(neverCaptureApps) }
        return set
    }

    private func applyCaptureExclusions() {
        if let current = currentSource { _ = backend.setExclusions(captureExclusions, on: current.inner) }
    }

    private func feedbackSettingsChanged() {
        hostAddresses.removeAll()
        scheduleFeedbackEvaluation()
    }

    /// A network speaker on another host (speakers on this Mac are covered by the capture's own
    /// receiver exclusion).
    private func needsFeedbackGuard(_ s: SpeakerModel) -> Bool { !s.isLocal && !s.info.isThisMac }

    /// Active or connecting: the guard must hold for it.
    private func isGuardedNow(_ s: SpeakerModel) -> Bool {
        guard needsFeedbackGuard(s) else { return false }
        switch s.phase {
        case .connecting, .playing, .reconnecting: return true
        case .off, .waiting, .failed, .passwordNeeded, .pairingNeeded: return false
        }
    }

    private var sourceBundleID: String? {
        if case .application(let id) = source?.spec { return id }
        return nil
    }

    /// Queues one evaluation after any already queued (they never overlap).
    @discardableResult
    private func scheduleFeedbackEvaluation() -> Task<Void, Never> {
        let previous = feedbackChain
        let task = Task { [weak self] in
            await previous?.value
            await self?.evaluateFeedback()
        }
        feedbackChain = task
        return task
    }

    private func evaluateFeedback() async {
        guard !isShutDown else { return }
        let active = preventFeedback ? speakers.filter(isGuardedNow) : []
        var decision = FeedbackDecision()
        if !active.isEmpty {
            var guarded: [GuardedSpeaker] = []
            for s in active {
                guarded.append(GuardedSpeaker(id: s.id, name: s.name, addresses: await hostAddresses(of: s)))
            }
            let apps = remoteDesktopApps
            let processes = await backend.inspectProcesses(apps: Set(apps.map(\.bundleID)), helpers: Set(apps.flatMap(\.mediaHelpers)))
            guard !isShutDown else { return }
            decision = FeedbackGuard.decide(speakers: guarded, apps: apps, processes: processes, sourceBundleID: sourceBundleID)
        }
        for c in decision.conflicts {
            if let s = speaker(id: c.speakerID), s.isOn { refuse(s, FeedbackGuard.conflictReason(c)) }
        }
        if decision.suppressed != appliedSuppression {
            let status = await backend.applySuppression(decision.suppressed)
            appliedSuppression = decision.suppressed
            suppressionHistory.append((HostClock.now(), decision.suppressed))
            if feedbackProblem != status.problem { feedbackProblem = status.problem }
            if decision.suppressed.isEmpty {
                Log.info("feedback", "nothing paused any more")
            } else {
                Log.info("feedback", "paused \(decision.links.map { "\($0.appName) (carries \($0.speakerName))" }); muted pids \(status.mutedPIDs)"
                         + (status.problem.map { "; problem: \($0)" } ?? ""))
            }
            applyCaptureExclusions()
        }
        if decision.links != feedbackLinks { feedbackLinks = decision.links }
        updateFeedbackPoll(active: !active.isEmpty)
    }

    /// All known addresses of a speaker's host. Resolution runs in the background and is
    /// re-done every `addressRefresh` (every 2 s while nothing resolved); the answers are kept as
    /// a union, since a host on several interfaces may not answer on all of them every time.
    /// Only the very first lookup is waited for, at most 1.5 s, so that a speaker never starts
    /// before the guard could decide — and an unresolvable host never stalls the guard.
    private func hostAddresses(of s: SpeakerModel) async -> Set<String> {
        let cached = hostAddresses[s.id]
        let age = HostClock.now() - (cached?.resolvedAt ?? 0)
        let refresh = (cached?.addresses.isEmpty ?? true) ? 2.0 : retryPolicy.addressRefresh
        if (cached == nil || age > refresh * retryPolicy.timeScale) && !resolving.contains(s.id) {
            resolving.insert(s.id)
            let info = s.info, id = s.id, name = s.name
            Task { [weak self, backend] in
                let fresh = await backend.resolveAddresses(of: info)
                guard let self else { return }
                self.resolving.remove(id)
                let before = self.hostAddresses[id]?.addresses ?? []
                let merged = before.union(fresh)
                self.hostAddresses[id] = (merged, HostClock.now())
                if merged != before { Log.info("feedback", "\(name) host addresses: \(merged.sorted())") }
            }
        }
        if cached == nil {
            let deadline = HostClock.now() + 1.5
            while resolving.contains(s.id) && HostClock.now() < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        return hostAddresses[s.id]?.addresses ?? []
    }

    private func updateFeedbackPoll(active: Bool) {
        if active, feedbackPollTask == nil, !isShutDown {
            let interval = retryPolicy.feedbackPoll * retryPolicy.timeScale
            feedbackPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(interval))
                    guard !Task.isCancelled, let self else { return }
                    await self.scheduleFeedbackEvaluation().value
                }
            }
        } else if !active, let task = feedbackPollTask {
            task.cancel()
            feedbackPollTask = nil
        }
    }

    /// Stops a speaker the guard cannot allow; the reason stays on its row until the user acts.
    private func refuse(_ s: SpeakerModel, _ reason: String) {
        Log.warn("feedback", "refusing \(s.name): \(reason)")
        s.generation += 1
        s.retryTask?.cancel()
        s.retryTask = nil
        s.wantsTransmit = false
        s.hasPlayed = false
        prefs.updateSpeaker(s.id) { $0.transmitting = false }
        retire(s)
        settleFailed(s, reason)
    }

    // MARK: - Presentation delay

    private func refreshDelay() {
        engine.refreshPresentationDelay()
        noteDelay()
    }

    /// Takes the engine's delay and works out which speaker sets it.
    private func noteDelay() {
        let d = engine.context.presentationDelay
        if presentationDelay != d { presentationDelay = d }
        var entries: [DelayEntry] = []
        for s in speakers {
            guard let handle = s.handle, engine.activeSinks[s.id] === handle else { continue }
            let required = handle.requiredDelay
            let cause: DelaySource.Cause
            if let kind = s.info.networkClass {
                let chosen = s.networkBufferOverride ?? networkLatency.buffer(for: kind)
                if required > chosen + 0.001 {
                    cause = .speakerMinimum(configured: chosen)
                } else {
                    cause = s.networkBufferOverride != nil ? .speakerSetting : .preset(networkLatency)
                }
            } else {
                cause = .deviceLatency(transport: s.info.descriptor.detail.components(separatedBy: " · ").first ?? "")
            }
            entries.append(DelayEntry(source: DelaySource(speakerID: s.id, speakerName: s.name, required: required, cause: cause)))
        }
        // Largest first; on a tie, a speaker that already plays names the delay.
        let playing = Set(speakers.filter { $0.phase == .playing }.map(\.id))
        entries.sort { a, b in
            if abs(a.source.required - b.source.required) > 0.0005 { return a.source.required > b.source.required }
            return playing.contains(a.id) && !playing.contains(b.id)
        }
        // The base delay wins when nothing needs more.
        let top = entries.first.map(\.source).flatMap { $0.required + engine.captureAllowance >= engine.baseDelay - 0.0005 ? $0 : nil }
        if delayEntries != entries { delayEntries = entries }
        if delaySource != top { delaySource = top }
    }

    // MARK: - Network buffers

    /// The buffer a network speaker gets: its own setting or the preset, never below what the
    /// speaker is known to need. Nil for local devices.
    func networkBuffer(for s: SpeakerModel) -> Double? {
        guard let kind = s.info.networkClass else { return nil }
        let chosen = s.networkBufferOverride ?? networkLatency.buffer(for: kind)
        return max(chosen, s.info.minimumNetworkBuffer ?? 0)
    }

    /// The preset's buffer for this speaker (what "Use the default" gives it).
    func presetBuffer(for s: SpeakerModel) -> Double? {
        guard let kind = s.info.networkClass else { return nil }
        return max(networkLatency.buffer(for: kind), s.info.minimumNetworkBuffer ?? 0)
    }

    /// Per-speaker buffer (seconds, clamped to `NetworkLatency.overrideRange`); nil = use the
    /// preset. Applies to a playing speaker at once.
    func setNetworkBuffer(_ s: SpeakerModel, _ seconds: Double?) {
        guard s.info.networkClass != nil else { return }
        let r = NetworkLatency.overrideRange
        let v = seconds.map { (min(max($0, r.lowerBound), r.upperBound) * 1000).rounded() / 1000 }
        guard v != s.networkBufferOverride else { return }
        s.networkBufferOverride = v
        prefs.updateSpeaker(s.id) { $0.networkBuffer = v; $0.name = s.name }
        Log.info("speakers", "\(s.name): buffer \(v.map { NetworkLatency.milliseconds($0) } ?? "from the preset")")
        resetHealth(s)
        applyNetworkBuffer(s)
        refreshDelay()
    }

    /// New buffers for every registered network sink, then the engine's delay: the streams
    /// re-anchor to it while they play (no restart; a longer delay never replays programme).
    private func applyNetworkBuffers() {
        for s in speakers {
            resetHealth(s)
            applyNetworkBuffer(s)
        }
        refreshDelay()
    }

    private func applyNetworkBuffer(_ s: SpeakerModel) {
        guard let handle = s.handle, let buffer = networkBuffer(for: s) else { return }
        if handle.networkBuffer != buffer { handle.networkBuffer = buffer }
    }

    // MARK: - Latency hint

    /// Samples each playing network stream's counters and keeps a quiet note on the row while it
    /// shows gaps (unrecovered packets, real resends, audio sent before it was captured) and a
    /// higher buffer exists. Never changes anything by itself.
    private func sampleStreamHealth() {
        let now = HostClock.now()
        let scale = retryPolicy.timeScale
        for s in speakers where s.info.networkClass != nil {
            if s.phase == .playing, let h = s.handle?.streamHealth, now - s.playingSince >= retryPolicy.healthSettle * scale {
                if let last = s.healthSamples.last?.health, h.packetsSent < last.packetsSent || h.reanchors != last.reanchors {
                    s.healthSamples.removeAll()          // new session, or a re-anchor: start over
                }
                s.healthSamples.append((now, h))
                s.healthSamples.removeAll { now - $0.time > retryPolicy.healthWindow * scale }
                if let first = s.healthSamples.first?.health {
                    switch Self.streamTrouble(from: first, to: h) {
                    case .gaps?: s.lastStruggleAt = now; s.lastGapsAt = now
                    case .loss?: s.lastStruggleAt = now
                    case nil: break
                    }
                }
            } else if s.phase != .playing {
                s.healthSamples.removeAll()
            }
            updateLatencyHint(s, now: now)
        }
    }

    enum StreamTrouble { case gaps, loss }

    /// Gaps: packets the receiver never got (asked for too late) or audio sent before it was
    /// captured. Loss: a burst of resends (≥ 10 and ≥ 1 % of what was sent) that arrived in
    /// time — the buffer is being leaned on. Receivers that re-request everything are ignored.
    static func streamTrouble(from a: StreamHealth, to b: StreamHealth) -> StreamTrouble? {
        if b.unrecovered > a.unrecovered || b.lateFilled - a.lateFilled >= 3 { return .gaps }
        let sent = b.packetsSent - a.packetsSent
        let resent = b.packetsResent - a.packetsResent
        return !b.resendsAreNoise && resent >= max(10, sent / 100) ? .loss : nil
    }

    private func updateLatencyHint(_ s: SpeakerModel, now: Double) {
        var hint: String?
        if let at = s.lastStruggleAt, now - at < retryPolicy.hintHold * retryPolicy.timeScale,
           let kind = s.info.networkClass, let buffer = networkBuffer(for: s),
           buffer < NetworkLatency.standard.buffer(for: kind) - 0.001 {
            let gaps = s.lastGapsAt.map { now - $0 < retryPolicy.hintHold * retryPolicy.timeScale } ?? false
            hint = gaps ? "Gaps at a \(NetworkLatency.format(buffer)) buffer — try a higher latency"
                        : "Losing packets at \(NetworkLatency.format(buffer)) — try a higher latency"
        }
        if s.latencyHint != hint { s.latencyHint = hint }
    }

    private func resetHealth(_ s: SpeakerModel) {
        s.healthSamples.removeAll()
        s.lastStruggleAt = nil
        s.lastGapsAt = nil
        if s.latencyHint != nil { s.latencyHint = nil }
    }

    /// A playing sink's `requiredDelay` can change (device latency report, receiver latency,
    /// negative trim); poll it while any sink is registered (also samples stream health).
    private func startDelayRefresh() {
        guard delayTimer == nil, !isShutDown else { return }
        let timer = Timer(timeInterval: retryPolicy.delayRefresh * retryPolicy.timeScale, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.delayTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        delayTimer = timer
    }

    private func delayTick() {
        refreshDelay()
        sampleStreamHealth()
        if engine.activeSinks.isEmpty {
            delayTimer?.invalidate()
            delayTimer = nil
        }
    }

    // MARK: - Meter & statistics

    /// The level meter in the main window is on screen.
    func setMeterRunning(_ running: Bool) {
        uiMeterWanted = running
        updateMeterTimer()
    }

    /// A remote subscribed to the level stream.
    func setRemoteLevelsWanted(_ wanted: Bool) {
        remoteLevelsWanted = wanted
        remotePeak = (0, 0)
        updateMeterTimer()
    }

    /// One timer feeds both consumers: `takePeak` resets the engine meter's hold, so only one
    /// reader may call it.
    private func updateMeterTimer() {
        let running = (uiMeterWanted || remoteLevelsWanted) && !isShutDown
        if running, meterTimer == nil {
            lastMeterTick = HostClock.now()
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.meterTick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            meterTimer = timer
        } else if !running, let timer = meterTimer {
            timer.invalidate()
            meterTimer = nil
        }
    }

    private func meterTick() {
        let now = HostClock.now()
        let dt = min(now - lastMeterTick, 0.25)
        lastMeterTick = now
        let peak = engine.meter.takePeak()
        if uiMeterWanted {
            meter.ingest(peakLeft: peak.left, peakRight: peak.right, dt: dt)
        }
        if remoteLevelsWanted {
            // The server samples at 10 Hz: hand it the peak of the last ~100 ms.
            remotePeak = (max(remotePeak.left, peak.left), max(remotePeak.right, peak.right))
            remoteTicks += 1
            if remoteTicks >= 3 {
                remote.publishLevels(left: remotePeak.left, right: remotePeak.right)
                remotePeak = (0, 0)
                remoteTicks = 0
            }
        }
    }

    func refreshStatistics() {
        refreshPairingStatus()
        for s in speakers {
            let text: String
            if let handle = s.handle {
                text = handle.statistics
            } else if let reason = s.reconnectReason {
                text = "Reconnecting — \(reason)"
            } else if s.isWaiting {
                text = SpeakerModel.waitingText
            } else {
                text = "Not playing"
            }
            if s.statistics != text { s.statistics = text }
        }
    }

    var sourceStateDescription: String {
        switch sourceState {
        case .none: return "not capturing"
        case .requestingPermission: return "waiting for permission"
        case .needsPermission(_, let canAsk): return canAsk ? "permission not requested yet" : "permission missing"
        case .starting: return "starting"
        case .capturing: return "capturing"
        case .waiting(let why): return "waiting — \(why)"
        case .failed(let reason): return "failed — \(reason)"
        }
    }

    func statisticsReport() -> String {
        refreshStatistics()
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "dev"
        let build = (info?["CFBundleVersion"] as? String) ?? "0"
        var lines = [
            "SyncCast \(version) (\(build)) — \(ISO8601DateFormatter().string(from: Date()))",
            "Backend: \(backend.name)",
            "Source: \(source?.name ?? "none") — \(sourceStateDescription)\(originalMuted ? " · original output muted" : "")",
            String(format: "Presentation delay: %.0f ms", presentationDelay * 1000)
                + (delaySource.map { " · set by \($0.speakerName) (\($0.causeText))" } ?? "")
                + " · network speaker latency: \(networkLatency.title)",
            "Feedback guard: " + (!preventFeedback ? "off"
                : feedbackLinks.isEmpty ? "on, nothing to pause"
                : feedbackLinks.map { "\($0.appName) paused (carries \($0.speakerName))" }.joined(separator: "; ")
                  + (appliedSuppression.pids.isEmpty ? "" : " · pids \(appliedSuppression.pids.sorted())")
                  + (feedbackProblem.map { " · \($0)" } ?? "")),
            remote.isRunning
                ? "Remote control: on, port \(remote.port.map(String.init) ?? "?") · \(remote.connectedCount) connected · \(remote.pairedCount) paired"
                : "Remote control: \(remote.isEnabled ? "on but not running — \(remote.problem ?? "starting")" : "off")",
        ]
        for s in speakers {
            lines.append("")
            lines.append("\(s.name) [\(s.info.descriptor.kind.rawValue) \(s.id)]")
            var flags = "\(s.phaseDescription) · volume \(Int((s.volume * 100).rounded()))% · sync \(Self.formatOffset(s.syncOffset))"
            if s.hidden { flags += " · hidden" }
            if !s.isAvailable { flags += " · not available" }
            if s.info.usesAirPlay2 { flags += s.hasStoredPairing ? " · AirPlay 2, paired" : " · AirPlay 2, not paired" }
            if let reason = s.info.unsupportedReason { flags += " · unsupported: \(reason)" }
            lines.append("  " + flags)
            lines.append("  " + s.statistics)
            if let buffer = networkBuffer(for: s) {
                lines.append("  buffer \(NetworkLatency.milliseconds(buffer))" + (s.networkBufferOverride != nil ? " (own setting)" : " (\(networkLatency.title))")
                             + (s.latencyHint.map { " · \($0)" } ?? ""))
            }
        }
        return lines.joined(separator: "\n")
    }

    static func formatOffset(_ seconds: Double) -> String {
        let ms = Int((seconds * 1000).rounded())
        if ms == 0 { return "0 ms" }
        return ms > 0 ? "+\(ms) ms" : "−\(-ms) ms"
    }

    // MARK: - Helpers

    private static func wait(for tasks: [Task<Void, Never>], timeout: Double) async -> Bool {
        guard !tasks.isEmpty else { return true }
        return await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Bool) -> Void = { value in
                let first = done.withLock { flag -> Bool in
                    defer { flag = true }
                    return !flag
                }
                if first { continuation.resume(returning: value) }
            }
            Task.detached {
                for t in tasks { await t.value }
                finish(true)
            }
            Task.detached {
                try? await Task.sleep(for: .seconds(timeout))
                finish(false)
            }
        }
    }
}

/// A user-presentable one-liner for an error from a kit.
func describeError(_ error: Error) -> String {
    if let localized = error as? LocalizedError, let text = localized.errorDescription { return text }
    let ns = error as NSError
    if ns.userInfo[NSLocalizedDescriptionKey] != nil { return ns.localizedDescription }
    // Bridged plain Swift errors have domains like "Module.Type" and useless descriptions.
    if ns.domain.contains(".") && !ns.domain.hasPrefix("com.apple") { return String(describing: error) }
    return ns.localizedDescription
}
