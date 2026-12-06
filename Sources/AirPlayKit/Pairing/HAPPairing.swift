import CryptoKit
import Foundation

// HomeKit-style pairing as AirPlay 2 receivers use it (HAP specification, "Pair Setup" and
// "Pair Verify"; standard SRP-6a, Ed25519, X25519, HKDF-SHA-512, ChaCha20-Poly1305):
//
//  pair-setup  M1 → (state 1, method 0[, flags = transient])      ← M2 (salt, B)
//              M3 → (A, M1 proof)                                  ← M4 (M2 proof)
//     transient pairing stops here: control keys come from the SRP session key K.
//              M5 → encrypted { our id, our Ed25519 key, signature } ← M6 { their id, key, signature }
//  pair-verify M1 → (X25519 ephemeral)                             ← M2 (theirs, encrypted { id, signature })
//              M3 → encrypted { our id, signature }                ← M4
//     control keys come from the X25519 shared secret.

enum HAPPairingError: Error, CustomStringConvertible, Equatable {
    /// The receiver answered a pairing step with a TLV error.
    case receiver(step: String, code: UInt8, retryDelay: Int?)
    case badProof
    case badSignature(String)
    case malformed(String)

    var description: String {
        switch self {
        case .receiver(let step, let code, let delay):
            let name = TLV8.ErrorCode(rawValue: code)?.description ?? "code \(code)"
            return "receiver refused \(step): \(name)" + (delay.map { ", retry in \($0) s" } ?? "")
        case .badProof: return "receiver's SRP proof did not verify"
        case .badSignature(let s): return "signature check failed: \(s)"
        case .malformed(let s): return "malformed pairing message: \(s)"
        }
    }
}

enum HAPKeys {
    static func derive(_ secret: [UInt8], salt: String, info: String, count: Int = 32) -> [UInt8] {
        let key = HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Array(salt.utf8),
                                         info: Array(info.utf8), outputByteCount: count)
        return key.withUnsafeBytes { Array($0) }
    }

    /// 12-byte nonce for the pairing messages: four zero bytes, then e.g. "PS-Msg05".
    static func messageNonce(_ label: String) -> [UInt8] { [0, 0, 0, 0] + Array(label.utf8) }

    static func seal(_ plaintext: [UInt8], key: [UInt8], nonce: [UInt8]) throws -> [UInt8] {
        let box = try ChaChaPoly.seal(plaintext, using: SymmetricKey(data: key), nonce: ChaChaPoly.Nonce(data: nonce))
        return Array(box.ciphertext) + Array(box.tag)
    }

    static func open(_ data: [UInt8], key: [UInt8], nonce: [UInt8]) throws -> [UInt8] {
        guard data.count >= 16 else { throw HAPPairingError.malformed("encrypted data too short") }
        let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: nonce), ciphertext: data.dropLast(16),
                                           tag: data.suffix(16))
        do {
            return Array(try ChaChaPoly.open(box, using: SymmetricKey(data: key)))
        } catch {
            throw HAPPairingError.malformed("authentication tag mismatch")
        }
    }

    /// Throws the receiver's TLV error, if the message carries one.
    static func checkError(_ tlv: TLV8, step: String) throws {
        if let code = tlv[.error]?.first {
            let delay = tlv[.retryDelay].map { $0.reversed().reduce(0) { $0 << 8 | Int($1) } }
            throw HAPPairingError.receiver(step: step, code: code, retryDelay: delay)
        }
    }
}

/// Client side of pair-setup.
struct HAPPairSetupClient {
    let transient: Bool
    private var srp: SRPClient
    private(set) var sessionKey: [UInt8] = []     // SRP K (64 bytes)
    private var encryptKey: [UInt8] = []

    init(code: String, transient: Bool) {
        self.transient = transient
        srp = SRPClient(params: SRPParameters(password: code))
    }

    func m1() -> [UInt8] {
        var t = TLV8()
        t.append(.state, byte: 1)
        t.append(.method, byte: 0)
        if transient { t.append(.flags, byte: 0x10) }
        return t.encoded()
    }

    /// M2 → M3. `.ambiguousEncoding` (SRPError) means: send M1 again for fresh values.
    mutating func m3(fromM2 body: [UInt8]) throws -> [UInt8] {
        guard let t = TLV8.decode(body) else { throw HAPPairingError.malformed("M2 not TLV8") }
        try HAPKeys.checkError(t, step: "pair-setup M2")
        guard t.state == 2, let salt = t[.salt], let b = t[.publicKey] else {
            throw HAPPairingError.malformed("M2 without salt / public key")
        }
        let proof = try srp.respond(salt: salt, serverPublicKey: b)
        var out = TLV8()
        out.append(.state, byte: 3)
        out.append(.publicKey, srp.publicKey)
        out.append(.proof, proof)
        return out.encoded()
    }

