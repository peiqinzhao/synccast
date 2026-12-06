import AppKit
import CoreAudio
import Darwin
import Foundation

/// One Core Audio process object (a client of coreaudiod).
struct AudioProcess: Hashable {
    let objectID: AudioObjectID
    let pid: pid_t
    /// As reported by Core Audio (empty for unbundled tools).
    let bundleID: String
    let isRunningOutput: Bool
    let isRunningInput: Bool
}

/// Maps processes to the app they belong to. Audio is frequently rendered by helpers: Chrome /
/// Electron "Helper (Renderer)" processes, Safari's `com.apple.WebKit.GPU` XPC service (ppid 1,
/// attributed to Safari only through the responsible-process SPI), `afplay` children, …
enum ProcessResolver {

    // MARK: Core Audio process objects

    private static let identityLock = NSLock()
    nonisolated(unsafe) private static var identityCache: [AudioObjectID: (pid: pid_t, bundleID: String)] = [:]

    /// Every Core Audio client. Each property read is a round trip to coreaudiod (≈0.1 ms), so
    /// pid / bundle id are cached per process object (fixed for its lifetime) and the run state
    /// is read only when asked for: a polled call costs one list read.
    static func audioProcesses(withRunState: Bool = true) -> [AudioProcess] {
        let ids = CA.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList,
                           of: AudioObjectID.self)
        identityLock.lock()
        let cached = identityCache
        identityLock.unlock()
        var identities: [AudioObjectID: (pid: pid_t, bundleID: String)] = [:]
        let result: [AudioProcess] = ids.compactMap { id in
            let identity: (pid: pid_t, bundleID: String)
            if let hit = cached[id] {
                identity = hit
            } else {
                guard let pid = try? CA.get(id, kAudioProcessPropertyPID, initial: pid_t(-1)), pid > 0 else { return nil }
                identity = (pid, CA.string(id, kAudioProcessPropertyBundleID) ?? "")
            }
            identities[id] = identity
            return AudioProcess(objectID: id, pid: identity.pid, bundleID: identity.bundleID,
                                isRunningOutput: withRunState && (CA.uint32(id, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0,
                                isRunningInput: withRunState && (CA.uint32(id, kAudioProcessPropertyIsRunningInput) ?? 0) != 0)
        }
        identityLock.lock()
        identityCache = identities
        identityLock.unlock()
        return result
    }

    static func processObject(forPID pid: pid_t) -> AudioObjectID? {
        let id = try? CA.get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTranslatePIDToProcessObject,
                             qualifier: pid, initial: AudioObjectID(kAudioObjectUnknown))
        guard let id, id != kAudioObjectUnknown else { return nil }
        return id
    }

    /// This process's own Core Audio process object (it exists once we are a HAL client).
    static var ownProcessObject: AudioObjectID? { processObject(forPID: getpid()) }

    // MARK: BSD process facts

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsibleFn: ResponsibleFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()

    /// The process macOS holds responsible for `pid` (the app that launched an XPC service / helper).
    static func responsiblePID(_ pid: pid_t) -> pid_t? {
        guard let fn = responsibleFn else { return nil }
        let r = fn(pid)
        return r > 0 ? r : nil
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let ppid = pid_t(info.pbi_ppid)
        return ppid > 0 ? ppid : nil
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(cString: buf)
    }

