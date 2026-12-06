import Foundation
import Observation
import SyncCastCore

/// One row in the speaker list: a backend speaker plus the user's settings and live state.
@MainActor
@Observable
final class SpeakerModel: Identifiable {
    enum Phase: Equatable {
        case off
        /// First connection attempt after the user (or launch restore) switched it on.
        case connecting
        case playing
        /// Wanted but not playing: dropped out or failed for a transient reason. Retried with
        /// backoff, and at once when the device / service reappears. The reason is shown as help.
        case reconnecting(String)
        /// Wanted since an earlier session but not seen yet in this one (a placeholder row built
        /// from the remembered name / kind). Connects as soon as the device or service appears.
        case waiting
        /// Not transmitting and not retried (unsupported, …); the reason is shown on the row.
        /// Toggling tries again.
        case failed(String)
        /// Needs a password the app does not have (or the stored one was rejected). Nothing is
        /// attempted and no sheet appears by itself: a click on the speaker's toggle asks for it.
        case passwordNeeded(String)
        /// Needs a one-time pairing (AirPlay 2: a code the speaker shows on its screen) that only
        /// the user can complete, or the code typed was rejected. Nothing is attempted by itself
        /// and no code appears on the speaker: a click on the toggle makes it show one.
        case pairingNeeded(String)
    }

    let id: String
    var info: SpeakerInfo
    /// Currently offered by the backend (false while a wanted speaker vanished from discovery).
    var isAvailable = true
    var phase: Phase = .off
    /// 0…1 slider position.
    var volume: Float
    /// Seconds, positive = later.
    var syncOffset: Double
    var hidden: Bool
    /// The user wants this speaker on (persisted; restored at launch). A failure does not clear it.
    var wantsTransmit: Bool
    /// Reached `.playing` since the user last switched it on in this session. Only such speakers
    /// hold the original output muted while they reconnect.
    var hasPlayed = false
    var statistics = ""

    @ObservationIgnored var handle: ManagedSink?
    /// Teardown of the previous sink; a new sink for this speaker waits for it.
    @ObservationIgnored var retiredStop: Task<Void, Never>?
    /// Bumped by every on/off decision so late callbacks from older attempts are ignored.
    @ObservationIgnored var generation = 0
    /// The current attempt's `start` has returned successfully.
    @ObservationIgnored var connected = false
    /// The speaker turned out to need a password although it did not advertise one, or the
    /// stored one was rejected: the next user-initiated attempt asks.
    @ObservationIgnored var needsPassword = false
    /// Consecutive failed attempts since it last played (drives the backoff).
    @ObservationIgnored var retryAttempt = 0
    @ObservationIgnored var retryTask: Task<Void, Never>?
    /// The current attempt may show the password prompt (user action or launch restore).
    @ObservationIgnored var attemptMayPrompt = false
    /// The password used by the current attempt.
    @ObservationIgnored var attemptPassword: String?
    /// The current attempt submits a pairing code the user typed (never stored).
    @ObservationIgnored var attemptUsedCode = false
    /// Code-prompt rounds since the user's click (a code that expired before it was typed shows
    /// a new one; bounded so nothing can loop).
    @ObservationIgnored var pairingRounds = 0
    /// Code prompts shown since the user's click.
    @ObservationIgnored var codePromptsThisClick = 0
    /// A long-term AirPlay 2 pairing is stored (offers "Forget Pairing").
    var hasStoredPairing = false
    /// Network speakers: buffer (seconds) chosen for this speaker; nil = the latency preset.
    var networkBufferOverride: Double?
    /// Quiet note on the row while the stream shows gaps at its buffer and a higher one exists.
    var latencyHint: String?
    /// Stream counters of the last `RetryPolicy.healthWindow` seconds (latency hint).
    @ObservationIgnored var healthSamples: [(time: Double, health: StreamHealth)] = []
    @ObservationIgnored var lastStruggleAt: Double?
    @ObservationIgnored var lastGapsAt: Double?
    /// When the current playing stretch began.
    @ObservationIgnored var playingSince: Double = 0

    init(info: SpeakerInfo, prefs: SpeakerPrefs) {
        id = info.id
        self.info = info
        volume = prefs.volume
        syncOffset = prefs.syncOffset
        hidden = prefs.hidden
        wantsTransmit = prefs.transmitting
        networkBufferOverride = prefs.networkBuffer
    }

    static let waitingText = "Not available — will connect when it appears"
    static let pairingNeededText = "Pairing needed"
    static let codeRejectedText = "That code was not accepted"
    static let pairingUnfinishedText = "Pairing did not finish"

    var name: String { info.descriptor.name }
    var detail: String { info.descriptor.detail }
    var isLocal: Bool { info.isLocal }
    var isActivatable: Bool { info.isActivatable }

    /// Connecting, playing, reconnecting or waiting: the toggle shows "on" and a click switches
    /// it off (for a placeholder: gives up on it).
    var isOn: Bool {
        switch phase {
        case .connecting, .playing, .reconnecting, .waiting: return true
        case .off, .failed, .passwordNeeded, .pairingNeeded: return false
        }
    }

    var isWaiting: Bool { phase == .waiting }

    /// Keeps the original output muted: it has played this session and is only temporarily away.
    var holdsMute: Bool {
        guard hasPlayed, wantsTransmit else { return false }
        switch phase {
        case .playing, .reconnecting, .connecting: return true
        case .off, .failed, .waiting, .passwordNeeded, .pairingNeeded: return false
        }
    }

    var isReconnecting: Bool {
        if case .reconnecting = phase { return true }
        return false
    }

    /// Why it is stopped, for `.failed`, `.passwordNeeded` and `.pairingNeeded` (all wait for the user).
    var failureReason: String? {
        switch phase {
        case .failed(let reason), .passwordNeeded(let reason), .pairingNeeded(let reason): return reason
        default: return nil
        }
    }

    var isPasswordNeeded: Bool {
        if case .passwordNeeded = phase { return true }
        return false
    }

    var isPairingNeeded: Bool {
        if case .pairingNeeded = phase { return true }
        return false
    }

    var reconnectReason: String? {
        if case .reconnecting(let reason) = phase { return reason }
        return nil
    }

    var phaseDescription: String {
        switch phase {
        case .off: return "Off"
        case .connecting: return "Connecting…"
        case .playing: return "Playing"
        case .reconnecting(let reason): return "Reconnecting… (\(reason))"
        case .waiting: return SpeakerModel.waitingText
        case .failed(let reason): return "Failed — \(reason)"
        case .passwordNeeded(let reason): return "Password needed — \(reason)"
        case .pairingNeeded(let reason): return reason == Self.pairingNeededText ? reason : "Pairing needed — \(reason)"
        }
    }
}
