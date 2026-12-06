import CryptoKit
import Foundation
import Security

/// A remote that holds a token for this sender (for the host's "Paired devices" list).
public struct PairedRemote: Identifiable, Equatable, Sendable {
    public var id: String
    /// Label the remote sent when pairing ("iPhone · Safari", "Office Mac").
    public var name: String
    public var pairedAt: Date
    /// Last time the remote presented its token (updated at most hourly).
    public var lastSeen: Date
}

enum Secure {
    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return bytes
    }

    static func base64url(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Compares equal-length byte strings without data-dependent early exit.
    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    /// Uniformly distributed decimal code (rejection sampling avoids modulo bias).
    static func numericCode(digits: Int) -> String {
        var out = ""
        while out.count < digits {
            for b in randomBytes(digits * 2) where b < 250 && out.count < digits {
                out.append(Character(String(b % 10)))
            }
        }
        return out
    }

    static func sha256(_ s: String) -> [UInt8] { Array(SHA256.hash(data: Data(s.utf8))) }
}

/// Server identity + hashed tokens. Confined to the server queue.
final class CredentialStore {
    private struct StoredToken: Codable {
        var id: String
        var name: String
        var hash: Data
        var pairedAt: Date
        var lastSeen: Date
    }

    private struct Persisted: Codable {
        var version: Int
        var serverID: String
        var tokens: [StoredToken]
    }

    static let tokenPrefix = "sc1."

    private let storage: ControlCredentialStorage
    private let maxTokens: Int
    private(set) var serverID: String
    private var tokens: [StoredToken]

    init(storage: ControlCredentialStorage, maxTokens: Int) {
        self.storage = storage
        self.maxTokens = maxTokens
        if let data = storage.load(), let p = try? JSONDecoder().decode(Persisted.self, from: data), p.version == 1,
           !p.serverID.isEmpty {
            serverID = p.serverID
            tokens = p.tokens.filter { $0.hash.count == 32 }
        } else {
            serverID = Secure.base64url(Secure.randomBytes(12))
            tokens = []
            persist()
        }
    }

    var pairedRemotes: [PairedRemote] {
        tokens.map { PairedRemote(id: $0.id, name: $0.name, pairedAt: $0.pairedAt, lastSeen: $0.lastSeen) }
    }

    /// Creates a token, stores its hash, returns the token (shown to the remote exactly once).
    func issueToken(name: String) -> (token: String, id: String) {
        let token = CredentialStore.tokenPrefix + Secure.base64url(Secure.randomBytes(32))
        let now = Date()
        let record = StoredToken(id: Secure.base64url(Secure.randomBytes(9)), name: name,
                                 hash: Data(Secure.sha256(token)), pairedAt: now, lastSeen: now)
        tokens.append(record)
        if tokens.count > maxTokens {
            tokens.sort { $0.lastSeen > $1.lastSeen }
            tokens.removeLast(tokens.count - maxTokens)
        }
        persist()
        return (token, record.id)
    }

    /// Returns the id of the remote owning `presented`, if any. Hashes the candidate once and compares
    /// it against every stored hash in constant time (no early exit, no length-dependent branches on
    /// secret data).
    func validate(_ presented: String) -> String? {
        guard presented.utf8.count >= 16, presented.utf8.count <= 128 else { return nil }
        let candidate = Secure.sha256(presented)
        var match: Int = -1
        for (i, t) in tokens.enumerated() {
            if Secure.constantTimeEqual(candidate, Array(t.hash)) { match = i }
        }
        guard match >= 0 else { return nil }
        let id = tokens[match].id
        if Date().timeIntervalSince(tokens[match].lastSeen) > 3600 {
            tokens[match].lastSeen = Date()
            persist()
        }
        return id
    }

    func name(of id: String) -> String? { tokens.first { $0.id == id }?.name }

    @discardableResult
    func revoke(id: String) -> Bool {
        let before = tokens.count
        tokens.removeAll { $0.id == id }
        if tokens.count != before { persist(); return true }
        return false
    }

    func revokeAll() {
        tokens.removeAll()
        persist()
    }

    private func persist() {
        let p = Persisted(version: 1, serverID: serverID, tokens: tokens)
        if let data = try? JSONEncoder().encode(p) { storage.save(data) }
    }
}

/// Pairing secrets and brute-force protection. Confined to the server queue.
///
/// Two ways to pair: the 6-digit `code` (typed by a person) and the 128-bit `ticket` (embedded in
/// the web-remote URL / QR code). Both are single-use: a successful pairing replaces them. Wrong
/// attempts (either kind) count towards a global lockout — `freeAttempts` free, then
/// `baseLockout` doubling up to `maxLockout` — so a LAN attacker gets roughly 100 code guesses a
/// day against a 10⁶ space. A valid ticket is accepted even during a lockout (it cannot be guessed),
/// so an attacker spamming wrong codes cannot stop QR pairing.
struct PairingGate {
    enum Outcome: Equatable {
        case success
        case invalid
        case locked(retryAfter: Int)
        case closed
    }

    private(set) var code: String
    private(set) var ticket: String
    private(set) var failures = 0
    private var failuresForCode = 0
    private(set) var lockedUntil: Double = 0
    let limits: ControlServerLimits

    init(limits: ControlServerLimits) {
        self.limits = limits
        code = Secure.numericCode(digits: 6)
        ticket = Secure.base64url(Secure.randomBytes(16))
    }

    mutating func regenerate(resetThrottle: Bool) {
        code = Secure.numericCode(digits: 6)
        ticket = Secure.base64url(Secure.randomBytes(16))
        failuresForCode = 0
        if resetThrottle { failures = 0; lockedUntil = 0 }
    }

    /// Returns the outcome; on `.success` the caller issues a token. `rotated` reports whether the
    /// public code/ticket changed (so the host UI refreshes).
    mutating func attempt(code presentedCode: String?, ticket presentedTicket: String?, open: Bool,
                          now: Double) -> (Outcome, rotated: Bool) {
        guard open else { return (.closed, false) }
        if let t = presentedTicket, !t.isEmpty {
            if t.utf8.count <= 64, Secure.constantTimeEqual(Array(t.utf8), Array(ticket.utf8)) {
                regenerate(resetThrottle: true)
                return (.success, true)
            }
            if now < lockedUntil { return (.locked(retryAfter: Int((lockedUntil - now).rounded(.up))), false) }
            return registerFailure(now: now)
        }
        if now < lockedUntil { return (.locked(retryAfter: Int((lockedUntil - now).rounded(.up))), false) }
        let digits = (presentedCode ?? "").filter { !$0.isWhitespace && $0 != "-" }
        if digits.utf8.count == 6, digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
           Secure.constantTimeEqual(Array(digits.utf8), Array(code.utf8)) {
            regenerate(resetThrottle: true)
            return (.success, true)
        }
        return registerFailure(now: now)
    }

    private mutating func registerFailure(now: Double) -> (Outcome, rotated: Bool) {
        failures += 1
        failuresForCode += 1
        var rotated = false
        if failuresForCode >= limits.pairingMaxFailuresPerCode {
            regenerate(resetThrottle: false)
            rotated = true
        }
        let over = failures - limits.pairingFreeAttempts
        if over >= 0 {
            let lock = min(limits.pairingBaseLockout * pow(2, Double(min(over, 20))), limits.pairingMaxLockout)
            lockedUntil = now + lock
        }
        return (.invalid, rotated)
    }
}
