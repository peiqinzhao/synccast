import CommonCrypto
import Foundation
import Security

/// RSA / AES pieces of classic AirPlay.
///
/// Apple senders (iTunes, iOS, macOS) only talk to a receiver that (1) answers `Apple-Challenge`
/// with a PKCS#1 v1.5 signature made with the AirPort Express private key and (2) can unwrap the
/// AES session key (`rsaaeskey`, RSA-OAEP/SHA-1) with the same key. That key was extracted from
/// AirPort Express firmware long ago and is shipped by every open-source AirPlay 1 receiver
/// (shairport-sync common.c `super_secret_key`); it is included here for interoperability only.
public enum RAOPCrypto {
    static let airportExpressKeyPEM = """
    MIIEpQIBAAKCAQEA59dE8qLieItsH1WgjrcFRKj6eUWqi+bGLOX1HL3U3GhC/j0Qg90u3sG/1CUt
    wC5vOYvfDmFI6oSFXi5ELabWJmT2dKHzBJKa3k9ok+8t9ucRqMd6DZHJ2YCCLlDRKSKv6kDqnw4U
    wPdpOMXziC/AMj3Z/lUVX1G7WSHCAWKf1zNS1eLvqr+boEjXuBOitnZ/bDzPHrTOZz0Dew0uowxf
    /+sG+NCK3eQJVxqcaJ/vEHKIVd2M+5qL71yJQ+87X6oV3eaYvt3zWZYD6z5vYTcrtij2VZ9Zmni/
    UAaHqn9JdsBWLUEpVviYnhimNVvYFZeCXg/IdTQ+x4IRdiXNv5hEewIDAQABAoIBAQDl8Axy9XfW
    BLmkzkEiqoSwF0PsmVrPzH9KsnwLGH+QZlvjWd8SWYGN7u1507HvhF5N3drJoVU3O14nDY4TFQAa
    LlJ9VM35AApXaLyY1ERrN7u9ALKd2LUwYhM7Km539O4yUFYikE2nIPscEsA5ltpxOgUGCY7b7ez5
    NtD6nL1ZKauw7aNXmVAvmJTcuPxWmoktF3gDJKK2wxZuNGcJE0uFQEG4Z3BrWP7yoNuSK3dii2jm
    lpPHr0O/KnPQtzI3eguhe0TwUem/eYSdyzMyVx/YpwkzwtYL3sR5k0o9rKQLtvLzfAqdBxBurciz
    aaA/L0HIgAmOit1GJA2saMxTVPNhAoGBAPfgv1oeZxgxmotiCcMXFEQEWflzhWYTsXrhUIuz5jFu
    a39GLS99ZEErhLdrwj8rDDViRVJ5skOp9zFvlYAHs0xh92ji1E7V/ysnKBfsMrPkk5KSKPrnjndM
    oPdevWnVkgJ5jxFuNgxkOLMuG9i53B4yMvDTCRiIPMQ++N2iLDaRAoGBAO9v//mU8eVkQaoANf0Z
    oMjW8CN4xwWA2cSEIHkd9AfFkftuv8oyLDCG3ZAf0vrhrrtkrfa7ef+AUb69DNggq4mHQAYBp7L+
    k5DKzJrKuO0r+R0YbY9pZD1+/g9dVt91d6LQNepUE/yY2PP5CNoFmjedpLHMOPFdVgqDzDFxU8hL
    AoGBANDrr7xAJbqBjHVwIzQ4To9pb4BNeqDndk5Qe7fT3+/H1njGaC0/rXE0Qb7q5ySgnsCb3DvA
    cJyRM9SJ7OKlGt0FMSdJD5KG0XPIpAVNwgpXXH5MDJg09KHeh0kXo+QA6viFBi21y340NonnEfdf
    54PX4ZGS/Xac1UK+pLkBB+zRAoGAf0AY3H3qKS2lMEI4bzEFoHeK3G895pDaK3TFBVmD7fV0Zhov
    17fegFPMwOII8MisYm9ZfT2Z0s5Ro3s5rkt+nvLAdfC/PYPKzTLalpGSwomSNYJcB9HNMlmhkGzc
    1JnLYT4iyUyx6pcZBmCd8bD0iwY/FzcgNDaUmbX9+XDvRA0CgYEAkE7pIPlE71qvfJQgoA9em0gI
    LAuE4Pu13aKiJnfft7hIjbK+5kyb3TysZvoyDnb3HOKvInK7vXbKuU4ISgxB2bB3HcYzQMGsz1qJ
    2gG0N5hvJpzwwhbhXqFKA4zaaSrw622wDniAK5MlIE0tIAKKP4yxNGjoD2QYjhBGuhvkWKY=
    """

