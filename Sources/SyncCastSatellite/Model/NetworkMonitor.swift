import AppKit
import Darwin
import Foundation
import Network
import ServiceManagement
import SyncCastCore

enum LocalNetworkAccess: Equatable {
    case unknown
    case granted
    case denied
}

/// Browses `_raop._tcp` for two reasons:
///  * **name collisions** — senders list speakers by the part after "@" in the instance name, so
///    another receiver called "Mac mini" (e.g. a different AirPlay receiver app on this Mac) looks
///    identical in an iPhone's list even though the full service names differ;
///  * **Local Network permission** — there is no API to ask for its state. A browse refused by
///    policy reports `kDNSServiceErr_PolicyDenied` once access is off; while the system prompt is
///    still unanswered it reports `.ready` but delivers nothing. So `.ready` proves nothing:
///    access counts as granted only when results arrive (the model also accepts its own confirmed
///    Bonjour registration as proof).
@MainActor
final class RAOPNetworkMonitor {
    /// Instance names currently advertised ("AABBCCDDEEFF@Mac mini").
    private(set) var instances: [String] = []
    private(set) var access: LocalNetworkAccess = .unknown
    private(set) var hasResults = false
    var onChange: (() -> Void)?

    private var browser: NWBrowser?
    private var startedAt = 0.0
    private static let policyDenied: Int32 = -65570   // kDNSServiceErr_PolicyDenied

    /// The first batch of results has arrived, browsing is refused, or 1.5 s have passed.
    var isSettled: Bool { hasResults || access == .denied || HostClock.now() - startedAt > 1.5 }

    func start() {
        guard browser == nil else { return }
        startedAt = HostClock.now()
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_raop._tcp", domain: "local."), using: params)
        b.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.stateChanged(state) }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { result -> String? in
                if case .service(let name, _, _, _) = result.endpoint { return name }
                return nil
            }
            MainActor.assumeIsolated { self?.resultsChanged(names) }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    private func stateChanged(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            break
        case .waiting(let error), .failed(let error):
            if case .dns(let code) = error, code == Self.policyDenied {
                setAccess(.denied)
            } else {
                Log.warn("app", "raop browse: \(error)")
            }
            if case .failed = state {
                browser?.cancel()
                browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    MainActor.assumeIsolated { self?.start() }
                }
            }
        default:
            break
        }
    }

    private func setAccess(_ a: LocalNetworkAccess) {
        guard access != a else { return }
        access = a
        Log.info("app", "local network access: \(a)")
        onChange?()
    }

    private func resultsChanged(_ names: [String]) {
        let sorted = Array(Set(names)).sorted()
        if !names.isEmpty {
            if !hasResults { Log.info("app", "raop browse: first results (\(sorted.count) speakers)") }
            hasResults = true
            setAccess(.granted)
        }
        guard sorted != instances else { return }
        instances = sorted
        onChange?()
    }

    /// "AABBCCDDEEFF@Mac mini" → ("AABBCCDDEEFF", "Mac mini").
    static func split(_ instance: String) -> (id: String, name: String) {
        guard let at = instance.firstIndex(of: "@") else { return ("", instance) }
        return (String(instance[..<at]), String(instance[instance.index(after: at)...]))
    }
}

// MARK: - Sender names

/// Turns what the receiver knows about a sender (X-Apple-Client-Name, else User-Agent, else the
/// address) into something a person recognises.
enum SenderNaming {
    struct Description: Equatable {
        var name: String
        /// Sending application, when only a User-Agent identified it ("SyncCast", "iTunes").
        var product: String?
    }

    static func isLoopback(_ address: String) -> Bool {
        address == "127.0.0.1" || address == "::1" || address.hasPrefix("::ffff:127.")
    }

    static func describe(senderName raw: String, address: String, hostName: String? = nil) -> Description {
        let loopback = isLoopback(address)
        if let product = product(fromUserAgent: raw) {
            let generic = product == "AirPlay"
            if loopback { return Description(name: generic ? "This Mac" : "\(product) on this Mac", product: product) }
            if let hostName { return Description(name: generic ? hostName : "\(product) on \(hostName)", product: product) }
            return Description(name: generic ? "AirPlay device at \(address)" : "\(product) at \(address)", product: product)
        }
        if raw == address || raw.isEmpty {
            if loopback { return Description(name: "This Mac") }
            return Description(name: hostName ?? address)
        }
        return Description(name: raw)
    }

    /// "SyncCast/1.0" → "SyncCast", "iTunes/12.8 (Macintosh; OS X 10.14)" → "iTunes",
    /// "AirPlay/550.10" → "AirPlay". nil when the string is not a User-Agent.
    static func product(fromUserAgent ua: String) -> String? {
        guard let slash = ua.firstIndex(of: "/") else { return nil }
        let name = ua[..<slash].trimmingCharacters(in: .whitespaces)
        let after = ua[ua.index(after: slash)...]
        guard !name.isEmpty, name.count <= 40, let first = after.first, first.isNumber,
              name.allSatisfy({ $0.isLetter || $0.isNumber || " ._-".contains($0) }) else { return nil }
        switch name.lowercased() {
        case "airplay", "airtunes": return "AirPlay"
        case "itunes": return "iTunes"
        case "music": return "Music"
        default: return name
        }
    }

    /// Reverse lookup of a LAN address (mDNS answers for `.local` hosts):
    /// "Alexs-iPhone.local." → "Alexs iPhone". nil after `timeout` or when nothing is known.
    nonisolated static func resolveHostName(_ address: String, timeout: Double = 2) async -> String? {
        guard !isLoopback(address) else { return nil }
        let once = OnceFlag()
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let name = lookup(address)
                if once.claim() { cont.resume(returning: name) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.claim() { cont.resume(returning: nil) }
            }
        }
    }

    private nonisolated static func lookup(_ address: String) -> String? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, nil, &hints, &info) == 0, let first = info else { return nil }
        defer { freeaddrinfo(info) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD) == 0 else {
            return nil
        }
        var name = String(cString: host)
        if name.hasSuffix(".") { name.removeLast() }
        if name.hasSuffix(".local") { name.removeLast(6) }
        guard !name.isEmpty, name != address else { return nil }
        return name.replacingOccurrences(of: "-", with: " ")
    }
}

// MARK: - Launch at login

/// `SMAppService.mainApp` (macOS 13+) registers the running bundle as a login item; it works for
/// Developer-ID / self-signed apps outside the App Store (verified with `--verify-login-item`).
@MainActor
enum LoginItem {
    enum State: Equatable {
        case unavailable(String)
        case off
        case on
        case needsApproval
    }

    static var isBundled: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    static func state() -> State {
        guard isBundled else { return .unavailable("Available when SyncCast Satellite runs as an app.") }
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        case .notRegistered, .notFound: return .off
        @unknown default: return .off
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// True when loginwindow opened us as a login item (the window then stays closed).
    static var launchedAsLoginItem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == kAEOpenApplication
            && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
