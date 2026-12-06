import AirPlayKit
import AppKit
import SyncCastCore

/// Stand-in for the audio kits: fake applications, input devices and speakers of every kind,
/// a synthetic source that feeds real (inaudible — nothing reaches hardware) audio into the real
/// `SyncEngine`, and sinks that follow the `AudioSink` contract without touching any device.
@MainActor
final class MockBackend: Backend {
    struct Configuration {
        /// Multiplies every simulated delay (connects, discovery, permission prompt).
        var timeScale: Double = 1
        var systemAudioAuthorization: CaptureAuthorization = .authorized
        var microphoneAuthorization: CaptureAuthorization = .authorized
        /// What the simulated permission prompt answers.
        var promptAnswer: CaptureAuthorization = .authorized
        /// Network speakers show up one by one within this many seconds.
        var discoverySpread: Double = 1.6
        /// Per-speaker overrides of the default behaviour (keyed by speaker id).
        var behaviorOverrides: [String: MockSink.Behavior] = [:]
        /// The synthetic source reports a failure after this many seconds.
        var sourceFailsAfter: Double?
        /// Speakers discovery does not find (self-test: remembered speakers that are away).
        var withheld: Set<String> = []
        /// Feedback guard: the process table `inspectProcesses` answers with, and each network
        /// speaker's host addresses.
        var processes: [ProcessFact] = []
        var hostAddresses: [String: Set<String>] = [:]
        /// What `applySuppression` reports as a problem (e.g. no permission).
        var suppressionProblem: String?

        static let interactive = Configuration()
        static let snapshot = Configuration(timeScale: 1, discoverySpread: 0,
                                            behaviorOverrides: [MockBackend.slowID: .init(connectDelay: 600, requiredDelay: 2.0)])
        static let selftest = Configuration(timeScale: 0.05)
    }

    nonisolated static let builtInID = "mock.local.builtin"
    nonisolated static let displayID = "mock.local.display"
    nonisolated static let usbID = "mock.local.usb"
    nonisolated static let bluetoothID = "mock.local.bluetooth"
    nonisolated static let virtualID = "mock.local.loopback"
    /// An AirPlay 2 Mac receiver that admits only its owner's devices.
    nonisolated static let unsupportedID = "mock.airplay.study-imac"
    /// An AirPlay 2 Apple TV that pairs once with a code shown on the TV.
    nonisolated static let pairingTVID = "mock.airplay.den-tv"
    nonisolated static let homePodID = "mock.airplay.livingroom"
    nonisolated static let expressID = "mock.airplay.kitchen"
    nonisolated static let slowID = "mock.airplay.bedroom-tv"
    nonisolated static let satelliteID = "mock.airplay.office-satellite"
    nonisolated static let failingID = "mock.airplay.garage"
    nonisolated static let passwordID = "mock.airplay.studio"
    nonisolated static let longNameID = "mock.airplay.hallway"
    nonisolated static let mockPassword = "synccast"
    /// A Chromium web-app shim whose audio is rendered by its browser.
    nonisolated static let webAppID = "com.google.Chrome.app.mockmusic"

    let name = "Mock"
    var configuration: Configuration
    let effects: EffectsControl
    var onSpeakersChanged: (() -> Void)?

    private(set) var speakers: [SpeakerInfo] = []
    private var discoveryTasks: [Task<Void, Never>] = []
    private var discovering = false
    /// Sinks created so far (the self-test inspects them).
    private(set) var createdSinks: [MockSink] = []
    private(set) var createdSources: [SyntheticSource] = []
    private(set) var lastMuteOriginal: Bool?
    /// Live "mute original" switches across all sources, oldest first.
    private(set) var muteSwitches: [Bool] = []
    /// Upcoming connection attempts per speaker that fail with `SinkError.unreachable`.
    var flakyAttempts: [String: Int] = [:]
    /// Number of `requestCaptureAuthorization` calls (the permission prompt).
    private(set) var authorizationRequests = 0
    /// Exclusions each created source started with, and live exclusion changes, oldest first.
    private(set) var sourceExclusions: [ProcessSet] = []
    private(set) var exclusionChanges: [ProcessSet] = []
    /// Every suppression applied, with the host time.
    private(set) var suppressions: [(time: Double, set: ProcessSet)] = []
    private(set) var currentSuppression = ProcessSet()
    private(set) var inspections = 0
    /// Simulated AirPlay 2 pairing state (codes shown, paired speakers); pass the same one to a
    /// second backend to simulate a relaunch.
    let pairing: MockPairing

    init(configuration: Configuration, pairing: MockPairing = MockPairing()) {
        self.configuration = configuration
        self.pairing = pairing
        effects = MockEffectsChain()
    }

    // MARK: Sources