    /// Bundle identifiers that describe `pid`: its own (innermost) bundle and the outermost `.app`
    /// containing its executable (so a helper nested in Chrome.app also yields com.google.Chrome).
    static func bundleIDs(ofPID pid: pid_t) -> [String] {
        var ids: [String] = []
        if let app = NSRunningApplication(processIdentifier: pid), let id = app.bundleIdentifier { ids.append(id) }
        if let path = executablePath(pid) {
            for id in bundleIDs(enclosingPath: path) where !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    private static let bundleCacheLock = NSLock()
    nonisolated(unsafe) private static var bundleIDCache: [String: String] = [:]

    /// Bundle ids of every `.app`/`.xpc`/`.appex` directory on the executable's path, innermost first.
    static func bundleIDs(enclosingPath path: String) -> [String] {
        var result: [String] = []
        var url = URL(fileURLWithPath: path).deletingLastPathComponent()
        while url.path != "/" && !url.path.isEmpty {
            let ext = url.pathExtension.lowercased()
            if ext == "app" || ext == "xpc" || ext == "appex" {
                if let id = cachedBundleID(atBundlePath: url.path) { result.append(id) }
            }
            url.deleteLastPathComponent()
        }
        return result
    }

    private static func cachedBundleID(atBundlePath path: String) -> String? {
        bundleCacheLock.lock()
        if let id = bundleIDCache[path] { bundleCacheLock.unlock(); return id.isEmpty ? nil : id }
        bundleCacheLock.unlock()
        let id = Bundle(path: path)?.bundleIdentifier ?? ""
        bundleCacheLock.lock()
        bundleIDCache[path] = id
        bundleCacheLock.unlock()
        return id.isEmpty ? nil : id
    }

    // MARK: App identity

    /// Chromium-family "installed web app" shims (`com.google.Chrome.app.<id>`, Edge/Brave/Arc …)
    /// make no sound themselves; the browser's helpers do. Returns the browser's bundle id.
    static func audioOwnerBundleID(for bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
           let info = Bundle(url: url)?.infoDictionary,
           info["CrAppModeShortcutID"] != nil,
           let browser = info["CrBundleIdentifier"] as? String, !browser.isEmpty {
            return browser
        }
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bundleID {
            if let url = app.bundleURL, let info = Bundle(url: url)?.infoDictionary,
               info["CrAppModeShortcutID"] != nil,
               let browser = info["CrBundleIdentifier"] as? String, !browser.isEmpty {
                return browser
            }
        }
        // Fallback when the shim cannot be located: "<browser>.app.<id>".
        if let range = bundleID.range(of: ".app.") {
            let prefix = String(bundleID[..<range.lowerBound])
            let knownBrowsers: Set<String> = [
                "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
                "org.chromium.Chromium", "com.microsoft.edgemac", "com.microsoft.edgemac.Beta",
                "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary", "com.brave.Browser",
                "com.brave.Browser.beta", "com.brave.Browser.nightly", "company.thebrowser.Browser",
                "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
            ]
            if knownBrowsers.contains(prefix) { return prefix }
        }
        return bundleID
    }

    /// True if `candidate` is `owner` or one of its sub-identifiers (`owner.helper.renderer`).
    @inline(__always)
    static func idMatches(_ candidate: String, _ owner: String) -> Bool {
        candidate == owner || (candidate.count > owner.count && candidate.hasPrefix(owner) &&
                               candidate[candidate.index(candidate.startIndex, offsetBy: owner.count)] == ".")
    }

    /// Does `process` belong to the app `owner` (an already-resolved audio-owner bundle id)?
    static func process(_ process: AudioProcess, belongsTo owner: String) -> Bool {
        attributedBundleIDs(process).contains { idMatches($0, owner) }
    }

    private struct CacheKey: Hashable { let object: AudioObjectID; let pid: pid_t }
    private static let attributionLock = NSLock()
    nonisolated(unsafe) private static var attributionCache: [CacheKey: [String]] = [:]

    /// All bundle ids a process can be attributed to: Core Audio's bundle id, its own and enclosing
    /// bundles, the responsible process's bundles, and those of its ancestors (up to launchd).
    /// Cached per (process object, pid): attribution does not change during a process's life.
    static func attributedBundleIDs(_ process: AudioProcess) -> [String] {
        let key = CacheKey(object: process.objectID, pid: process.pid)
        attributionLock.lock()
        if let hit = attributionCache[key] { attributionLock.unlock(); return hit }
        attributionLock.unlock()
        let ids = computeAttribution(process)
        attributionLock.lock()
        if attributionCache.count > 512 { attributionCache.removeAll() }
        attributionCache[key] = ids
        attributionLock.unlock()
        return ids
    }

    private static func computeAttribution(_ process: AudioProcess) -> [String] {
        var ids: [String] = []
        func add(_ list: [String]) { for id in list where !ids.contains(id) { ids.append(id) } }
        if !process.bundleID.isEmpty { add([process.bundleID]) }
        add(bundleIDs(ofPID: process.pid))
        if let r = responsiblePID(process.pid), r != process.pid { add(bundleIDs(ofPID: r)) }
        var pid = process.pid
        for _ in 0..<8 {
            guard let parent = parentPID(pid), parent > 1, parent != pid else { break }
            add(bundleIDs(ofPID: parent))
            pid = parent
        }
        return ids
    }

    /// Audio process objects belonging to `owner`, never including this process. Includes the
    /// owner's network-linked media helpers (see `mediaHelpers`).
    static func processObjects(belongingTo owner: String, in processes: [AudioProcess]) -> [AudioProcess] {
        let me = getpid()
        let own = processes.filter { $0.pid != me && process($0, belongsTo: owner) }
        let helpers = linkedHelperProcesses(owner: owner, in: processes).filter { h in h.pid != me && !own.contains(h) }
        return own + helpers
    }

    // MARK: Media helpers

    /// Shared system services that render another app's audio, by app. Such a helper counts as
    /// part of the app only while it talks to a remote host the app itself is connected to: the
    /// same service also carries unrelated audio (FaceTime calls go through avconferenced too).
    /// Measured on macOS 15.7: while Screen Sharing.app shows another Mac, it is not a Core Audio
    /// client at all (control over TCP 5900); the remote Mac's sound arrives over UDP 5900/5901 in
    /// `avconferenced`, which plays it.
    static let mediaHelpers: [String: [String]] = [
        "com.apple.ScreenSharing": ["com.apple.avconferenced"],
    ]

    /// Audio processes of `owner`'s media helpers that share a (non-loopback) remote address with
    /// one of `owner`'s own processes. Not cached: network state changes without notice.
    static func linkedHelperProcesses(owner: String, in processes: [AudioProcess]) -> [AudioProcess] {
        guard let helperIDs = mediaHelpers.first(where: { idMatches(owner, $0.key) })?.value else { return [] }
        let helpers = processes.filter { p in helperIDs.contains { process(p, belongsTo: $0) } }
        guard !helpers.isEmpty else { return [] }
        var ownerPeers = Set<IPAddress>()
        for pid in pids(ofApp: owner) { ownerPeers.formUnion(ProcessNetwork.remoteAddresses(ofPID: pid)) }
        ownerPeers = ownerPeers.filter { !$0.isLoopback }
        guard !ownerPeers.isEmpty else { return [] }
        return helpers.filter { !ProcessNetwork.remoteAddresses(ofPID: $0.pid).isDisjoint(with: ownerPeers) }
    }

    // MARK: BSD processes of an app

    /// Every process ID on the system (any user).
    static func allPIDs() -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        return pids.prefix(Int(got)).filter { $0 > 0 }
    }

    /// Processes (not only Core Audio clients) belonging to `bundleID`: those whose executable
    /// lies in a bundle with that id (or a sub-id), and those that process is responsible for
    /// or parent of (helpers, XPC services). Scans the process table (≈1–3 ms).
    static func pids(ofApp bundleID: String) -> [pid_t] {
        var roots = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        let all = allPIDs()
        if roots.isEmpty {
            // Not a LaunchServices app (or not launched through it): find it by executable path.
            for pid in all {
                if let path = executablePath(pid), path.contains(".app/") || path.contains(".xpc/") || path.contains(".appex/"),
                   bundleIDs(enclosingPath: path).contains(where: { idMatches($0, bundleID) }) {
                    roots.insert(pid)
                }
            }
        }
        guard !roots.isEmpty else { return [] }
        var result = roots
        for pid in all where !result.contains(pid) {
            if let r = responsiblePID(pid), roots.contains(r) { result.insert(pid) }
        }
        for root in roots { result.formUnion(childPIDs(root)) }
        return result.sorted()
    }

    static func childPIDs(_ pid: pid_t) -> [pid_t] {
        var buf = [pid_t](repeating: 0, count: 256)
        let n = buf.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return [] }
        return Array(buf.prefix(Int(n))).filter { $0 > 0 }
    }
}

