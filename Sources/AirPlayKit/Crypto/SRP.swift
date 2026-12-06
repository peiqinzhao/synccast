import CryptoKit
import Foundation

// SRP-6a (RFC 2945 / RFC 5054) as used by HomeKit-style pair-setup: 3072-bit group, g = 5,
// SHA-512, username "Pair-Setup", password = the PIN / on-screen code / speaker password.
//
//   k = H(N | PAD(g))        u = H(PAD(A) | PAD(B))        x = H(s | H(I ":" P))
//   client: A = g^a,  S = (B − k·g^x)^(a + u·x)          server: B = k·v + g^b,  S = (A·v^u)^b
//   K = H(S)    M1 = H(H(N) xor H(g) | H(I) | s | A | B | K)    M2 = H(A | M1 | K)
//
// Peers disagree on whether S, s, A and B are hashed minimal-length or padded inside K / M1 / M2
// (the open-source clients use minimal encodings, the spec is silent). When any of them has a
// leading zero byte the encodings differ, so the client reports the exchange as `ambiguous`
// and the caller restarts with fresh values instead of risking a failed proof — a failed proof
// counts against the receiver's attempt limit.

struct SRPGroup {
    let N: BigUInt
    let g: BigUInt
    let modulus: MontgomeryModulus
    var byteCount: Int { (N.bitWidth + 7) / 8 }

    init(primeHex: String, generator: UInt64) {
        N = BigUInt(hex: primeHex)!
        g = BigUInt(generator)
        modulus = MontgomeryModulus(N)
    }

