import Foundation
import SyncCastCore

// =====================================================================================
// The shared remote-control model. Sent as JSON over the wire (see ControlProtocol), so every
// type decodes tolerantly: unknown keys are ignored and missing optional keys take defaults.
// New features are added as new optional fields / new command cases; old clients ignore them
// and `capabilities` tells new clients which controls a sender actually supports.
// =====================================================================================

/// What a speaker is doing right now (mirrors `SinkState` / the app's speaker phase).
///
/// Wire compatibility: the value travels as a string, and a decoder that meets a value it does not
/// know takes `.off` (so `reconnecting` / `waiting`, added in a later build, decode as `.off` in
/// older clients, while `isActive` — sent explicitly — still says the speaker is switched on).
public enum RemoteSpeakerState: String, Codable, Sendable, Equatable {
    case off
    case connecting
    case playing
    case failed
    /// Was playing, dropped out for a transient reason; the sender retries by itself.
    case reconnecting
    /// Wanted (switched on, possibly in an earlier session) but not on the network / plugged in
    /// yet; the sender connects as soon as it appears.
    case waiting

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteSpeakerState(rawValue: raw) ?? .off
    }

    /// The user has the speaker switched on (whether or not it is audible right now).
    public var isOn: Bool {
        switch self {
        case .connecting, .playing, .reconnecting, .waiting: return true
        case .off, .failed: return false
        }
    }
}

public struct RemoteSpeaker: Codable, Identifiable, Equatable, Sendable {
    /// Stable speaker id (`SinkDescriptor.id`).
    public var id: String
    public var name: String
    public var kind: SinkKind
    /// Secondary text ("Bluetooth", "AirPlay 2 · HomePod mini", …).
    public var detail: String
    /// Optional picture hint; the Mac app's `SpeakerIcon` raw values ("laptop", "airpods",
    /// "homepodMini", …).
    /// Clients fall back to `kind` for unknown values.
    public var icon: String?
    /// The speaker is switched on (connecting, playing, reconnecting or waiting). `false` for off
    /// and failed.
    public var isActive: Bool
    public var state: RemoteSpeakerState
    /// Failure text shown on the speaker's row when `state == .failed`.
    public var failure: String?
    /// 0…1 slider position.
    public var volume: Float
    /// `false` while the speaker cannot be used: it vanished from discovery (`reconnecting`), has
    /// not appeared yet (`waiting`), or the sender cannot drive it at all (unsupported).
    public var isAvailable: Bool

    public init(id: String, name: String, kind: SinkKind, detail: String = "", icon: String? = nil,
                isActive: Bool, state: RemoteSpeakerState, failure: String? = nil, volume: Float,
                isAvailable: Bool = true) {
        self.id = id; self.name = name; self.kind = kind; self.detail = detail; self.icon = icon
        self.isActive = isActive; self.state = state; self.failure = failure
        self.volume = volume; self.isAvailable = isAvailable
    }

    /// Convenience for hosts that track the richer `RemoteSpeakerState` themselves.
    public init(descriptor: SinkDescriptor, phase: RemoteSpeakerState, failure: String? = nil, volume: Float,
                icon: String? = nil, isAvailable: Bool = true) {
        self.init(id: descriptor.id, name: descriptor.name, kind: descriptor.kind, detail: descriptor.detail,
                  icon: icon, isActive: phase.isOn, state: phase, failure: phase == .failed ? failure : nil,
                  volume: volume, isAvailable: isAvailable)
    }

    /// Convenience for hosts that have a `SinkDescriptor` and a `SinkState`.
    public init(descriptor: SinkDescriptor, state sinkState: SinkState, volume: Float,
                icon: String? = nil, isAvailable: Bool = true) {
        let (state, failure): (RemoteSpeakerState, String?)
        switch sinkState {
        case .idle: (state, failure) = (.off, nil)
        case .connecting: (state, failure) = (.connecting, nil)
        case .playing: (state, failure) = (.playing, nil)
        case .failed(let why): (state, failure) = (.failed, why)
        }
        self.init(id: descriptor.id, name: descriptor.name, kind: descriptor.kind, detail: descriptor.detail,
                  icon: icon, isActive: state == .connecting || state == .playing, state: state,
                  failure: failure, volume: volume, isAvailable: isAvailable)
    }

