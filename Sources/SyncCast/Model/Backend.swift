import AppKit
import SyncCastCore

// =====================================================================================
// The seam between the app and the audio kits. `AppModel` talks to the audio side only through
// SyncCastCore's protocols (AudioSource / AudioSink / AudioEffect) plus this `Backend`, which
// supplies catalogs, permissions and factories.
//
//   LiveBackend  — Live/LiveBackend.swift (thin adapter over CaptureKit, LocalOutputKit,
//                  AirPlayKit, EffectsKit; the default)
//   MockBackend  — Mock/MockBackend.swift (fake apps/devices/speakers, synthetic audio; `--mock`,
//                  `--selftest`, mock snapshots)
// =====================================================================================

/// What to capture. Mirrors CaptureKit's `CaptureSource` spec.
enum SourceSpec: Hashable, Codable, Sendable {
    case systemWide
    case application(bundleID: String)
    case inputDevice(uid: String)

    /// System-wide and per-app capture use the system-audio (process tap) permission; input
    /// devices use the microphone permission.
    var permission: CapturePermissionKind {
        switch self {
        case .systemWide, .application: return .systemAudio
        case .inputDevice: return .microphone
        }
    }
}

enum CapturePermissionKind: Sendable {
    case systemAudio
    case microphone
}

enum CaptureAuthorization: Equatable, Sendable {
    case authorized
    case denied
    case undetermined
}

/// A running application that can be captured (CaptureKit `CapturableApp`).
struct CapturableAppInfo: Hashable, Identifiable, Sendable {
    var bundleID: String
    var name: String
    var bundleURL: URL?
    var pid: pid_t
    var isPlayingAudio: Bool
    /// Name of the app that really renders this app's audio, shared with everything else it plays
    /// (the browser behind a Chromium web-app shim); nil when the app plays its own audio.
    var audioHostName: String? = nil
    var id: String { bundleID }
}

/// Processes named by app (every process attributed to it) and/or pid (CaptureKit `ProcessSelection`).
struct ProcessSet: Hashable, Sendable {
    var bundleIDs: Set<String> = []
    var pids: Set<Int32> = []

    var isEmpty: Bool { bundleIDs.isEmpty && pids.isEmpty }
    func union(_ other: ProcessSet) -> ProcessSet {
        ProcessSet(bundleIDs: bundleIDs.union(other.bundleIDs), pids: pids.union(other.pids))
    }
}

/// A process the feedback guard looks at (CaptureKit `InspectedProcess`). Addresses are
/// normalised strings ("192.0.2.15", "fe80::1"): equal hosts give equal strings.
struct ProcessFact: Hashable, Sendable {
    var pid: Int32
    /// The app or media-helper bundle id it was found for.
    var bundleID: String
    var isHelper: Bool
    var isAudioClient: Bool
    var addresses: Set<String>
}

/// Outcome of muting processes on this Mac (CaptureKit `AudioSuppressor.Status`).
struct SuppressionStatus: Equatable, Sendable {
    var mutedPIDs: [Int32] = []
    var problem: String?
}

/// An audio input device (CaptureKit `CaptureInputDevice`).
struct InputDeviceInfo: Hashable, Identifiable, Sendable {
    var uid: String
    var name: String
    var id: String { uid }
}

/// Picture used for a speaker row. The backend picks it from what it knows (Core Audio transport
/// type, AirPlay model string, …).
enum SpeakerIcon: String, Codable, Sendable {
    case laptop, desktop, display, usb, bluetooth, headphones, airpods, speaker
    case airplay, homepod, homepodMini, appleTV, airportExpress, mac, satellite
}

/// A speaker the backend can make a sink for.
struct SpeakerInfo: Hashable, Identifiable, Sendable {
    /// `descriptor.id` is the persistence key (Core Audio device UID, AirPlay device id, …).
    var descriptor: SinkDescriptor
    var icon: SpeakerIcon
    /// AirPlay receivers with a password: the app asks the user before `makeSink`.
    var requiresPassword: Bool = false
    /// The current macOS default output device (local speakers only).
    var isDefaultOutput: Bool = false
    /// Ordering within its group (local: default output < built-in < display < USB < Bluetooth < other).
    var sortRank: Int = 0
    /// Software output (loopback drivers, aggregate devices): listed only when the user turns on
    /// "Show virtual audio devices".
    var isVirtual: Bool = false
    /// A network receiver running on this Mac.
    var isThisMac: Bool = false
    /// Set when this build cannot play to the speaker (e.g. an AirPlay 2 receiver that admits
    /// only its owner's devices): the row is shown with this text and cannot be switched on.
    var unsupportedReason: String?
    /// Played through the AirPlay 2 sender path (pairing; not yet proven on Apple hardware).
    var usesAirPlay2 = false
    /// Pairs once with a code shown on its own screen (AirPlay 2 one-time pairing).
    var pairsWithCode = false
    /// Shows its pairing code on a television (Apple TV): the code prompt says "on your TV".
    var isTelevision = false
    /// Set while the path this speaker uses is experimental (`AirPlay2Status`); shown in the
    /// row's tooltip and in the pairing-code prompt.
    var experimentalNote: String?
    /// Network speakers: which column of the latency preset table applies (nil: local device,
    /// whose requirement is its own output latency).
    var networkClass: NetworkSpeakerClass?
    /// The smallest buffer this speaker is known to cope with (seconds), if the kit knows one;
    /// presets and per-speaker settings are clamped to it.
    var minimumNetworkBuffer: Double?

