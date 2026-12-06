import Foundation
import Observation
import Security
import SyncCastCore

/// Which device the received audio plays on.
enum OutputSelection: Codable, Hashable, Sendable {
    /// Follows the system's default output as it changes.
    case systemDefault
    /// A specific device (Core Audio UID); `name` is kept for the UI while it is unplugged.
    case device(uid: String, name: String)

    var uid: String? {
        if case .device(let uid, _) = self { return uid }
        return nil
    }
}

/// Everything Satellite remembers between launches (UserDefaults; the receiver password and
/// remote-control tokens live in a `SecretStore`). The self-test and snapshots use their own suite.
@MainActor
@Observable
final class SatelliteSettings {
    @ObservationIgnored let defaults: UserDefaults

    private enum Key {
        static let customName = "speakerName"
        static let requirePassword = "requirePassword"
        static let allowTakeover = "allowTakeover"
        static let output = "output.v1"
        static let showVirtual = "showVirtualDevices"
        static let volume = "volume"
        static let syncTrimMs = "syncTrimMs"
        static let port = "port"
        static let lastBoundPort = "lastBoundPort"
        static let showInMenuBar = "showInMenuBar"
        static let remoteSender = "remote.selectedSender"
        static let lastTab = "lastTab"
    }

    /// nil = use the computer name.
    var customName: String? { didSet { defaults.set(customName, forKey: Key.customName) } }
    var requirePassword: Bool { didSet { defaults.set(requirePassword, forKey: Key.requirePassword) } }
    /// `SessionPolicy.preempt` when true; `.refuseWhileBusy` otherwise (default).
    var allowTakeover: Bool { didSet { defaults.set(allowTakeover, forKey: Key.allowTakeover) } }
    var output: OutputSelection {
        didSet { if let data = try? JSONEncoder().encode(output) { defaults.set(data, forKey: Key.output) } }
    }
    var showVirtualDevices: Bool { didSet { defaults.set(showVirtualDevices, forKey: Key.showVirtual) } }
    /// 0…1 slider position.
    var volume: Float { didSet { defaults.set(volume, forKey: Key.volume) } }
    /// Positive = this speaker plays later.
    var syncTrimMs: Int { didSet { defaults.set(syncTrimMs, forKey: Key.syncTrimMs) } }
    /// 0 = automatic (the last bound port is tried first so senders' caches stay valid).
    var port: UInt16 { didSet { defaults.set(Int(port), forKey: Key.port) } }
    var lastBoundPort: UInt16 { didSet { defaults.set(Int(lastBoundPort), forKey: Key.lastBoundPort) } }
    var showInMenuBar: Bool { didSet { defaults.set(showInMenuBar, forKey: Key.showInMenuBar) } }
    var selectedRemoteSender: String? { didSet { defaults.set(selectedRemoteSender, forKey: Key.remoteSender) } }
    var lastTab: String { didSet { defaults.set(lastTab, forKey: Key.lastTab) } }

    static let defaultVolume: Float = 0.75
    static let trimRangeMs = -1000...1000

    init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.volume: Self.defaultVolume,
            Key.showInMenuBar: true,
        ])
        let name = defaults.string(forKey: Key.customName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        customName = (name?.isEmpty ?? true) ? nil : name
        requirePassword = defaults.bool(forKey: Key.requirePassword)
        allowTakeover = defaults.bool(forKey: Key.allowTakeover)
        if let data = defaults.data(forKey: Key.output), let sel = try? JSONDecoder().decode(OutputSelection.self, from: data) {
            output = sel
        } else {
            output = .systemDefault
        }
        showVirtualDevices = defaults.bool(forKey: Key.showVirtual)
        volume = min(max(defaults.float(forKey: Key.volume), 0), 1)
        syncTrimMs = min(max(defaults.integer(forKey: Key.syncTrimMs), Self.trimRangeMs.lowerBound), Self.trimRangeMs.upperBound)
        port = UInt16(clamping: defaults.integer(forKey: Key.port))
        lastBoundPort = UInt16(clamping: defaults.integer(forKey: Key.lastBoundPort))
        showInMenuBar = defaults.bool(forKey: Key.showInMenuBar)
        selectedRemoteSender = defaults.string(forKey: Key.remoteSender)
        lastTab = defaults.string(forKey: Key.lastTab) ?? "speaker"
    }
}

// MARK: - Secrets

/// Receiver password and remote-control tokens.
@MainActor
protocol SecretStore: AnyObject {
    func secret(_ account: String) -> String?
    func setSecret(_ value: String?, for account: String)
}

@MainActor
final class InMemorySecretStore: SecretStore {
    private var values: [String: String] = [:]
    func secret(_ account: String) -> String? { values[account] }
    func setSecret(_ value: String?, for account: String) { values[account] = value }
}

/// Generic-password items in the login keychain, service `app.synccast.Satellite`.
@MainActor
final class KeychainSecretStore: SecretStore {
    let service: String
    private var cache: [String: String?] = [:]

    init(service: String = "app.synccast.Satellite") { self.service = service }

    func secret(_ account: String) -> String? {
        if let cached = cache[account] { return cached }
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let value = (status == errSecSuccess) ? (result as? Data).flatMap { String(data: $0, encoding: .utf8) } : nil
        cache[account] = .some(value)
        return value
    }

    func setSecret(_ value: String?, for account: String) {
        cache[account] = .some(value)
        SecItemDelete(baseQuery(account) as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = baseQuery(account)
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrLabel as String] = "SyncCast Satellite"
        let status = SecItemAdd(add as CFDictionary, nil)
        if status != errSecSuccess { Log.warn("app", "keychain: could not store \(account) (\(status))") }
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
}

enum SecretAccount {
    static let receiverPassword = "receiver-password"
    static func remoteToken(_ senderID: String) -> String { "remote-token.\(senderID)" }
}
