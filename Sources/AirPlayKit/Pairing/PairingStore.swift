import CryptoKit
import Foundation
import SyncCastCore

/// Which credential an AirPlay 2 receiver asked for when `start` threw
/// `SinkError.authenticationRequired`.
public enum AirPlayCredentialKind: String, Sendable, Codable {
    /// The receiver's configured password (typed once; may be remembered).
    case password
    /// A one-time code the receiver shows on its own screen / TV while this sender waits.
    case onScreenCode
}

/// This sender's long-term pairing identity (one per installation): what AirPlay 2 receivers
/// remember after a one-time pairing.
public struct AirPlayPairingIdentity: Codable, Sendable, Equatable {
    /// Pairing identifier sent to receivers (a UUID string).
    public let identifier: String
    /// Ed25519 private key, raw 32 bytes.
    public let privateKey: Data
    /// Six random bytes presented as this sender's `deviceID` / `macAddress` in SETUP.
    public let deviceID: Data

    public init(identifier: String, privateKey: Data, deviceID: Data) {
        self.identifier = identifier
        self.privateKey = privateKey
        self.deviceID = deviceID
    }

    public static func generate() -> AirPlayPairingIdentity {
        var id = Net.randomBytes(6)
        id[0] = (id[0] & 0xFE) | 0x02       // locally administered, unicast
        return AirPlayPairingIdentity(identifier: UUID().uuidString,
                                      privateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
                                      deviceID: Data(id))
    }

    var signingKey: Curve25519.Signing.PrivateKey {
        get throws { try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey) }
    }

    /// "AA:BB:CC:DD:EE:FF"
    var deviceIDString: String { deviceID.map { String(format: "%02X", $0) }.joined(separator: ":") }
}

/// What this sender remembers about one receiver after pair-setup.
public struct AirPlayPairedReceiver: Codable, Sendable, Equatable {
    /// `AirPlayDevice.id` (12 hex digits).
    public let deviceID: String
    /// The receiver's pairing identifier (from pair-setup M6).
    public let pairingIdentifier: Data
    /// The receiver's Ed25519 long-term public key (32 bytes).
    public let publicKey: Data
    public let pairedAt: Date

    public init(deviceID: String, pairingIdentifier: Data, publicKey: Data, pairedAt: Date = Date()) {
        self.deviceID = deviceID
        self.pairingIdentifier = pairingIdentifier
        self.publicKey = publicKey
        self.pairedAt = pairedAt
    }
}

/// Persistence of pairing material. The default keeps a 0600 JSON file; the app may substitute
/// a Keychain-backed store (`AirPlaySink.defaultPairingStore = …`). Implementations must be
/// thread-safe.
public protocol AirPlayPairingStore: AnyObject {
    /// This sender's identity, created and saved on first use.
    func identity() throws -> AirPlayPairingIdentity
    func receiver(deviceID: String) -> AirPlayPairedReceiver?
    func save(receiver: AirPlayPairedReceiver) throws
    func removeReceiver(deviceID: String) throws
    /// Every receiver paired so far.
    func allReceivers() -> [AirPlayPairedReceiver]
}

/// JSON file, mode 0600, default `~/Library/Application Support/SyncCast/airplay-pairings.json`.
public final class AirPlayFilePairingStore: AirPlayPairingStore, @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    private struct Contents: Codable {
        var identity: AirPlayPairingIdentity?
        var receivers: [String: AirPlayPairedReceiver] = [:]
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SyncCast/airplay-pairings.json")
    }

    public init(url: URL = AirPlayFilePairingStore.defaultURL) {
        self.url = url
    }

    private func load() -> Contents {
        guard let data = try? Data(contentsOf: url) else { return Contents() }
        return (try? JSONDecoder().decode(Contents.self, from: data)) ?? Contents()
    }

    private func write(_ c: Contents) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(c)
        // Write to a 0600 temp file and rename, so the key material is never world-readable.
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw AirPlayError.protocolError("cannot write \(tmp.path)")
        }
        if rename(tmp.path, url.path) != 0 {
            let e = errnoString()
            unlink(tmp.path)
            throw AirPlayError.protocolError("cannot save pairing file: \(e)")
        }
        chmod(url.path, 0o600)
    }

    public func identity() throws -> AirPlayPairingIdentity {
        lock.lock(); defer { lock.unlock() }
        var c = load()
        if let id = c.identity { return id }
        let id = AirPlayPairingIdentity.generate()
        c.identity = id
        try write(c)
        Log.info("airplay", "created this sender's AirPlay pairing identity \(id.identifier) in \(url.path)")
        return id
    }

    public func receiver(deviceID: String) -> AirPlayPairedReceiver? {
        lock.lock(); defer { lock.unlock() }
        return load().receivers[deviceID]
    }

    public func save(receiver: AirPlayPairedReceiver) throws {
        lock.lock(); defer { lock.unlock() }
        var c = load()
        c.receivers[receiver.deviceID] = receiver
        try write(c)
    }

    public func removeReceiver(deviceID: String) throws {
        lock.lock(); defer { lock.unlock() }
        var c = load()
        guard c.receivers.removeValue(forKey: deviceID) != nil else { return }
        try write(c)
    }

    public func allReceivers() -> [AirPlayPairedReceiver] {
        lock.lock(); defer { lock.unlock() }
        return Array(load().receivers.values)
    }
}

/// In-memory store (tests, previews).
public final class AirPlayMemoryPairingStore: AirPlayPairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private var id: AirPlayPairingIdentity?
    private var receivers: [String: AirPlayPairedReceiver] = [:]

    public init(identity: AirPlayPairingIdentity? = nil) { id = identity }

    public func identity() throws -> AirPlayPairingIdentity {
        lock.lock(); defer { lock.unlock() }
        if let id { return id }
        let n = AirPlayPairingIdentity.generate()
        id = n
        return n
    }

    public func receiver(deviceID: String) -> AirPlayPairedReceiver? {
        lock.lock(); defer { lock.unlock() }
        return receivers[deviceID]
    }

    public func save(receiver: AirPlayPairedReceiver) throws {
        lock.lock(); defer { lock.unlock() }
        receivers[receiver.deviceID] = receiver
    }

    public func removeReceiver(deviceID: String) throws {
        lock.lock(); defer { lock.unlock() }
        receivers[deviceID] = nil
    }

    public func allReceivers() -> [AirPlayPairedReceiver] {
        lock.lock(); defer { lock.unlock() }
        return Array(receivers.values)
    }
}