    func runningApplications() -> [CapturableAppInfo] {
        let apps: [(String, String, String, Bool)] = [
            ("com.apple.Music", "Music", "/System/Applications/Music.app", true),
            ("com.apple.Safari", "Safari", "/Applications/Safari.app", true),
            ("com.apple.podcasts", "Podcasts", "/System/Applications/Podcasts.app", false),
            ("com.apple.TV", "TV", "/System/Applications/TV.app", false),
            ("com.apple.QuickTimePlayerX", "QuickTime Player", "/System/Applications/QuickTime Player.app", false),
            ("com.apple.FaceTime", "FaceTime", "/System/Applications/FaceTime.app", false),
            ("com.apple.MobileSMS", "Messages", "/System/Applications/Messages.app", false),
            ("com.apple.VoiceMemos", "Voice Memos", "/System/Applications/VoiceMemos.app", false),
            (Self.webAppID, "Web Radio", "/Applications/Chrome Apps.localized/Web Radio.app", true),
            ("com.apple.ScreenSharing", "Screen Sharing", "/System/Applications/Utilities/Screen Sharing.app", false),
        ]
        return apps.enumerated().map { index, app in
            CapturableAppInfo(bundleID: app.0, name: app.1, bundleURL: URL(fileURLWithPath: app.2),
                              pid: pid_t(4100 + index * 37), isPlayingAudio: app.3, audioHostName: audioHostName(of: app.0))
        }
    }

    func inputDevices() -> [InputDeviceInfo] {
        [
            InputDeviceInfo(uid: "mock.input.builtin", name: "MacBook Pro Microphone"),
            InputDeviceInfo(uid: "mock.input.usb", name: "USB Audio Interface"),
            InputDeviceInfo(uid: "mock.input.webcam", name: "Webcam Microphone"),
        ]
    }

    func captureAuthorization(for spec: SourceSpec) -> CaptureAuthorization {
        switch spec.permission {
        case .systemAudio: return configuration.systemAudioAuthorization
        case .microphone: return configuration.microphoneAuthorization
        }
    }

    func requestCaptureAuthorization(for spec: SourceSpec) async -> CaptureAuthorization {
        authorizationRequests += 1
        try? await Task.sleep(for: .seconds(0.4 * configuration.timeScale))
        let answer = configuration.promptAnswer
        switch spec.permission {
        case .systemAudio: configuration.systemAudioAuthorization = answer
        case .microphone: configuration.microphoneAuthorization = answer
        }
        return answer
    }

    func makeSource(_ spec: SourceSpec, muteOriginal: Bool, exclusions: ProcessSet) throws -> AudioSource {
        sourceExclusions.append(exclusions)
        let name: String
        switch spec {
        case .systemWide: name = "System-Wide Audio"
        case .application(let bundleID): name = runningApplications().first { $0.bundleID == bundleID }?.name ?? bundleID
        case .inputDevice(let uid): name = inputDevices().first { $0.uid == uid }?.name ?? uid
        }
        lastMuteOriginal = muteOriginal
        let source = SyntheticSource(displayName: name, failAfter: configuration.sourceFailsAfter, muteOriginal: muteOriginal)
        createdSources.append(source)
        return source
    }

    func setExclusions(_ exclusions: ProcessSet, on source: AudioSource) -> Bool {
        guard source is SyntheticSource else { return false }
        exclusionChanges.append(exclusions)
        return true
    }

    func audioHostName(of bundleID: String) -> String? {
        bundleID.hasPrefix("com.google.Chrome.app.") ? "Google Chrome" : nil
    }

    // MARK: Feedback guard

    func inspectProcesses(apps: Set<String>, helpers: Set<String>) async -> [ProcessFact] {
        inspections += 1
        return configuration.processes.filter { $0.isHelper ? helpers.contains($0.bundleID) : apps.contains($0.bundleID) }
    }

    func mediaHelpers(of bundleID: String) -> [String] {
        bundleID == RemoteDesktopApp.screenSharing.bundleID ? RemoteDesktopApp.screenSharing.mediaHelpers : []
    }

    func resolveAddresses(of speaker: SpeakerInfo) async -> Set<String> {
        configuration.hostAddresses[speaker.id] ?? []
    }

    func applySuppression(_ processes: ProcessSet) async -> SuppressionStatus {
        suppressions.append((HostClock.now(), processes))
        currentSuppression = processes
        return SuppressionStatus(mutedPIDs: processes.pids.sorted(), problem: processes.isEmpty ? nil : configuration.suppressionProblem)
    }

    func setMuteOriginal(_ mute: Bool, on source: AudioSource) -> Bool {
        guard let synthetic = source as? SyntheticSource else { return false }
        synthetic.setMuteOriginal(mute)
        muteSwitches.append(mute)
        return true
    }