    var id: String { descriptor.id }
    var isLocal: Bool { descriptor.kind == .local }
    var isActivatable: Bool { unsupportedReason == nil }
}

/// The one switch for AirPlay 2 label honesty. While no Apple receiver has been proven to play in
/// sync, AirPlay 2 speakers say "experimental" in their detail line, tooltip and code prompt.
/// Set `isExperimental` to false once a real device has been verified.
enum AirPlay2Status {
    static let isExperimental = true
    static let detailTag = "experimental"
    static let note = "AirPlay 2 support is experimental: in sync with other speakers this one may need the Sync slider (Advanced Speaker Options)."
    static var experimentalNote: String? { isExperimental ? note : nil }
}

/// User-facing texts shared by the live and the demo backend.
enum SpeakerText {
    static let unsupportedAirPlay2 = "AirPlay 2 — not supported yet"
    static let unsupportedAirPlay = "This AirPlay speaker is not supported yet"
    static let ownerOnlyTag = "owner’s devices only"

    /// An AirPlay 2 receiver that admits only devices signed in to its owner's Apple Account.
    static func ownerOnly(isMac: Bool) -> String {
        isMac
            ? "Only accepts AirPlay from its owner’s devices — on that Mac set “Allow AirPlay for” to “Anyone on the Same Network”."
            : "Only accepts AirPlay from its owner’s devices — in its AirPlay settings, allow anyone on the same network."
    }
}

/// What a speaker asked for when `start` threw `SinkError.authenticationRequired`.
enum SpeakerCredential: Equatable, Sendable {
    case password
    /// A one-time code the speaker shows on its own screen (AirPlay 2 pairing).
    case pairingCode
}

/// Adopted by sinks that can say which credential their last `authenticationRequired` meant.
protocol CredentialRequesting: AnyObject {
    var credentialRequest: SpeakerCredential? { get }
}

/// Adopted by network sinks whose buffer (their `requiredDelay`) the app chooses. Settable while
/// playing; the owner then calls `SyncEngine.refreshPresentationDelay()`.
protocol NetworkBufferAdjustable: AnyObject {
    /// Seconds; nil = the sink's own default.
    var networkBuffer: Double? { get set }
}

/// Cumulative counters of a network stream since the sink connected (nil while not streaming).
struct StreamHealth: Equatable, Sendable {
    var packetsSent = 0
    /// Packets the receiver asked for again (lost on the way) and got.
    var packetsResent = 0
    /// Packets the receiver asked for that were no longer available: audio it never got.
    var unrecovered = 0
    /// Packets sent before their audio had been captured (part silence): the buffer is too short
    /// for the capture path.
    var lateFilled = 0
    /// FLUSH + re-anchor cycles (delay changes, discontinuities): the counters around one are
    /// not a sign of trouble.
    var reanchors = 0
    /// The receiver re-requests packets regardless of loss (some third-party receivers do), so
    /// resend counts say nothing about the network.
    var resendsAreNoise = false
}

protocol StreamHealthReporting: AnyObject {
    var streamHealth: StreamHealth? { get }
}

/// What `makeSink` gets besides the speaker.
struct SinkOptions: Sendable {
    /// Network speakers: the buffer to start with (`NetworkBufferAdjustable.networkBuffer`).
    var networkBuffer: Double?
    /// Only for `requiresPassword` speakers (or ones that turned out to need one).
    var password: String?
    /// The code the speaker shows right now, typed by the user for this attempt. Never stored.
    var pairingCode: String?
    /// The attempt was started by a click on this Mac, so the speaker may be asked to display a
    /// pairing code. False for launch restore, auto-reconnect and remote-control commands: an
    /// unattended attempt must never make a code appear on someone's television.
    var mayShowPairingCode = false
}

/// Condition of a running capture source, as reported by the backend.
enum SourceStatus: Equatable, Sendable {
    case running
    /// Delivering silence until something external happens (app launched, device plugged in).
    case waiting(String)
    /// Rebuilding after a device / format / mute change; delivering silence meanwhile.
    case recovering(String)
    case failed(String)
}

/// Adopted by sinks that can say why they failed while playing — the typed cause behind
/// `SinkState.failed(String)`, e.g. `SinkError.busy` — so the app can decide whether to retry.
protocol SinkFailureCause: AnyObject {
    var failureCause: Error? { get }
}

struct EQPresetInfo: Hashable, Sendable {
    var name: String
    /// dB per band, same count/order as `EffectsControl.bandFrequencies`.
    var gains: [Float]
}