    /// `true` for speakers on the network (AirPlay, Satellite, Chromecast); `false` for this Mac's devices.
    public var isNetwork: Bool { kind != .local }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, detail, icon, isActive, state, failure, volume, isAvailable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        let kindRaw = try c.decodeIfPresent(String.self, forKey: .kind) ?? SinkKind.airplay.rawValue
        // A kind this build does not know is some kind of network speaker.
        kind = SinkKind(rawValue: kindRaw) ?? .airplay
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        state = try c.decodeIfPresent(RemoteSpeakerState.self, forKey: .state) ?? .off
        isActive = try c.decodeIfPresent(Bool.self, forKey: .isActive) ?? state.isOn
        failure = try c.decodeIfPresent(String.self, forKey: .failure)
        volume = try c.decodeIfPresent(Float.self, forKey: .volume) ?? 1
        isAvailable = try c.decodeIfPresent(Bool.self, forKey: .isAvailable) ?? true
    }
}

/// Feature flags a sender advertises in `RemoteState.capabilities`. Clients show a control only
/// when its capability is present, so a newer client degrades gracefully against an older sender.
public enum RemoteCapability {
    public static let speakerActive = "speakerActive"
    public static let speakerVolume = "speakerVolume"
    public static let masterVolume = "masterVolume"
    /// The optional low-rate level-meter stream (`/api/events?levels=1`).
    public static let levels = "levels"

    public static let standard: [String] = [speakerActive, speakerVolume, masterVolume]
}

/// Everything a remote shows. The host app's delegate returns it; the server fills in
/// `senderID`, `revision` (and `senderName` when the delegate leaves it empty).
public struct RemoteState: Codable, Equatable, Sendable {
    /// Stable identity of the sender (persisted by the server through its storage hook).
    public var senderID: String
    public var senderName: String
    /// Increases by one each time the pushed state changes. Assigned by the server.
    public var revision: UInt64
    /// "Music", "System-Wide Audio", "USB Microphone", … Empty when no source is chosen.
    public var sourceName: String
    /// Secondary source text ("Application audio", "Input device", …).
    public var sourceDetail: String
    /// Optional picture hint for the source: "system", "app", "input".
    public var sourceIcon: String?
    /// Audio is being captured (the source is running).
    public var isCapturing: Bool
    /// 0…1.
    public var masterVolume: Float
    public var speakers: [RemoteSpeaker]
    /// See `RemoteCapability`.
    public var capabilities: [String]

    public init(senderID: String = "", senderName: String = "", revision: UInt64 = 0,
                sourceName: String, sourceDetail: String = "", sourceIcon: String? = nil,
                isCapturing: Bool, masterVolume: Float, speakers: [RemoteSpeaker],
                capabilities: [String] = RemoteCapability.standard) {
        self.senderID = senderID; self.senderName = senderName; self.revision = revision
        self.sourceName = sourceName; self.sourceDetail = sourceDetail; self.sourceIcon = sourceIcon
        self.isCapturing = isCapturing; self.masterVolume = masterVolume; self.speakers = speakers
        self.capabilities = capabilities
    }

    public func speaker(_ id: String) -> RemoteSpeaker? { speakers.first { $0.id == id } }