    /// PKCS#1 RSAPrivateKey (DER inside the PEM above).
    public static let privateKey: SecKey? = {
        guard let der = base64Decode(airportExpressKeyPEM) else { return nil }
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                      kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        return SecKeyCreateWithData(der as CFData, attrs as CFDictionary, nil)
    }()

    /// The matching public key (what senders hold; used by the probe's test sender).
    public static var publicKey: SecKey? { privateKey.flatMap { SecKeyCopyPublicKey($0) } }

    /// Base64 decoding that tolerates missing padding and embedded whitespace.
    public static func base64Decode(_ s: String) -> Data? {
        var t = s.filter { !$0.isWhitespace }
        while t.count % 4 != 0 { t.append("=") }
        return Data(base64Encoded: t)
    }

    /// The bytes an Apple-Response signs: challenge ‖ local IP (4 or 16 bytes) ‖ hardware address,
    /// zero-padded to 32 bytes.
    public static func challengeMessage(challenge: Data, localAddress: [UInt8], hardwareAddress: [UInt8]) -> Data {
        var buf = Data(challenge)
        buf.append(contentsOf: localAddress)
        buf.append(contentsOf: hardwareAddress)
        if buf.count < 32 { buf.append(Data(count: 32 - buf.count)) }
        return buf
    }

    /// Apple-Response header value (base64 without padding), or nil if the challenge is unusable.
    public static func appleResponse(challengeBase64: String, localAddress: [UInt8], hardwareAddress: [UInt8]) -> String? {
        guard let challenge = base64Decode(challengeBase64), challenge.count <= 16, let key = privateKey else { return nil }
        let msg = challengeMessage(challenge: challenge, localAddress: localAddress, hardwareAddress: hardwareAddress)
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(key, .rsaSignatureDigestPKCS1v15Raw, msg as CFData, &err) as Data? else {
            return nil
        }
        return sig.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// Unwraps the 16-byte AES key from the ANNOUNCE `a=rsaaeskey:` attribute.
    public static func decryptSessionKey(base64: String) -> Data? {
        guard let wrapped = base64Decode(base64), let key = privateKey else { return nil }
        var err: Unmanaged<CFError>?
        guard let plain = SecKeyCreateDecryptedData(key, .rsaEncryptionOAEPSHA1, wrapped as CFData, &err) as Data? else {
            return nil
        }
        return plain
    }
}

/// AES-128-CBC packet decryption as RAOP does it: every packet restarts from the session IV and
/// only whole 16-byte blocks are encrypted; a trailing partial block is sent in the clear.
/// One preallocated CCCryptor, reset per packet (no allocation per call).
final class AESPacketDecryptor {
    private var cryptor: CCCryptorRef?
    private var iv: [UInt8]

    init?(key: Data, iv: Data) {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else { return nil }
        self.iv = [UInt8](iv)
        let status = key.withUnsafeBytes { k in
            self.iv.withUnsafeBytes { v in
                CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                                k.baseAddress, kCCKeySizeAES128, v.baseAddress, &cryptor)
            }
        }
        guard status == kCCSuccess else { return nil }
    }

    deinit {
        if let cryptor { CCCryptorRelease(cryptor) }
    }

    /// Decrypts `count` bytes from `src` into `dst` (which must hold `count` bytes).
    func decrypt(_ src: UnsafePointer<UInt8>, count: Int, into dst: UnsafeMutablePointer<UInt8>) {
        let aesLength = count & ~0xF
        if aesLength > 0, let cryptor {
            iv.withUnsafeBytes { _ = CCCryptorReset(cryptor, $0.baseAddress) }
            var moved = 0
            CCCryptorUpdate(cryptor, src, aesLength, dst, aesLength, &moved)
        }
        if count > aesLength {
            (dst + aesLength).update(from: src + aesLength, count: count - aesLength)
        }
    }
}
