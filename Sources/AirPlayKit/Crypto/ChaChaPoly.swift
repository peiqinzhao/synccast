import Foundation

/// AEAD_CHACHA20_POLY1305 (RFC 8439), in place and allocation-free, for the real-time audio
/// sender thread (CryptoKit's `ChaChaPoly` allocates its output). Verified against the RFC's
/// test vectors and cross-checked against CryptoKit in the self-test.
struct ChaCha20Poly1305InPlace {
    // Key words as plain stored values (no array: nothing to retain on the audio thread).
    private let k0: UInt32, k1: UInt32, k2: UInt32, k3: UInt32, k4: UInt32, k5: UInt32, k6: UInt32, k7: UInt32

    init(key k: [UInt8]) {
        precondition(k.count == 32)
        k0 = Self.le32(k, 0); k1 = Self.le32(k, 4); k2 = Self.le32(k, 8); k3 = Self.le32(k, 12)
        k4 = Self.le32(k, 16); k5 = Self.le32(k, 20); k6 = Self.le32(k, 24); k7 = Self.le32(k, 28)
    }

    @inline(__always) private static func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }

    @inline(__always) private static func le32(_ p: UnsafePointer<UInt8>) -> UInt32 {
        UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | UInt32(p[3]) << 24
    }

    /// One 64-byte ChaCha20 keystream block into `out`.
    private func block(counter: UInt32, nonce: UnsafePointer<UInt8>, out: UnsafeMutablePointer<UInt8>) {
        var x0: UInt32 = 0x6170_7865, x1: UInt32 = 0x3320_646e, x2: UInt32 = 0x7962_2d32, x3: UInt32 = 0x6b20_6574
        var x4 = k0, x5 = k1, x6 = k2, x7 = k3
        var x8 = k4, x9 = k5, x10 = k6, x11 = k7
        var x12 = counter, x13 = Self.le32(nonce), x14 = Self.le32(nonce + 4), x15 = Self.le32(nonce + 8)
        let initial = (x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15)
        @inline(__always) func qr(_ a: inout UInt32, _ b: inout UInt32, _ c: inout UInt32, _ d: inout UInt32) {
            a = a &+ b; d ^= a; d = d << 16 | d >> 16
            c = c &+ d; b ^= c; b = b << 12 | b >> 20
            a = a &+ b; d ^= a; d = d << 8 | d >> 24
            c = c &+ d; b ^= c; b = b << 7 | b >> 25
        }
        for _ in 0..<10 {
            qr(&x0, &x4, &x8, &x12); qr(&x1, &x5, &x9, &x13); qr(&x2, &x6, &x10, &x14); qr(&x3, &x7, &x11, &x15)
            qr(&x0, &x5, &x10, &x15); qr(&x1, &x6, &x11, &x12); qr(&x2, &x7, &x8, &x13); qr(&x3, &x4, &x9, &x14)
        }
        let words = (x0 &+ initial.0, x1 &+ initial.1, x2 &+ initial.2, x3 &+ initial.3,
                     x4 &+ initial.4, x5 &+ initial.5, x6 &+ initial.6, x7 &+ initial.7,
                     x8 &+ initial.8, x9 &+ initial.9, x10 &+ initial.10, x11 &+ initial.11,
                     x12 &+ initial.12, x13 &+ initial.13, x14 &+ initial.14, x15 &+ initial.15)
        withUnsafeBytes(of: words) { raw in
            // Words are host-endian (little-endian on every Mac) = ChaCha's serialization.
            for i in 0..<64 { out[i] = raw[i] }
        }
    }

    /// XORs the keystream starting at block `counter` into `data`.
    private func xorKeystream(_ data: UnsafeMutablePointer<UInt8>, count: Int, counter: UInt32,
                              nonce: UnsafePointer<UInt8>, scratch: UnsafeMutablePointer<UInt8>) {
        var offset = 0
        var c = counter
        while offset < count {
            block(counter: c, nonce: nonce, out: scratch)
            let n = min(64, count - offset)
            for i in 0..<n { data[offset + i] ^= scratch[i] }
            offset += n
            c &+= 1
        }
    }

    /// Encrypts `count` bytes at `data` in place and writes the 16-byte tag to `tag`.
    /// `nonce`: 12 bytes. Allocation-free.
    func seal(_ data: UnsafeMutablePointer<UInt8>, count: Int, nonce: UnsafePointer<UInt8>,
              aad: UnsafePointer<UInt8>, aadCount: Int, tag: UnsafeMutablePointer<UInt8>) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64) { scratch in
            let s = scratch.baseAddress!
            block(counter: 0, nonce: nonce, out: s)
            var mac = Poly1305(key: s)
            xorKeystream(data, count: count, counter: 1, nonce: nonce, scratch: s)
            mac.authenticateAEAD(aad: aad, aadCount: aadCount, ciphertext: data, count: count, tag: tag)
        }
    }

    /// Verifies the tag and decrypts in place; returns false (data untouched) on a bad tag.
    func open(_ data: UnsafeMutablePointer<UInt8>, count: Int, nonce: UnsafePointer<UInt8>,
              aad: UnsafePointer<UInt8>, aadCount: Int, tag: UnsafePointer<UInt8>) -> Bool {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 80) { scratch in
            let s = scratch.baseAddress!
            block(counter: 0, nonce: nonce, out: s)
            var mac = Poly1305(key: s)
            let computed = s + 64
            mac.authenticateAEAD(aad: aad, aadCount: aadCount, ciphertext: data, count: count, tag: computed)
            var diff: UInt8 = 0
            for i in 0..<16 { diff |= computed[i] ^ tag[i] }
            guard diff == 0 else { return false }
            xorKeystream(data, count: count, counter: 1, nonce: nonce, scratch: s)
            return true
        }
    }

    // Convenience for tests / non-real-time callers.
    func seal(_ plaintext: [UInt8], nonce: [UInt8], aad: [UInt8]) -> (ciphertext: [UInt8], tag: [UInt8]) {
        var buf = plaintext + [0]           // never empty, so base addresses exist
        let aadBuf = aad + [0]
        var tag = [UInt8](repeating: 0, count: 16)
        buf.withUnsafeMutableBufferPointer { c in
            nonce.withUnsafeBufferPointer { n in
                aadBuf.withUnsafeBufferPointer { a in
                    tag.withUnsafeMutableBufferPointer { t in
                        seal(c.baseAddress!, count: plaintext.count, nonce: n.baseAddress!,
                             aad: a.baseAddress!, aadCount: aad.count, tag: t.baseAddress!)
                    }
                }
            }
        }
        return (Array(buf.dropLast()), tag)
    }

    func open(_ ciphertext: [UInt8], tag: [UInt8], nonce: [UInt8], aad: [UInt8]) -> [UInt8]? {
        var buf = ciphertext + [0]
        let aadBuf = aad + [0]
        let ok = buf.withUnsafeMutableBufferPointer { p in
            nonce.withUnsafeBufferPointer { n in
                aadBuf.withUnsafeBufferPointer { a in
                    tag.withUnsafeBufferPointer { t in
                        open(p.baseAddress!, count: ciphertext.count, nonce: n.baseAddress!,
                             aad: a.baseAddress!, aadCount: aad.count, tag: t.baseAddress!)
                    }
                }
            }
        }
        return ok ? Array(buf.dropLast()) : nil
    }
}