    func observeStatus(of source: AudioSource, _ handler: @escaping @MainActor (SourceStatus) -> Void) -> Bool {
        guard let synthetic = source as? SyntheticSource else { return false }
        synthetic.statusHandler = handler
        return true
    }

    // MARK: Speakers

    nonisolated static let localSpeakers: [SpeakerInfo] = [
        SpeakerInfo(descriptor: SinkDescriptor(id: builtInID, name: "MacBook Pro Speakers", kind: .local, detail: "Built-in · Default output"),
                    icon: .laptop, isDefaultOutput: true, sortRank: 0),
        SpeakerInfo(descriptor: SinkDescriptor(id: displayID, name: "LG UltraFine Display", kind: .local, detail: "DisplayPort"),
                    icon: .display, sortRank: 1),
        SpeakerInfo(descriptor: SinkDescriptor(id: usbID, name: "USB Audio Interface", kind: .local, detail: "USB"),
                    icon: .usb, sortRank: 2),
        SpeakerInfo(descriptor: SinkDescriptor(id: bluetoothID, name: "AirPods Pro", kind: .local, detail: "Bluetooth"),
                    icon: .airpods, sortRank: 3),
        SpeakerInfo(descriptor: SinkDescriptor(id: virtualID, name: "Loopback Audio", kind: .local, detail: "Virtual"),
                    icon: .speaker, sortRank: 6, isVirtual: true),
    ]

    nonisolated static let networkSpeakers: [SpeakerInfo] = [
        SpeakerInfo(descriptor: SinkDescriptor(id: homePodID, name: "Living Room", kind: .airplay, detail: "AirPlay · Stereo receiver"),
                    icon: .speaker, networkClass: .otherAirPlay),
        SpeakerInfo(descriptor: SinkDescriptor(id: expressID, name: "Kitchen", kind: .airplay, detail: "AirPlay · AirPort Express"),
                    icon: .airportExpress, networkClass: .otherAirPlay),
        SpeakerInfo(descriptor: SinkDescriptor(id: slowID, name: "Bedroom TV", kind: .airplay, detail: "AirPlay · AV receiver"),
                    icon: .appleTV, networkClass: .otherAirPlay),
        SpeakerInfo(descriptor: SinkDescriptor(id: satelliteID, name: "Office", kind: .airplay, detail: "AirPlay · SyncCast Satellite"),
                    icon: .satellite, networkClass: .satellite),
        SpeakerInfo(descriptor: SinkDescriptor(id: failingID, name: "Garage", kind: .airplay, detail: "AirPlay · Stereo receiver"),
                    icon: .speaker, networkClass: .otherAirPlay),
        SpeakerInfo(descriptor: SinkDescriptor(id: passwordID, name: "Studio", kind: .airplay, detail: "AirPlay · Password"),
                    icon: .speaker, requiresPassword: true, networkClass: .otherAirPlay),
        SpeakerInfo(descriptor: SinkDescriptor(id: pairingTVID, name: "Den", kind: .airplay,
                                               detail: (["AirPlay 2", "Apple TV"] + (AirPlay2Status.isExperimental ? [AirPlay2Status.detailTag] : []))
                                                   .joined(separator: " · ")),
                    icon: .appleTV, usesAirPlay2: true, pairsWithCode: true, isTelevision: true,
                    experimentalNote: AirPlay2Status.experimentalNote, networkClass: .otherAirPlay),
        SpeakerInfo(descriptor: SinkDescriptor(id: unsupportedID, name: "Study iMac", kind: .airplay,
                                               detail: "AirPlay 2 · Mac · \(SpeakerText.ownerOnlyTag)"),
                    icon: .mac, sortRank: 10, unsupportedReason: SpeakerText.ownerOnly(isMac: true), usesAirPlay2: true, networkClass: .otherAirPlay),
        SpeakerInfo(descriptor: SinkDescriptor(id: longNameID, name: "Upstairs Hallway Ceiling Speakers (Zone 2 Amplifier)",
                                               kind: .airplay, detail: "AirPlay · Multi-zone AV receiver, second zone"),
                    icon: .speaker, networkClass: .otherAirPlay),
    ]

    /// What a real SyncCast Satellite asks for (AirPlayKit's timing profile, 0.5 s).
    nonisolated static let satelliteRequiredDelay = AirPlayTimingProfile.syncCastSatelliteDefault.requiredDelay

