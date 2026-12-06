import CommonCrypto
import Foundation
import Security

/// The classic AirPlay ("AirPort Express") RSA scheme used for `et=1` receivers:
/// the sender picks a random AES-128 key + IV, wraps the key with RSA-OAEP(SHA-1) under the
/// well-known AirPort Express public key, and encrypts each audio payload with AES-CBC.
enum RAOPCrypto {
    /// PKCS#1 RSAPublicKey (DER) of the AirPort Express key (2048-bit modulus, e = 65537).
    /// Public knowledge; every classic receiver that supports `et=1` holds the private half.
    static let airportPublicKeyDER = """
    MIIBCgKCAQEA59dE8qLieItsH1WgjrcFRKj6eUWqi+bGLOX1HL3U3GhC/j0Qg90u3sG/1CUtwC5vOYvfDmFI6oSFXi5ELabWJmT2dKHz\
    BJKa3k9ok+8t9ucRqMd6DZHJ2YCCLlDRKSKv6kDqnw4UwPdpOMXziC/AMj3Z/lUVX1G7WSHCAWKf1zNS1eLvqr+boEjXuBOitnZ/bDzP\
    HrTOZz0Dew0uowxf/+sG+NCK3eQJVxqcaJ/vEHKIVd2M+5qL71yJQ+87X6oV3eaYvt3zWZYD6z5vYTcrtij2VZ9Zmni/UAaHqn9JdsBW\
    LUEpVviYnhimNVvYFZeCXg/IdTQ+x4IRdiXNv5hEewIDAQAB
    """

    static func publicKey() throws -> SecKey {
        guard let der = Data(base64Encoded: airportPublicKeyDER) else {
            throw AirPlayError.protocolError("bad embedded RSA key")
        }
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 2048,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, &error) else {
            throw AirPlayError.protocolError("RSA key: \(error?.takeRetainedValue().localizedDescription ?? "?")")
        }
        return key
    }

    /// RSA-OAEP(SHA-1) wrap of the session AES key (the SDP `a=rsaaeskey`).
    static func wrapAESKey(_ aesKey: [UInt8]) throws -> [UInt8] {
        let key = try publicKey()
        var error: Unmanaged<CFError>?
        guard let out = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, Data(aesKey) as CFData, &error) else {
            throw AirPlayError.protocolError("RSA wrap: \(error?.takeRetainedValue().localizedDescription ?? "?")")
        }
        return Array(out as Data)
    }

    /// Checks an `Apple-Response`: the receiver signs (challenge ‖ its IP ‖ its hardware address),
    /// zero-padded to 32 bytes, with PKCS#1 v1.5 type-1 padding under the AirPort private key.
    static func verifyAppleResponse(_ responseB64: String, challenge: [UInt8], receiverIP: [UInt8],
                                    receiverHardwareAddress: [UInt8]) -> Bool {
        guard let sig = [UInt8](base64Lenient: responseB64), let key = try? publicKey() else { return false }
        var message = challenge + receiverIP + receiverHardwareAddress
        if message.count < 32 { message += [UInt8](repeating: 0, count: 32 - message.count) }
        var error: Unmanaged<CFError>?
        return SecKeyVerifySignature(key, .rsaSignatureDigestPKCS1v15Raw, Data(message) as CFData,
                                     Data(sig) as CFData, &error)
    }
}

/// Encrypts audio payloads in place. Stage two adds a ChaCha20-Poly1305 implementation.
protocol AudioPayloadCipher: AnyObject {
    /// Bytes the cipher may append (authentication tag, nonce). The packet buffer leaves room.
    var overhead: Int { get }
    /// Encrypts `count` payload bytes at `payload` in place; returns the new payload length.
    /// `header` is the 12-byte RTP header (AEAD ciphers authenticate part of it).
    func encrypt(payload: UnsafeMutablePointer<UInt8>, count: Int, header: UnsafePointer<UInt8>) -> Int
}

/// RAOP `et=1`: AES-128-CBC over the whole 16-byte blocks of each payload, IV reset per packet,
/// trailing partial block left in the clear (as AirPort Express / iTunes do).
final class AESCBCPayloadCipher: AudioPayloadCipher {
    let key: [UInt8]
    let iv: [UInt8]
    private var cryptor: CCCryptorRef?

    init(key: [UInt8], iv: [UInt8]) throws {
        self.key = key
        self.iv = iv
        let status = key.withUnsafeBytes { k in
            iv.withUnsafeBytes { v in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCBC), CCAlgorithm(kCCAlgorithmAES),
                                        CCPadding(ccNoPadding), v.baseAddress, k.baseAddress, key.count,
                                        nil, 0, 0, CCModeOptions(0), &cryptor)
            }
        }
        guard status == kCCSuccess, cryptor != nil else {
            throw AirPlayError.protocolError("AES init failed (\(status))")
        }
    }

    deinit { if let cryptor { CCCryptorRelease(cryptor) } }

    var overhead: Int { 0 }

    func encrypt(payload: UnsafeMutablePointer<UInt8>, count: Int, header: UnsafePointer<UInt8>) -> Int {
        let blocks = count / 16 * 16
        guard blocks > 0, let cryptor else { return count }
        _ = iv.withUnsafeBytes { CCCryptorReset(cryptor, $0.baseAddress) }
        var moved = 0
        _ = CCCryptorUpdate(cryptor, payload, blocks, payload, blocks, &moved)
        return count
    }
}
