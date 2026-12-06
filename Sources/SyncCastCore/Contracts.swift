import Foundation
import os

// =====================================================================================
// The contracts every module implements or consumes. Change these only via the architect.
// =====================================================================================

/// Master audio format used on every `AudioTimeline` in the sender app and delivered by every
/// `AudioSource`: 44.1 kHz, stereo, interleaved Float32 in [-1, 1].
public enum MasterFormat {
    public static let sampleRate: Double = 44_100
    public static let channels = 2
}

// MARK: - Sources

/// Called on a real-time audio thread with master-format audio.
/// - `buffer`: interleaved stereo Float32, `frameCount * 2` samples. Mutable: the engine applies
///   effects in place. Only valid for the duration of the call.
/// - `hostTime`: host seconds (see `HostClock`) at which the FIRST frame of the buffer was
///   captured, i.e. when it would have been heard had it not been intercepted.
/// Successive calls must be contiguous in time; after a gap the source simply resumes with the
/// new host time (the timeline detects the discontinuity).
/// Calls are strictly serialized but need not always come from the same thread (a source may
/// deliver from its IO thread and, while IO is stalled, from a timer that synthesizes silence).
public typealias AudioDeliveryHandler = (_ buffer: UnsafeMutablePointer<Float>, _ frameCount: Int, _ hostTime: Double) -> Void

public protocol AudioSource: AnyObject {
    /// Human-readable name ("System-Wide Audio", "Google Chrome", …).
    var displayName: String { get }
    /// Starts capture; `deliver` is invoked on a real-time thread until `stop()`.
    func start(deliver: @escaping AudioDeliveryHandler) throws
    func stop()
    /// Called (on an arbitrary thread) if the source dies or must be restarted by the owner.
    var onFailure: ((Error) -> Void)? { get set }
}

// MARK: - Sinks

public enum SinkKind: String, Sendable, Codable {
    case local        // a Core Audio output device on this Mac (built-in, USB, HDMI, Bluetooth, …)
    case airplay      // an AirPlay / RAOP receiver on the network (incl. SyncCast Satellite)
    case chromecast
}

public struct SinkDescriptor: Hashable, Sendable, Identifiable, Codable {
    /// Stable identifier (Core Audio device UID, AirPlay device id, …). Used for persistence.
    public var id: String
    public var name: String
    public var kind: SinkKind
    /// Free-form secondary text for the UI ("Bluetooth", "AirPlay 2 · HomePod mini", …).
    public var detail: String

    public init(id: String, name: String, kind: SinkKind, detail: String = "") {
        self.id = id; self.name = name; self.kind = kind; self.detail = detail
    }
}

public enum SinkState: Equatable, Sendable {
    case idle
    case connecting
    case playing
    case failed(String)
}

/// Errors a sink throws from `start(context:)` when the cause matters to the caller (the UI
/// asks for a password again, retries, or gives up accordingly). Anything else may be thrown
/// as an ordinary `Error`; its `localizedDescription` is shown on the speaker's row.
public enum SinkError: Error, Equatable, Sendable, LocalizedError {
    /// The speaker is password protected and no password was supplied.
    case authenticationRequired
    /// The supplied password was rejected.
    case authenticationFailed
    /// The speaker is in use by another sender and refused us.
    case busy
    /// The device or host cannot be reached / has gone away (worth retrying later).
    case unreachable(String)
    /// The speaker needs a protocol or feature this build does not implement (do not retry).
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .authenticationRequired: return "This speaker requires a password."
        case .authenticationFailed: return "The password was not accepted."
        case .busy: return "The speaker is busy — another device is already streaming to it."
        case .unreachable(let why): return why.isEmpty ? "The speaker cannot be reached." : why
        case .unsupported(let why): return why.isEmpty ? "This speaker is not supported yet." : why
        }
    }
}

/// Shared playback state handed to every sink. Thread-safe; getters are real-time safe.
public final class PlaybackContext: @unchecked Sendable {
    public let timeline: AudioTimeline

    private let lock = OSAllocatedUnfairLock(initialState: 0.0)

    public init(timeline: AudioTimeline, presentationDelay: Double = 0) {
        self.timeline = timeline
        lock.withLock { $0 = presentationDelay }
    }

    /// Seconds between a frame's mapped host time on the timeline and the moment it must be
    /// audible. Sender app: the global latency every speaker is aligned to (≈2 s when a network
    /// speaker is active, much lower when only local devices play). Satellite receiver: 0.
    /// May change while playing; sinks must follow (re-lock) without being restarted.
    public var presentationDelay: Double {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
}

/// One speaker. A sink pulls audio from `context.timeline` and makes frame `f` audible at
///
///     context.timeline.mapping.hostTime(atFrame: f) + context.presentationDelay + syncOffset
///
/// compensating for its own device/network latency and for clock drift against the timeline.
///
/// Threading: `start`/`stop` are called from one context at a time, but not necessarily the
/// main thread (the sender app calls from the main actor; the receiver calls from its own
/// session task). `state`, `volume`, `syncOffset`, `requiredDelay` and `statistics` are read —
/// and `volume`/`syncOffset` written — from any thread at any time, including while the sink is
/// playing on its own threads; implementations must make all of that safe and must never
/// assume the main thread.
public protocol AudioSink: AnyObject {
    var descriptor: SinkDescriptor { get }

    var state: SinkState { get }
    /// Invoked on an arbitrary thread whenever `state` changes.
    var onStateChange: ((SinkState) -> Void)? { get set }

    /// UI volume, 0…1 (perceptual slider position; the sink maps it to gain / device volume).
    var volume: Float { get set }
    /// User trim in seconds; positive = this speaker plays later. Adjustable while playing.
    var syncOffset: Double { get set }

    /// The smallest `presentationDelay` this sink can honour (buffering + latency it cannot
    /// avoid), assuming audio is already in the timeline at its mapped host time — the engine
    /// adds the capture path's own latency on top. If it changes while playing, the owner calls
    /// `SyncEngine.refreshPresentationDelay()`.
    var requiredDelay: Double { get }

    /// One-line diagnostics for the "Advanced Speaker Options" panel (packets sent, drift, …).
    var statistics: String { get }

    /// Begins playing from the timeline. Returns once the sink is connected/running or throws.
    func start(context: PlaybackContext) async throws
    /// Stops playback and releases the device/connection. Safe to call in any state, including
    /// while `start` is still connecting (which must then end promptly, by throwing or returning).
    func stop() async
}

// MARK: - Effects

/// In-place processor applied to captured audio before it enters the timeline (EQ, balance,
/// master volume). Runs on the real-time capture thread: no locks held for long, no allocation.
public protocol AudioEffect: AnyObject {
    func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int)
    /// Constant delay, in frames, between the input and the output of `process` (e.g. a
    /// limiter's look-ahead). The engine shifts capture timestamps by it so the delay does not
    /// turn into a timing error. Must not change while a source is running.
    var latencyFrames: Int { get }
}

public extension AudioEffect {
    var latencyFrames: Int { 0 }
}