    private enum CodingKeys: String, CodingKey {
        case senderID, senderName, revision, sourceName, sourceDetail, sourceIcon, isCapturing
        case masterVolume, speakers, capabilities
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        senderID = try c.decodeIfPresent(String.self, forKey: .senderID) ?? ""
        senderName = try c.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        sourceName = try c.decodeIfPresent(String.self, forKey: .sourceName) ?? ""
        sourceDetail = try c.decodeIfPresent(String.self, forKey: .sourceDetail) ?? ""
        sourceIcon = try c.decodeIfPresent(String.self, forKey: .sourceIcon)
        isCapturing = try c.decodeIfPresent(Bool.self, forKey: .isCapturing) ?? false
        masterVolume = try c.decodeIfPresent(Float.self, forKey: .masterVolume) ?? 1
        speakers = try c.decodeIfPresent([RemoteSpeaker].self, forKey: .speakers) ?? []
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? RemoteCapability.standard
    }
}

/// A request from a remote. All commands are absolute ("set X to Y"), hence idempotent: the server
/// and the client may drop superseded commands with the same `coalescingKey` and retry freely.
///
/// Wire form: `{"type":"setSpeakerVolume","id":"…","volume":0.5}`.
public enum RemoteCommand: Codable, Equatable, Sendable {
    case setSpeakerActive(id: String, active: Bool)
    case setSpeakerVolume(id: String, volume: Float)
    case setMasterVolume(Float)

    /// Commands with the same key supersede each other (latest wins).
    public var coalescingKey: String {
        switch self {
        case .setSpeakerActive(let id, _): return "active:" + id
        case .setSpeakerVolume(let id, _): return "volume:" + id
        case .setMasterVolume: return "master"
        }
    }

    /// The speaker a command refers to, if any.
    public var speakerID: String? {
        switch self {
        case .setSpeakerActive(let id, _), .setSpeakerVolume(let id, _): return id
        case .setMasterVolume: return nil
        }
    }

    /// The capability a sender must advertise for this command.
    public var requiredCapability: String {
        switch self {
        case .setSpeakerActive: return RemoteCapability.speakerActive
        case .setSpeakerVolume: return RemoteCapability.speakerVolume
        case .setMasterVolume: return RemoteCapability.masterVolume
        }
    }

    private enum CodingKeys: String, CodingKey { case type, id, active, volume }

    public enum DecodingFailure: Error, Equatable { case unknownType(String), invalidValue(String) }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        func volume() throws -> Float {
            let v = try c.decode(Double.self, forKey: .volume)
            guard v.isFinite, v >= 0, v <= 1 else { throw DecodingFailure.invalidValue("volume must be within 0…1") }
            return Float(v)
        }
        func speakerID() throws -> String {
            let id = try c.decode(String.self, forKey: .id)
            guard !id.isEmpty, id.utf8.count <= 512 else { throw DecodingFailure.invalidValue("bad speaker id") }
            return id
        }
        switch type {
        case "setSpeakerActive": self = .setSpeakerActive(id: try speakerID(), active: try c.decode(Bool.self, forKey: .active))
        case "setSpeakerVolume": self = .setSpeakerVolume(id: try speakerID(), volume: try volume())
        case "setMasterVolume": self = .setMasterVolume(try volume())
        default: throw DecodingFailure.unknownType(type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .setSpeakerActive(let id, let active):
            try c.encode("setSpeakerActive", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(active, forKey: .active)
        case .setSpeakerVolume(let id, let volume):
            try c.encode("setSpeakerVolume", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(volume, forKey: .volume)
        case .setMasterVolume(let volume):
            try c.encode("setMasterVolume", forKey: .type)
            try c.encode(volume, forKey: .volume)
        }
    }
}

/// One level-meter sample: linear peak per channel, 0…1 (post master volume). Sent only on the
/// optional level stream, at most `ControlServerLimits.levelRate` times per second.
public struct RemoteLevels: Codable, Equatable, Sendable {
    public var left: Float
    public var right: Float

    public init(left: Float, right: Float) { self.left = left; self.right = right }

    private enum CodingKeys: String, CodingKey { case left = "l", right = "r" }
}
