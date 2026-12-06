import AppKit
import CoreAudio
import Foundation

/// What can be captured right now. Calls are synchronous Core Audio / LaunchServices queries
/// (a few ms); call them from a background queue if the UI polls frequently.
public enum CaptureCatalog {

    /// Regular GUI apps (what a user would call "running applications"), sorted by name,
    /// excluding this process. `isPlayingAudio` is true when any process attributed to the app
    /// (helpers, XPC services, or the browser behind a web-app shim) is doing output IO.
    public static func runningApplications() -> [CapturableApp] {
        let me = getpid()
        let playing = playingOwnerBundleIDs()
        var seen = Set<String>()
        var apps: [CapturableApp] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, app.processIdentifier != me,
                  let bundleID = app.bundleIdentifier, !seen.contains(bundleID) else { continue }
            seen.insert(bundleID)
            let owner = ProcessResolver.audioOwnerBundleID(for: bundleID)
            let isPlaying = playing.contains { ProcessResolver.idMatches($0, owner) }
            apps.append(CapturableApp(bundleID: bundleID,
                                      name: app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? bundleID,
                                      bundleURL: app.bundleURL,
                                      pid: app.processIdentifier,
                                      isPlayingAudio: isPlaying,
                                      audioHost: owner == bundleID ? nil : AudioHost(bundleID: owner, name: appName(owner))))
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Input-capable Core Audio devices, sorted by name. Excludes SyncCast's own private
    /// aggregate devices.
    public static func inputDevices() -> [CaptureInputDevice] {
        let defaultInput = CA.defaultInputDevice
        var result: [CaptureInputDevice] = []
        for device in CA.allDevices {
            let channels = CA.channelCount(device, kAudioObjectPropertyScopeInput)
            guard channels > 0, let uid = CA.deviceUID(device), !uid.hasPrefix(aggregateUIDPrefix) else { continue }
            result.append(CaptureInputDevice(uid: uid, name: CA.name(device) ?? uid, channelCount: channels,
                                             nominalSampleRate: CA.nominalSampleRate(device) ?? 0,
                                             isDefault: device == defaultInput))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Diagnostic view of every Core Audio client process and the bundle ids it is attributed to.
    public struct AudioProcessEntry: Sendable {
        public let pid: pid_t
        public let bundleID: String
        public let executable: String
        public let isRunningOutput: Bool
        public let isRunningInput: Bool
        public let attributedTo: [String]
    }

    public static func audioProcesses() -> [AudioProcessEntry] {
        ProcessResolver.audioProcesses().map { p in
            AudioProcessEntry(pid: p.pid, bundleID: p.bundleID,
                              executable: ProcessResolver.executablePath(p.pid).map { ($0 as NSString).lastPathComponent } ?? "?",
                              isRunningOutput: p.isRunningOutput, isRunningInput: p.isRunningInput,
                              attributedTo: ProcessResolver.attributedBundleIDs(p))
        }
    }

    /// The bundle id whose processes `.application(bundleID:)` actually taps (the browser for a
    /// Chromium web-app shim, otherwise the id itself).
    public static func audioOwner(ofBundleID bundleID: String) -> String {
        ProcessResolver.audioOwnerBundleID(for: bundleID)
    }

    /// The app that renders `bundleID`'s audio when that is another app (a Chromium web-app
    /// shim → its browser); nil when the app plays its own audio. Measured on macOS 15 with a
    /// Chrome web app: the shim process (`app_mode_loader`) is no Core Audio client at all; the
    /// page runs in the browser and all of Chrome's audio leaves through one audio-service helper.
    public static func audioHost(ofBundleID bundleID: String) -> AudioHost? {
        let owner = ProcessResolver.audioOwnerBundleID(for: bundleID)
        return owner == bundleID ? nil : AudioHost(bundleID: owner, name: appName(owner))
    }

    /// Display name of an installed / running app ("Google Chrome"), or the id itself.
    public static func appName(_ bundleID: String) -> String {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let name = running.localizedName, !name.isEmpty {
            return name
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    private static func playingOwnerBundleIDs() -> [String] {
        var ids: [String] = []
        for p in ProcessResolver.audioProcesses() where p.isRunningOutput && p.pid != getpid() {
            for id in ProcessResolver.attributedBundleIDs(p) where !ids.contains(id) { ids.append(id) }
        }
        return ids
    }
}