    func defaultBehavior(for id: String) -> MockSink.Behavior {
        switch id {
        case Self.builtInID, Self.displayID, Self.usbID:
            return .init(connectDelay: 0.15, requiredDelay: 0.03)
        case Self.bluetoothID:
            return .init(connectDelay: 0.6, requiredDelay: 0.25)
        case Self.slowID:
            return .init(connectDelay: 4.0, requiredDelay: 2.0)
        case Self.failingID:
            return .init(connectDelay: 1.2, requiredDelay: 2.0, failure: SinkError.busy)
        case Self.passwordID:
            return .init(connectDelay: 0.8, requiredDelay: 2.0, expectedPassword: Self.mockPassword)
        case Self.satelliteID:
            return .init(connectDelay: 0.8, requiredDelay: Self.satelliteRequiredDelay)
        case Self.pairingTVID:
            return .init(connectDelay: 0.8, requiredDelay: 2.0, pairsWithCode: true)
        case Self.homePodID:
            // Copes with Low; at Lowest its stream shows gaps (drives the latency hint).
            return .init(connectDelay: 0.8, requiredDelay: 2.0, gapsBelowBuffer: 0.4)
        default:
            return .init(connectDelay: 0.8, requiredDelay: 2.0)
        }
    }

    func startDiscovery() {
        guard !discovering else { return }
        discovering = true
        speakers = Self.localSpeakers.filter { !configuration.withheld.contains($0.id) }
        onSpeakersChanged?()
        let spread = configuration.discoverySpread * configuration.timeScale
        let network = Self.networkSpeakers.filter { !configuration.withheld.contains($0.id) }
        if spread <= 0 {
            speakers += network
            onSpeakersChanged?()
            return
        }
        for (index, info) in network.enumerated() {
            let delay = spread * Double(index + 1) / Double(network.count)
            discoveryTasks.append(Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, self.discovering, !Task.isCancelled else { return }
                self.speakers.append(info)
                self.onSpeakersChanged?()
            })
        }
    }

    func stopDiscovery() {
        discovering = false
        discoveryTasks.forEach { $0.cancel() }
        discoveryTasks.removeAll()
    }

    /// Self-test hooks: a speaker leaves / rejoins the network.
    func simulateDisappear(_ id: String) {
        speakers.removeAll { $0.id == id }
        onSpeakersChanged?()
    }

    /// Self-test: the playing sink of `id` fails with `error` (e.g. a terminal password failure).
    func simulateSinkFailure(_ id: String, _ error: SinkError) {
        for sink in createdSinks where sink.descriptor.id == id && sink.state == .playing {
            sink.simulateFailure(error)
        }
    }

    /// Self-test: a device is unplugged (or a receiver crashes) while its sink plays.
    func simulateUnplug(_ id: String) {
        for sink in createdSinks where sink.descriptor.id == id && sink.state == .playing {
            sink.simulateFailure(.unreachable("Device disconnected"))
        }
        simulateDisappear(id)
    }

    func simulateAppear(_ info: SpeakerInfo) {
        guard !speakers.contains(where: { $0.id == info.id }) else { return }
        speakers.append(info)
        onSpeakersChanged?()
    }

    func makeSink(for speaker: SpeakerInfo, options: SinkOptions) throws -> AudioSink {
        guard speakers.contains(where: { $0.id == speaker.id }) else {
            throw SinkError.unreachable("\(speaker.descriptor.name) is not connected.")
        }
        if let reason = speaker.unsupportedReason { throw SinkError.unsupported(reason) }
        var behavior = configuration.behaviorOverrides[speaker.id] ?? defaultBehavior(for: speaker.id)
        behavior.connectDelay *= configuration.timeScale
        if let remaining = flakyAttempts[speaker.id], remaining > 0 {
            flakyAttempts[speaker.id] = remaining - 1
            behavior.failure = SinkError.unreachable("No route to the speaker")
        }
        let sink = MockSink(descriptor: speaker.descriptor, behavior: behavior, options: options, pairing: pairing)
        createdSinks.append(sink)
        return sink
    }

    // MARK: Pairing

    func isAwaitingPairingCode(_ speaker: SpeakerInfo) -> Bool { pairing.pendingCode(speaker.id) != nil }
    func cancelPairing(_ speaker: SpeakerInfo) { pairing.cancel(speaker.id) }
    func hasStoredPairing(_ speaker: SpeakerInfo) -> Bool { pairing.isPaired(speaker.id) }
    func forgetPairing(_ speaker: SpeakerInfo) { pairing.forget(speaker.id) }

    func pairingCodeHint(for speaker: SpeakerInfo) -> String? {
        pairing.pendingCode(speaker.id).map { "Demo: the simulated TV shows \($0)." }
    }

    /// Self-test: the code on the speaker's screen times out before the user types it.
    func expirePairingCode(_ id: String) { pairing.cancel(id) }

    func isProtocolError(_ error: Error) -> Bool { error is MockProtocolError }
}

/// A speaker's reply the sender did not expect (stands in for AirPlayKit's protocol errors).
struct MockProtocolError: LocalizedError {
    var errorDescription: String? { "SETUP was refused (RTSP 400 Bad Request)" }
}