/// Poly1305 one-time authenticator (26-bit limbs, 64-bit products).
struct Poly1305 {
    private var r0: UInt32, r1: UInt32, r2: UInt32, r3: UInt32, r4: UInt32
    private var h0: UInt32 = 0, h1: UInt32 = 0, h2: UInt32 = 0, h3: UInt32 = 0, h4: UInt32 = 0
    private let pad0: UInt32, pad1: UInt32, pad2: UInt32, pad3: UInt32

    @inline(__always) private static func le32(_ p: UnsafePointer<UInt8>) -> UInt32 {
        UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | UInt32(p[3]) << 24
    }

    /// `key`: 32 bytes (r ‖ s).
    init(key: UnsafePointer<UInt8>) {
        // r clamped (RFC 8439 §2.5), split into 26-bit limbs.
        r0 = Self.le32(key) & 0x3ff_ffff
        r1 = (Self.le32(key + 3) >> 2) & 0x3ff_ff03
        r2 = (Self.le32(key + 6) >> 4) & 0x3ff_c0ff
        r3 = (Self.le32(key + 9) >> 6) & 0x3f0_3fff
        r4 = (Self.le32(key + 12) >> 8) & 0x00f_ffff
        pad0 = Self.le32(key + 16); pad1 = Self.le32(key + 20)
        pad2 = Self.le32(key + 24); pad3 = Self.le32(key + 28)
    }