    mutating func verifyM4(_ body: [UInt8]) throws {
        guard let t = TLV8.decode(body) else { throw HAPPairingError.malformed("M4 not TLV8") }
        try HAPKeys.checkError(t, step: "pair-setup M4")
        guard t.state == 4, let proof = t[.proof] else { throw HAPPairingError.malformed("M4 without proof") }
        guard srp.verifyServerProof(proof) else { throw HAPPairingError.badProof }
        sessionKey = srp.K
        encryptKey = HAPKeys.derive(sessionKey, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
    }

    func m5(identity: AirPlayPairingIdentity) throws -> [UInt8] {
        let key = try identity.signingKey
        let x = HAPKeys.derive(sessionKey, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info")
        let id = Array(identity.identifier.utf8)
        let ltpk = Array(key.publicKey.rawRepresentation)
        let signature = Array(try key.signature(for: x + id + ltpk))
        let sub = TLV8([(.identifier, id), (.publicKey, ltpk), (.signature, signature)])
        var t = TLV8()
        t.append(.state, byte: 5)
        t.append(.encryptedData, try HAPKeys.seal(sub.encoded(), key: encryptKey, nonce: HAPKeys.messageNonce("PS-Msg05")))
        return t.encoded()
    }

    /// M6 → the receiver's long-term identity (signature verified).
    func verifyM6(_ body: [UInt8], deviceID: String) throws -> AirPlayPairedReceiver {
        guard let t = TLV8.decode(body) else { throw HAPPairingError.malformed("M6 not TLV8") }
        try HAPKeys.checkError(t, step: "pair-setup M6")
        guard t.state == 6, let enc = t[.encryptedData] else { throw HAPPairingError.malformed("M6 without encrypted data") }
        let plain = try HAPKeys.open(enc, key: encryptKey, nonce: HAPKeys.messageNonce("PS-Msg06"))
        guard let sub = TLV8.decode(plain), let id = sub[.identifier], let ltpk = sub[.publicKey], let sig = sub[.signature] else {
            throw HAPPairingError.malformed("M6 sub-TLV incomplete")
        }
        let x = HAPKeys.derive(sessionKey, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info")
        guard ltpk.count == 32, let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: ltpk),
              pub.isValidSignature(sig, for: x + id + ltpk) else {
            throw HAPPairingError.badSignature("receiver's pair-setup M6 signature")
        }
        return AirPlayPairedReceiver(deviceID: deviceID, pairingIdentifier: Data(id), publicKey: Data(ltpk))
    }
}

/// Client side of pair-verify.
struct HAPPairVerifyClient {
    private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private(set) var sharedSecret: [UInt8] = []

    func m1() -> [UInt8] {
        var t = TLV8()
        t.append(.state, byte: 1)
        t.append(.publicKey, Array(ephemeral.publicKey.rawRepresentation))
        return t.encoded()
    }

    mutating func m3(fromM2 body: [UInt8], identity: AirPlayPairingIdentity, receiver: AirPlayPairedReceiver) throws -> [UInt8] {
        guard let t = TLV8.decode(body) else { throw HAPPairingError.malformed("verify M2 not TLV8") }
        try HAPKeys.checkError(t, step: "pair-verify M2")
        guard t.state == 2, let theirPub = t[.publicKey], theirPub.count == 32, let enc = t[.encryptedData] else {
            throw HAPPairingError.malformed("verify M2 incomplete")
        }
        let theirKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirPub)
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: theirKey).withUnsafeBytes { Array($0) }
        let key = HAPKeys.derive(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
        let plain = try HAPKeys.open(enc, key: key, nonce: HAPKeys.messageNonce("PV-Msg02"))
        guard let sub = TLV8.decode(plain), let id = sub[.identifier], let sig = sub[.signature] else {
            throw HAPPairingError.malformed("verify M2 sub-TLV incomplete")
        }
        guard Data(id) == receiver.pairingIdentifier else {
            throw HAPPairingError.badSignature("receiver identifier \(String(decoding: id, as: UTF8.self)) is not the paired one")
        }
        let ours = Array(ephemeral.publicKey.rawRepresentation)
        guard let ltpk = try? Curve25519.Signing.PublicKey(rawRepresentation: receiver.publicKey),
              ltpk.isValidSignature(sig, for: theirPub + id + ours) else {
            throw HAPPairingError.badSignature("receiver's pair-verify signature")
        }
        sharedSecret = shared
        let myID = Array(identity.identifier.utf8)
        let mySig = Array(try identity.signingKey.signature(for: ours + myID + theirPub))
        let reply = TLV8([(.identifier, myID), (.signature, mySig)])
        var out = TLV8()
        out.append(.state, byte: 3)
        out.append(.encryptedData, try HAPKeys.seal(reply.encoded(), key: key, nonce: HAPKeys.messageNonce("PV-Msg03")))
        return out.encoded()
    }

    func verifyM4(_ body: [UInt8]) throws {
        guard let t = TLV8.decode(body) else { throw HAPPairingError.malformed("verify M4 not TLV8") }
        try HAPKeys.checkError(t, step: "pair-verify M4")
        guard t.state == 4 else { throw HAPPairingError.malformed("verify M4 state \(t.state.map(String.init) ?? "-")") }
    }
}