/// One process found by `ProcessInspector`, with its remote network addresses.
public struct InspectedProcess: Hashable, Sendable {
    public let pid: pid_t
    /// The app or helper bundle id it was found for.
    public let bundleID: String
    /// Found as a media helper (a shared service), not as part of the app itself.
    public let isHelper: Bool
    /// A Core Audio client (can be tapped / muted).
    public let isAudioClient: Bool
    public let remoteAddresses: Set<IPAddress>

    public init(pid: pid_t, bundleID: String, isHelper: Bool, isAudioClient: Bool, remoteAddresses: Set<IPAddress>) {
        self.pid = pid
        self.bundleID = bundleID
        self.isHelper = isHelper
        self.isAudioClient = isAudioClient
        self.remoteAddresses = remoteAddresses
    }
}

/// Read-only inspection of processes and their network peers (for the feedback guard).
public enum ProcessInspector {
    /// The processes of each app in `apps` (all BSD processes attributed to it) and the Core
    /// Audio clients attributed to each helper id in `helpers`, never this process. A few ms;
    /// call it off the main thread.
    public static func inspect(apps: Set<String>, helpers: Set<String>) -> [InspectedProcess] {
        let me = getpid()
        var result: [InspectedProcess] = []
        let audio = ProcessResolver.audioProcesses(withRunState: false)
        let audioPIDs = Set(audio.map(\.pid))
        for app in apps.sorted() {
            for pid in ProcessResolver.pids(ofApp: app) where pid != me {
                result.append(InspectedProcess(pid: pid, bundleID: app, isHelper: false, isAudioClient: audioPIDs.contains(pid),
                                               remoteAddresses: ProcessNetwork.remoteAddresses(ofPID: pid)))
            }
        }
        for helper in helpers.sorted() {
            for p in audio where p.pid != me && ProcessResolver.process(p, belongsTo: helper) {
                result.append(InspectedProcess(pid: p.pid, bundleID: helper, isHelper: true, isAudioClient: true,
                                               remoteAddresses: ProcessNetwork.remoteAddresses(ofPID: p.pid)))
            }
        }
        return result
    }

    /// True if `pid` is `ancestor` or descends from it (parent chain, up to 16 levels).
    public static func isDescendant(_ pid: pid_t, of ancestor: pid_t) -> Bool {
        var p = pid
        for _ in 0..<16 {
            if p == ancestor { return true }
            guard let parent = ProcessResolver.parentPID(p), parent > 1, parent != p else { return false }
            p = parent
        }
        return false
    }

    /// Every current Core Audio client process: pid and process object.
    public static func audioClients() -> [(pid: pid_t, objectID: AudioObjectID, isRunningOutput: Bool)] {
        ProcessResolver.audioProcesses().map { ($0.pid, $0.objectID, $0.isRunningOutput) }
    }

    /// Media helpers CaptureKit knows for `bundleID` (e.g. avconferenced for Screen Sharing).
    public static func mediaHelpers(of bundleID: String) -> [String] {
        ProcessResolver.mediaHelpers.first { ProcessResolver.idMatches(bundleID, $0.key) }?.value ?? []
    }
}