    /// Absorbs one 16-byte block (`hibit` = 1 << 24 for full blocks, 0 for the padded last one
    /// in the generic API; AEAD always pads to 16 and uses full blocks).
    @inline(__always) private mutating func block(_ m: UnsafePointer<UInt8>, hibit: UInt32) {
        let s1 = r1 &* 5, s2 = r2 &* 5, s3 = r3 &* 5, s4 = r4 &* 5
        h0 &+= Self.le32(m) & 0x3ff_ffff
        h1 &+= (Self.le32(m + 3) >> 2) & 0x3ff_ffff
        h2 &+= (Self.le32(m + 6) >> 4) & 0x3ff_ffff
        h3 &+= (Self.le32(m + 9) >> 6) & 0x3ff_ffff
        h4 &+= (Self.le32(m + 12) >> 8) | hibit
        let d0 = UInt64(h0) * UInt64(r0) + UInt64(h1) * UInt64(s4) + UInt64(h2) * UInt64(s3) + UInt64(h3) * UInt64(s2) + UInt64(h4) * UInt64(s1)
        var d1 = UInt64(h0) * UInt64(r1) + UInt64(h1) * UInt64(r0) + UInt64(h2) * UInt64(s4) + UInt64(h3) * UInt64(s3) + UInt64(h4) * UInt64(s2)
        var d2 = UInt64(h0) * UInt64(r2) + UInt64(h1) * UInt64(r1) + UInt64(h2) * UInt64(r0) + UInt64(h3) * UInt64(s4) + UInt64(h4) * UInt64(s3)
        var d3 = UInt64(h0) * UInt64(r3) + UInt64(h1) * UInt64(r2) + UInt64(h2) * UInt64(r1) + UInt64(h3) * UInt64(r0) + UInt64(h4) * UInt64(s4)
        var d4 = UInt64(h0) * UInt64(r4) + UInt64(h1) * UInt64(r3) + UInt64(h2) * UInt64(r2) + UInt64(h3) * UInt64(r1) + UInt64(h4) * UInt64(r0)
        var c = UInt32(truncatingIfNeeded: d0 >> 26); h0 = UInt32(truncatingIfNeeded: d0) & 0x3ff_ffff
        d1 += UInt64(c); c = UInt32(truncatingIfNeeded: d1 >> 26); h1 = UInt32(truncatingIfNeeded: d1) & 0x3ff_ffff
        d2 += UInt64(c); c = UInt32(truncatingIfNeeded: d2 >> 26); h2 = UInt32(truncatingIfNeeded: d2) & 0x3ff_ffff
        d3 += UInt64(c); c = UInt32(truncatingIfNeeded: d3 >> 26); h3 = UInt32(truncatingIfNeeded: d3) & 0x3ff_ffff
        d4 += UInt64(c); c = UInt32(truncatingIfNeeded: d4 >> 26); h4 = UInt32(truncatingIfNeeded: d4) & 0x3ff_ffff
        h0 &+= c &* 5; c = h0 >> 26; h0 &= 0x3ff_ffff
        h1 &+= c
    }

