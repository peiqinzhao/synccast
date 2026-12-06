import Foundation
import Security
import SyncCastCore

/// Speaker passwords. Remembered ones go to the Keychain; the rest live for the session only.
@MainActor
protocol PasswordStore: AnyObject {
    func password(for speakerID: String) -> String?
    func setPassword(_ password: String, for speakerID: String, remember: Bool)
    func removePassword(for speakerID: String)
    func removeAll()
}

@MainActor
final class InMemoryPasswordStore: PasswordStore {
    private var values: [String: String] = [:]
    func password(for speakerID: String) -> String? { values[speakerID] }
    func setPassword(_ password: String, for speakerID: String, remember: Bool) { values[speakerID] = password }
    func removePassword(for speakerID: String) { values[speakerID] = nil }
    func removeAll() { values.removeAll() }
}

@MainActor
final class KeychainPasswordStore: PasswordStore {
    private let service = "app.synccast.SyncCast.speaker-password"
    private var session: [String: String] = [:]

    func password(for speakerID: String) -> String? {
        if let p = session[speakerID] { return p }
        var query = baseQuery(speakerID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let p = String(data: data, encoding: .utf8) else { return nil }
        session[speakerID] = p
        return p
    }

    func setPassword(_ password: String, for speakerID: String, remember: Bool) {
        session[speakerID] = password
        guard remember else { return }
        SecItemDelete(baseQuery(speakerID) as CFDictionary)
        var add = baseQuery(speakerID)
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrLabel as String] = "SyncCast speaker password"
        let status = SecItemAdd(add as CFDictionary, nil)
        if status != errSecSuccess { Log.warn("app", "keychain: could not store speaker password (\(status))") }
    }

    func removePassword(for speakerID: String) {
        session[speakerID] = nil
        SecItemDelete(baseQuery(speakerID) as CFDictionary)
    }

    func removeAll() {
        session.removeAll()
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
}