    static let rfc5054_3072 = SRPGroup(primeHex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A0879\
        8E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B\
        0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA4836\
        1C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804\
        F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6\
        955817183995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64\
        ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D226\
        1AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E2\
        08E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
        """, generator: 5)

    /// RFC 5054 Appendix A 1024-bit group (only for the RFC's published test vectors).
    static let rfc5054_1024 = SRPGroup(primeHex: """
        EEAF0AB9ADB38DD69C33F80AFA8FC5E86072618775FF3C0B9EA2314C9C256576D674DF7496EA81D3383B4813\
        D692C6E0E0D5D8E250B98BE48E495C1D6089DAD15DC7D7B46154D6B6CE8EF4AD69B15D4982559B297BCF1885\
        C529F566660E57EC68EDBC3C05726CC02FD4CBF4976EAA9AFD5138FE8376435B9FC61D2FC0EB06E3
        """, generator: 2)
}

enum SRPHash {
    case sha1, sha512

    func callAsFunction(_ parts: [UInt8]...) -> [UInt8] { hash(parts) }

    func hash(_ parts: [[UInt8]]) -> [UInt8] {
        switch self {
        case .sha1:
            var h = Insecure.SHA1()
            for p in parts { h.update(data: p) }
            return Array(h.finalize())
        case .sha512:
            var h = SHA512()
            for p in parts { h.update(data: p) }
            return Array(h.finalize())
        }
    }
}

enum SRPError: Error, CustomStringConvertible {
    case badServerKey
    case badClientKey
    case ambiguousEncoding
    var description: String {
        switch self {
        case .badServerKey: return "SRP: invalid server public key"
        case .badClientKey: return "SRP: invalid client public key"
        case .ambiguousEncoding: return "SRP: value with a leading zero byte (encoding ambiguous)"
        }
    }
}

/// Values shared by both SRP roles.
struct SRPParameters {
    let group: SRPGroup
    let hash: SRPHash
    let username: [UInt8]
    let password: [UInt8]

    init(group: SRPGroup = .rfc5054_3072, hash: SRPHash = .sha512, username: String = "Pair-Setup", password: String) {
        self.group = group
        self.hash = hash
        self.username = Array(username.utf8)
        self.password = Array(password.utf8)
    }

    var k: BigUInt { BigUInt(bigEndian: hash(group.N.bigEndianBytes(), group.g.bigEndianBytes(length: group.byteCount))) }

    func x(salt: [UInt8]) -> BigUInt {
        BigUInt(bigEndian: hash(salt, hash(username, [0x3A], password)))
    }

    func u(A: BigUInt, B: BigUInt) -> BigUInt {
        BigUInt(bigEndian: hash(A.bigEndianBytes(length: group.byteCount), B.bigEndianBytes(length: group.byteCount)))
    }

    func clientProof(salt: [UInt8], A: BigUInt, B: BigUInt, K: [UInt8]) -> [UInt8] {
        let hN = hash(group.N.bigEndianBytes()), hg = hash(group.g.bigEndianBytes())
        let xor = zip(hN, hg).map { $0 ^ $1 }
        return hash(xor, hash(username), salt, A.bigEndianBytes(), B.bigEndianBytes(), K)
    }

    func serverProof(A: BigUInt, M1: [UInt8], K: [UInt8]) -> [UInt8] {
        hash(A.bigEndianBytes(), M1, K)
    }

    /// True when `bytes` (as sent on the wire, `width` bytes wide) starts with a zero byte or is
    /// shorter than `width`: minimal and padded encodings would then differ.
    static func hasLeadingZero(_ bytes: [UInt8], width: Int) -> Bool {
        bytes.count < width || bytes.first == 0
    }
}

/// Client side (the sender).
struct SRPClient {
    let params: SRPParameters
    let a: BigUInt
    let A: BigUInt
    private(set) var K: [UInt8] = []
    private(set) var M1: [UInt8] = []
    private(set) var S = BigUInt()

    /// `privateKey`: test vectors only; otherwise 32 random bytes, re-drawn until A has no
    /// leading zero byte.
    init(params: SRPParameters, privateKey: [UInt8]? = nil) {
        self.params = params
        let g = params.group
        if let privateKey {
            a = BigUInt(bigEndian: privateKey)
            A = g.modulus.pow(g.g, a)
        } else {
            var aa: BigUInt, AA: BigUInt
            repeat {
                aa = BigUInt(bigEndian: Net.randomBytes(32))
                AA = g.modulus.pow(g.g, aa)
            } while AA.bigEndianBytes().count < g.byteCount
            a = aa; A = AA
        }
    }

    /// A as sent (group width).
    var publicKey: [UInt8] { A.bigEndianBytes(length: params.group.byteCount) }

    /// Processes the server's salt and B; returns M1. Throws `.ambiguousEncoding` when the
    /// exchange should be restarted (see the file comment) — before anything is sent.
    mutating func respond(salt: [UInt8], serverPublicKey: [UInt8], allowAmbiguous: Bool = false) throws -> [UInt8] {
        let g = params.group
        let B = BigUInt(bigEndian: serverPublicKey)
        guard !g.modulus.reduce(B).isZero, B < g.N else { throw SRPError.badServerKey }
        if !allowAmbiguous && (SRPParameters.hasLeadingZero(serverPublicKey, width: g.byteCount) || salt.first == 0) {
            throw SRPError.ambiguousEncoding
        }
        let u = params.u(A: A, B: B)
        guard !u.isZero else { throw SRPError.badServerKey }
        let x = params.x(salt: salt)
        let gx = g.modulus.pow(g.g, x)
        let base = g.modulus.subMod(B, g.modulus.mulMod(params.k, gx))
        let exponent = a + u * x
        S = g.modulus.pow(base, exponent)
        if !allowAmbiguous && S.bigEndianBytes().count < g.byteCount { throw SRPError.ambiguousEncoding }
        K = params.hash(S.bigEndianBytes())
        M1 = params.clientProof(salt: salt, A: A, B: B, K: K)
        return M1
    }

    func verifyServerProof(_ m2: [UInt8]) -> Bool {
        !K.isEmpty && params.serverProof(A: A, M1: M1, K: K) == m2
    }
}

/// Server side (the loopback test receiver).
struct SRPServer {
    let params: SRPParameters
    let salt: [UInt8]
    let v: BigUInt
    let b: BigUInt
    let B: BigUInt
    private(set) var K: [UInt8] = []
    private(set) var S = BigUInt()

    init(params: SRPParameters, salt: [UInt8]? = nil, privateKey: [UInt8]? = nil) {
        self.params = params
        let g = params.group
        var s = salt ?? Net.randomBytes(16)
        if salt == nil { while s.first == 0 { s = Net.randomBytes(16) } }
        self.salt = s
        v = g.modulus.pow(g.g, params.x(salt: s))
        var bb = BigUInt(bigEndian: privateKey ?? Net.randomBytes(32))
        var BB = g.modulus.reduce(g.modulus.mulMod(params.k, v) + g.modulus.pow(g.g, bb))
        while privateKey == nil && BB.bigEndianBytes().count < g.byteCount {
            bb = BigUInt(bigEndian: Net.randomBytes(32))
            BB = g.modulus.reduce(g.modulus.mulMod(params.k, v) + g.modulus.pow(g.g, bb))
        }
        b = bb; B = BB
    }

    var publicKey: [UInt8] { B.bigEndianBytes(length: params.group.byteCount) }

    /// Verifies the client's proof; returns M2 or nil (wrong password).
    mutating func verify(clientPublicKey: [UInt8], clientProof: [UInt8]) throws -> [UInt8]? {
        let g = params.group
        let A = BigUInt(bigEndian: clientPublicKey)
        guard !g.modulus.reduce(A).isZero else { throw SRPError.badClientKey }
        let u = params.u(A: A, B: B)
        S = g.modulus.pow(g.modulus.mulMod(A, g.modulus.pow(v, u)), b)
        K = params.hash(S.bigEndianBytes())
        let expected = params.clientProof(salt: salt, A: A, B: B, K: K)
        guard expected == clientProof else { return nil }
        return params.serverProof(A: A, M1: clientProof, K: K)
    }
}
