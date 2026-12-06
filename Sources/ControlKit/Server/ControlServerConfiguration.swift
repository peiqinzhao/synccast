import Foundation

/// Persistence hook for the server's credentials: an opaque, versioned blob (server identity and
/// the SHA-256 hashes of paired remotes' tokens — never the tokens themselves). ControlKit never
/// touches storage itself; the host decides where the blob lives (UserDefaults, Keychain, file).
///
/// `load` is called once from `ControlServer.init`; `save` on the server's queue whenever the set
/// of paired remotes changes (pairing, revocation, an occasional last-seen update).
public struct ControlCredentialStorage: @unchecked Sendable {
    public var load: () -> Data?
    public var save: (Data) -> Void

    public init(load: @escaping () -> Data?, save: @escaping (Data) -> Void) {
        self.load = load
        self.save = save
    }

    /// Keeps credentials in memory only: every launch has a new sender identity and no paired remotes.
    public static func inMemory() -> ControlCredentialStorage {
        let box = LockedBox<Data?>(nil)
        return ControlCredentialStorage(load: { box.value }, save: { box.value = $0 })
    }

    /// Stores the blob under `key` in `defaults`.
    public static func userDefaults(_ defaults: UserDefaults = .standard, key: String = "SyncCastRemoteControlCredentials") -> ControlCredentialStorage {
        ControlCredentialStorage(load: { defaults.data(forKey: key) }, save: { defaults.set($0, forKey: key) })
    }
}

/// Network-hardening limits. The defaults are what the app should use; the probe shortens timeouts.
public struct ControlServerLimits: Sendable {
    /// Open TCP connections (all kinds). When full, the oldest connection that has not presented a
    /// valid credential is evicted to make room; if every slot is authenticated the newcomer is refused.
    public var maxConnections = 64
    /// Concurrent `/api/events` streams.
    public var maxEventStreams = 32
    public var maxHeaderBytes = 8 * 1024
    public var maxBodyBytes = 16 * 1024
    /// A request (headers and body) must arrive completely within this many seconds of its first byte.
    public var requestTimeout: Double = 10
    /// A keep-alive connection with no request in progress is closed after this many seconds
    /// (also applies to a fresh connection that sends nothing).
    public var idleTimeout: Double = 30
    /// Requests served on one connection before the server closes it.
    public var maxRequestsPerConnection = 1_000
    /// Hard cap on bytes queued for one connection; exceeding it drops the connection.
    public var maxPendingSendBytes = 1024 * 1024
    /// An event stream with more than this queued is "behind": state pushes to it are skipped
    /// (it gets the latest state once it drains) and level samples are dropped.
    public var streamBacklogBytes = 64 * 1024
    /// An event stream that stays behind without any send progress for this long is dropped.
    public var stalledStreamTimeout: Double = 30
    /// Seconds between SSE keep-alive comments (lets clients detect a dead link).
    public var heartbeatInterval: Double = 15
    /// Minimum seconds between two state pushes (trailing edge always delivered).
    public var minPushInterval: Double = 0.05
    /// Minimum seconds between two batches of commands handed to the delegate (latest value per
    /// control wins inside a batch).
    public var minCommandInterval: Double = 1.0 / 30
    /// Level samples per second on the optional level stream.
    public var levelRate: Double = 10

    /// Wrong pairing attempts tolerated before lockouts start.
    public var pairingFreeAttempts = 5
    /// First lockout (seconds); doubles with each further failure, up to `pairingMaxLockout`.
    public var pairingBaseLockout: Double = 15
    public var pairingMaxLockout: Double = 15 * 60
    /// The pairing code is replaced after this many wrong guesses against it.
    public var pairingMaxFailuresPerCode = 10
    /// Paired remotes kept; pairing beyond this forgets the least recently used one.
    public var maxPairedRemotes = 64

    public init() {}
}

public struct ControlServerConfiguration: Sendable {
    /// Name advertised over Bonjour and shown in remotes ("Alex's MacBook Pro").
    public var name: String
    /// TCP port. 0 picks a free port. Hosts should persist `ControlServer.port` after the first
    /// start and pass it back, so web-remote bookmarks keep working across launches. The port is
    /// exclusive: if anything else listens on it (another program, another SyncCast), `start`
    /// fails with `ControlServerError.portInUse` (or falls back, see `allowPortFallback`).
    public var port: UInt16
    /// If `port` is taken, fall back to an automatic port instead of failing.
    public var allowPortFallback: Bool
    /// Advertise `_synccast._tcp` over Bonjour.
    public var advertise: Bool
    public var storage: ControlCredentialStorage
    /// Extra host names (besides IP literals, `*.local` and `localhost`) accepted in the `Host`
    /// header. Anything else is refused, which defeats DNS-rebinding attacks.
    public var additionalAllowedHosts: [String]
    public var limits: ControlServerLimits
    /// The host will feed `publishLevels` while `hasLevelSubscribers`: the `levels` capability is
    /// advertised from the first state on (remotes show a meter only when it is).
    public var publishesLevels: Bool

    public init(name: String, port: UInt16 = 0, allowPortFallback: Bool = true, advertise: Bool = true,
                storage: ControlCredentialStorage, additionalAllowedHosts: [String] = [],
                limits: ControlServerLimits = ControlServerLimits(), publishesLevels: Bool = false) {
        self.name = name; self.port = port; self.allowPortFallback = allowPortFallback
        self.advertise = advertise; self.storage = storage
        self.additionalAllowedHosts = additionalAllowedHosts; self.limits = limits
        self.publishesLevels = publishesLevels
    }
}

/// Tiny lock-protected box (internal utility).
final class LockedBox<T>: @unchecked Sendable {
    private var _value: T
    private let lock = NSLock()
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
    func mutate<R>(_ body: (inout T) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&_value)
    }
}
