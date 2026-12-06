import CoreAudio
import Foundation

/// What to capture.
public enum CaptureSourceSpec: Hashable, Codable, Sendable {
    /// Everything every process plays, except this process (and `CaptureSource.excludedBundleIDs`).
    case systemWide
    /// Every audio process that belongs to the app (helpers, XPC services, the browser behind a
    /// web-app shim). Works before the app is launched or while it is silent.
    case application(bundleID: String)
    /// A Core Audio input device (microphone, line in, virtual device), by device UID.
    case inputDevice(uid: String)
}

/// Processes named by app and/or pid. An app (bundle id) covers every process attributed to it
/// (helpers, XPC services, children — see `ProcessResolver`); pids name single processes.
public struct ProcessSelection: Hashable, Sendable {
    public var bundleIDs: Set<String>
    public var pids: Set<pid_t>

    public init(bundleIDs: Set<String> = [], pids: Set<pid_t> = []) {
        self.bundleIDs = bundleIDs
        self.pids = pids
    }

    public static let none = ProcessSelection()
    public var isEmpty: Bool { bundleIDs.isEmpty && pids.isEmpty }

    public func union(_ other: ProcessSelection) -> ProcessSelection {
        ProcessSelection(bundleIDs: bundleIDs.union(other.bundleIDs), pids: pids.union(other.pids))
    }

    func matches(_ p: AudioProcess) -> Bool {
        pids.contains(p.pid) || bundleIDs.contains { ProcessResolver.process(p, belongsTo: $0) }
    }
}

/// The app whose processes actually render another app's audio: the browser behind a
/// Chromium "installed web app" shim. Capturing the shim captures everything that browser plays
/// (all its tabs and other web apps) — a process tap cannot separate them, because the browser
/// renders all of its audio in one shared audio-service process.
public struct AudioHost: Hashable, Sendable {
    public let bundleID: String
    public let name: String

    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }
}

public struct CapturableApp: Identifiable, Hashable, Sendable {
    public var id: String { bundleID }
    public let bundleID: String
    public let name: String
    /// Bundle location, for the icon (`NSWorkspace.shared.icon(forFile:)`).
    public let bundleURL: URL?
    public let pid: pid_t
    /// Some process belonging to the app is currently doing audio output IO.
    public let isPlayingAudio: Bool
    /// Set when the app's audio is rendered by another app it shares with everything else that
    /// app plays (see `AudioHost`); capturing this app then captures the host.
    public let audioHost: AudioHost?

    public init(bundleID: String, name: String, bundleURL: URL?, pid: pid_t, isPlayingAudio: Bool, audioHost: AudioHost? = nil) {
        self.bundleID = bundleID
        self.name = name
        self.bundleURL = bundleURL
        self.pid = pid
        self.isPlayingAudio = isPlayingAudio
        self.audioHost = audioHost
    }
}

public struct CaptureInputDevice: Identifiable, Hashable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    /// Total input channels (all input streams).
    public let channelCount: Int
    public let nominalSampleRate: Double
    public let isDefault: Bool

    public init(uid: String, name: String, channelCount: Int = 0, nominalSampleRate: Double = 0, isDefault: Bool = false) {
        self.uid = uid
        self.name = name
        self.channelCount = channelCount
        self.nominalSampleRate = nominalSampleRate
        self.isDefault = isDefault
    }
}

public enum CaptureError: Error, CustomStringConvertible, Sendable {
    case unsupportedOS
    case coreAudio(String, OSStatus)
    case deviceNotFound(String)
    case unsupportedFormat(String)
    case notAuthorized(String)
    case alreadyStarted
    case unrecoverable(String)

    public var description: String {
        switch self {
        case .unsupportedOS: return "process taps need macOS 14.2 or later"
        case let .coreAudio(what, status): return "\(what) failed: \(CA.fourCC(UInt32(bitPattern: status))) (\(status))"
        case let .deviceNotFound(uid): return "input device not found: \(uid)"
        case let .unsupportedFormat(s): return "unsupported format: \(s)"
        case let .notAuthorized(s): return "not authorized: \(s)"
        case .alreadyStarted: return "capture already started"
        case let .unrecoverable(s): return "capture failed: \(s)"
        }
    }
}

@inline(__always)
func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws {
    if status != noErr { throw CaptureError.coreAudio(what(), status) }
}