    /// Feeds `count` bytes, zero-padding the tail to a 16-byte block (AEAD layout).
    private mutating func absorbPadded(_ p: UnsafePointer<UInt8>, count: Int) {
        var off = 0
        while off + 16 <= count {
            block(p + off, hibit: 1 << 24)
            off += 16
        }
        if off < count {
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16) { buf in
                let b = buf.baseAddress!
                for i in 0..<16 { b[i] = off + i < count ? p[off + i] : 0 }
                block(b, hibit: 1 << 24)
            }
        }
    }

    mutating func authenticateAEAD(aad: UnsafePointer<UInt8>, aadCount: Int, ciphertext: UnsafePointer<UInt8>, count: Int,
                                   tag: UnsafeMutablePointer<UInt8>) {
        absorbPadded(aad, count: aadCount)
        absorbPadded(ciphertext, count: count)
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16) { buf in
            let b = buf.baseAddress!
            var a = UInt64(aadCount), c = UInt64(count)
            for i in 0..<8 { b[i] = UInt8(truncatingIfNeeded: a); a >>= 8 }
            for i in 0..<8 { b[8 + i] = UInt8(truncatingIfNeeded: c); c >>= 8 }
            block(b, hibit: 1 << 24)
        }
        finish(tag)
    }

    private mutating func finish(_ out: UnsafeMutablePointer<UInt8>) {
        // Full carry, then compute h − p and select.
        var c = h1 >> 26; h1 &= 0x3ff_ffff
        h2 &+= c; c = h2 >> 26; h2 &= 0x3ff_ffff
        h3 &+= c; c = h3 >> 26; h3 &= 0x3ff_ffff
        h4 &+= c; c = h4 >> 26; h4 &= 0x3ff_ffff
        h0 &+= c &* 5; c = h0 >> 26; h0 &= 0x3ff_ffff
        h1 &+= c
        var g0 = h0 &+ 5; c = g0 >> 26; g0 &= 0x3ff_ffff
        var g1 = h1 &+ c; c = g1 >> 26; g1 &= 0x3ff_ffff
        var g2 = h2 &+ c; c = g2 >> 26; g2 &= 0x3ff_ffff
        var g3 = h3 &+ c; c = g3 >> 26; g3 &= 0x3ff_ffff
        let g4 = h4 &+ c &- (1 << 26)
        // g4's top bit set → h < p: keep h.
        let mask = (g4 >> 31) &- 1          // all ones when h ≥ p
        g0 &= mask; g1 &= mask; g2 &= mask; g3 &= mask
        let g4m = g4 & mask
        let nmask = ~mask
        h0 = (h0 & nmask) | g0; h1 = (h1 & nmask) | g1; h2 = (h2 & nmask) | g2; h3 = (h3 & nmask) | g3
        h4 = (h4 & nmask) | g4m
        // h mod 2^128, + s.
        let w0 = (h0 | h1 << 26)
        let w1 = (h1 >> 6 | h2 << 20)
        let w2 = (h2 >> 12 | h3 << 14)
        let w3 = (h3 >> 18 | h4 << 8)
        var f = UInt64(w0) + UInt64(pad0); let o0 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w1) + UInt64(pad1) + (f >> 32); let o1 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w2) + UInt64(pad2) + (f >> 32); let o2 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w3) + UInt64(pad3) + (f >> 32); let o3 = UInt32(truncatingIfNeeded: f)
        @inline(__always) func put(_ w: UInt32, _ o: Int) {
            out[o] = UInt8(truncatingIfNeeded: w); out[o + 1] = UInt8(truncatingIfNeeded: w >> 8)
            out[o + 2] = UInt8(truncatingIfNeeded: w >> 16); out[o + 3] = UInt8(truncatingIfNeeded: w >> 24)
        }
        put(o0, 0); put(o1, 4); put(o2, 8); put(o3, 12)
    }
}
