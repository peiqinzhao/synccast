import Foundation
import SyncCastCore

/// A chosen source, as persisted and shown in the UI.
struct SourceSelection: Codable, Hashable, Sendable {
    var spec: SourceSpec
    var name: String
    /// Application bundle path, for the icon (applications only).
    var appPath: String?

    static let systemWide = SourceSelection(spec: .systemWide, name: "System-Wide Audio")

    var isApplication: Bool {
        if case .application = spec { return true }
        return false
    }
}

/// Per-speaker settings that survive relaunch, keyed by `SinkDescriptor.id`.
struct SpeakerPrefs: Codable, Equatable, Sendable {
    static let defaultVolume: Float = 0.75

    var volume: Float = SpeakerPrefs.defaultVolume
    /// Seconds; positive = later.
    var syncOffset: Double = 0
    var hidden = false
    /// The user wants this speaker on; re-activated at launch.
    var transmitting = false
    /// Last known name / kind / icon: diagnostics, and the placeholder row of a wanted speaker
    /// that has not appeared yet this session.
    var name: String?
    var kind: SinkKind?
    var icon: SpeakerIcon?
    /// Network speakers: buffer (seconds) chosen for this speaker instead of the latency preset.
    var networkBuffer: Double?
}

struct EffectsPrefs: Codable, Equatable, Sendable {
    var masterVolume: Float = 1
    var balance: Float = 0
    var eqEnabled = false
    var gains: [Float] = Array(repeating: 0, count: 10)
}

/// UserDefaults-backed settings. One instance per process; the self-test uses its own suite.
@MainActor
final class Preferences {
    let defaults: UserDefaults

    private enum Key {
        static let speakers = "speakers.v1"
        static let source = "source.v1"
        static let recents = "recentApplications.v1"
        static let effects = "effects.v1"
        static let muteOriginal = "muteOriginal"
        static let restoreOnLaunch = "restoreOnLaunch"
        static let showStatusItem = "showStatusItem"
        static let showVirtualDevices = "showVirtualDevices"
        static let remoteEnabled = "remoteControl.enabled"
        static let remotePort = "remoteControl.port"
        static let openWindows = "openWindows"
        static let preventFeedback = "preventFeedback"
        static let remoteDesktopApps = "remoteDesktopApps.v1"
        static let neverCapture = "neverCaptureApps.v1"
        static let networkLatency = "networkLatency"
    }

    static let maxRecents = 5

    init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.muteOriginal: true,
            Key.restoreOnLaunch: true,
            Key.showStatusItem: true,
            Key.showVirtualDevices: false,
            Key.remoteEnabled: false,
            Key.preventFeedback: true,
        ])
        speakers = Self.decode([String: SpeakerPrefs].self, defaults.data(forKey: Key.speakers)) ?? [:]
        source = Self.decode(SourceSelection.self, defaults.data(forKey: Key.source))
        recents = Self.decode([SourceSelection].self, defaults.data(forKey: Key.recents)) ?? []
        effects = Self.decode(EffectsPrefs.self, defaults.data(forKey: Key.effects)) ?? EffectsPrefs()
    }

    var speakers: [String: SpeakerPrefs] {
        didSet { if speakers != oldValue { store(speakers, Key.speakers) } }
    }

    var source: SourceSelection? {
        didSet { if source != oldValue { store(source, Key.source) } }
    }

    /// Most recent first; applications only.
    var recents: [SourceSelection] {
        didSet { if recents != oldValue { store(recents, Key.recents) } }
    }

    var effects: EffectsPrefs {
        didSet { if effects != oldValue { store(effects, Key.effects) } }
    }

    var muteOriginal: Bool {
        get { defaults.bool(forKey: Key.muteOriginal) }
        set { defaults.set(newValue, forKey: Key.muteOriginal) }
    }

    var restoreOnLaunch: Bool {
        get { defaults.bool(forKey: Key.restoreOnLaunch) }
        set { defaults.set(newValue, forKey: Key.restoreOnLaunch) }
    }

    var showStatusItem: Bool {
        get { defaults.bool(forKey: Key.showStatusItem) }
        set { defaults.set(newValue, forKey: Key.showStatusItem) }
    }

    /// List software outputs (loopback drivers, aggregate devices) as speakers.
    var showVirtualDevices: Bool {
        get { defaults.bool(forKey: Key.showVirtualDevices) }
        set { defaults.set(newValue, forKey: Key.showVirtualDevices) }
    }

    var remoteControlEnabled: Bool {
        get { defaults.bool(forKey: Key.remoteEnabled) }
        set { defaults.set(newValue, forKey: Key.remoteEnabled) }
    }

    /// The remote-control server's port, kept so web-remote bookmarks survive relaunches (0 = none yet).
    var remoteControlPort: UInt16 {
        get { UInt16(clamping: defaults.integer(forKey: Key.remotePort)) }
        set { defaults.set(Int(newValue), forKey: Key.remotePort) }
    }

    /// Defaults key of the remote-control credentials blob (server identity + paired remotes).
    static let remoteCredentialsKey = "remoteControl.credentials.v1"

    /// Auxiliary windows open at quit ("effects", "advanced", "settings").
    var openWindows: [String] {
        get { defaults.stringArray(forKey: Key.openWindows) ?? [] }
        set { defaults.set(newValue, forKey: Key.openWindows) }
    }

    /// Keep remote-desktop apps that carry a speaker's sound back out of the capture and silent.
    var preventFeedback: Bool {
        get { defaults.bool(forKey: Key.preventFeedback) }
        set { defaults.set(newValue, forKey: Key.preventFeedback) }
    }

    /// Bundle ids the user added to the built-in remote-desktop apps.
    var remoteDesktopApps: [String] {
        get { defaults.stringArray(forKey: Key.remoteDesktopApps) ?? [] }
        set { defaults.set(newValue, forKey: Key.remoteDesktopApps) }
    }

    /// Apps never captured by System-Wide Audio (bundle ids).
    var neverCaptureApps: [String] {
        get { defaults.stringArray(forKey: Key.neverCapture) ?? [] }
        set { defaults.set(newValue, forKey: Key.neverCapture) }
    }

    /// "Network speaker latency" preset.
    var networkLatency: NetworkLatency {
        get { defaults.string(forKey: Key.networkLatency).flatMap(NetworkLatency.init(rawValue:)) ?? .default }
        set { defaults.set(newValue.rawValue, forKey: Key.networkLatency) }
    }

    func speaker(_ id: String) -> SpeakerPrefs { speakers[id] ?? SpeakerPrefs() }

    func updateSpeaker(_ id: String, _ change: (inout SpeakerPrefs) -> Void) {
        var p = speakers[id] ?? SpeakerPrefs()
        change(&p)
        speakers[id] = p
    }

    func noteRecent(_ selection: SourceSelection) {
        guard selection.isApplication else { return }
        var list = recents.filter { $0.spec != selection.spec }
        list.insert(selection, at: 0)
        recents = Array(list.prefix(Self.maxRecents))
    }

    private func store<T: Encodable>(_ value: T?, _ key: String) {
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data?) -> T? {
        guard let data else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            Log.warn("prefs", "ignoring unreadable \(type): \(error)")
            return nil
        }
    }
}