/// Effect parameters plus the processor the engine runs (EffectsKit `EffectsChain`).
/// Setters are called on the main actor and must be safe while `audioEffect` runs on the
/// real-time capture thread.
protocol EffectsControl: AnyObject {
    /// Installed once as `SyncEngine.effects` before any source is set.
    var audioEffect: AudioEffect { get }
    /// 0…1 slider position (the chain maps it to gain).
    var masterVolume: Float { get set }
    /// −1 (full left) … 0 (centre) … +1 (full right).
    var balance: Float { get set }
    var eqEnabled: Bool { get set }
    /// Gain in dB per band (±12), `bandFrequencies.count` values.
    var eqGains: [Float] { get set }
    /// Band centre frequencies in Hz (32 … 16 000).
    var bandFrequencies: [Double] { get }
    var presets: [EQPresetInfo] { get }
}

/// Supplies everything the app needs from the audio kits. All members are main-actor; the live
/// implementation hops catalog change notifications to the main actor before calling
/// `onSpeakersChanged`.
@MainActor
protocol Backend: AnyObject {
    /// Short name for logs and diagnostics ("Mock", "Live").
    var name: String { get }

    // MARK: Sources
    func runningApplications() -> [CapturableAppInfo]
    func inputDevices() -> [InputDeviceInfo]
    func captureAuthorization(for spec: SourceSpec) -> CaptureAuthorization
    /// May show the system permission prompt. Returns the resulting status.
    func requestCaptureAuthorization(for spec: SourceSpec) async -> CaptureAuthorization
    /// Creates (does not start) a source. `muteOriginal`: silence the captured audio on the
    /// Mac's normal output so it is only heard, in sync, through SyncCast speakers. `exclusions`:
    /// processes kept out of the capture from the first buffer on (and across rebuilds).
    func makeSource(_ spec: SourceSpec, muteOriginal: Bool, exclusions: ProcessSet) throws -> AudioSource
    /// Replaces the exclusions of a running source from `makeSource`. False if it cannot.
    func setExclusions(_ exclusions: ProcessSet, on source: AudioSource) -> Bool
    /// Name of the app that renders `bundleID`'s audio when that is another app (a browser
    /// behind a web-app shim); nil when the app plays its own audio.
    func audioHostName(of bundleID: String) -> String?
    /// Switches "mute original" on a running source from `makeSource` without interrupting
    /// delivery. Returns false if this source cannot switch live (the caller restarts capture).
    func setMuteOriginal(_ mute: Bool, on source: AudioSource) -> Bool
    /// Delivers the source's condition changes on the main actor. Returns false if the source
    /// does not report any (it then counts as running once started).
    func observeStatus(of source: AudioSource, _ handler: @escaping @MainActor (SourceStatus) -> Void) -> Bool

    // MARK: Speakers
    /// Starts local device monitoring and network browsing. Idempotent.
    func startDiscovery()
    func stopDiscovery()
    /// Everything currently available, local and network.
    var speakers: [SpeakerInfo] { get }
    /// Called on the main actor whenever `speakers` changes.
    var onSpeakersChanged: (() -> Void)? { get set }
    /// Creates (does not start) a sink.
    func makeSink(for speaker: SpeakerInfo, options: SinkOptions) throws -> AudioSink

    // MARK: Pairing (AirPlay 2)
    /// The speaker is showing a pairing code right now and a connection waits for it.
    func isAwaitingPairingCode(_ speaker: SpeakerInfo) -> Bool
    /// Closes the connection waiting for a code: the speaker stops showing it.
    func cancelPairing(_ speaker: SpeakerInfo)
    /// A long-term pairing with the speaker is stored (it plays without a code).
    func hasStoredPairing(_ speaker: SpeakerInfo) -> Bool
    /// Forgets the stored pairing: the next user-started attempt shows a code again.
    func forgetPairing(_ speaker: SpeakerInfo)
    /// Demo backends: the code their simulated screen shows (real speakers: nil).
    func pairingCodeHint(for speaker: SpeakerInfo) -> String?
    /// The speaker answered with something the sender did not expect (a refused request, a
    /// malformed reply): retrying will not help.
    func isProtocolError(_ error: Error) -> Bool

    // MARK: Feedback guard
    /// The processes of `apps` and the audio processes of their media `helpers`, with their
    /// network peers. Runs off the main actor.
    func inspectProcesses(apps: Set<String>, helpers: Set<String>) async -> [ProcessFact]
    /// Shared services known to play `bundleID`'s audio (Screen Sharing → avconferenced).
    func mediaHelpers(of bundleID: String) -> [String]
    /// Every address of the speaker's host on every interface, normalised (empty if unknown).
    /// May take a moment.
    func resolveAddresses(of speaker: SpeakerInfo) async -> Set<String>
    /// Keeps exactly `processes` silent on this Mac's outputs from now on (empty: none).
    /// Returns once that is in place.
    func applySuppression(_ processes: ProcessSet) async -> SuppressionStatus

    // MARK: Effects
    var effects: EffectsControl { get }
}

enum BackendFactory {
    /// The live backend (CaptureKit, LocalOutputKit, AirPlayKit, EffectsKit) unless `mock`
    /// (`--mock`: simulated devices and audio, shown with a DEMO badge).
    @MainActor
    static func make(mock: Bool) -> Backend {
        mock ? MockBackend(configuration: .interactive) : LiveBackend()
    }
}
