import Foundation

/// Minimal arbitrary-precision unsigned integer for SRP-6a (pair-setup): just what the protocol
/// needs — byte conversion, +, −, ×, and modular exponentiation through `MontgomeryModulus`.
/// Little-endian 64-bit limbs, normalized (no high zero limbs; zero is `[]`). Not constant-time:
/// SRP here runs once per pairing on the sender, never as a server facing untrusted peers.
struct BigUInt: Equatable, Comparable, CustomStringConvertible {
    private(set) var limbs: [UInt64]

    init() { limbs = [] }

    init(_ v: UInt64) { limbs = v == 0 ? [] : [v] }

    init(limbs: [UInt64]) {
        self.limbs = limbs
        normalize()
    }

    /// Big-endian bytes (leading zero bytes allowed).
    init(bigEndian bytes: [UInt8]) {
        var out = [UInt64](repeating: 0, count: (bytes.count + 7) / 8)
        for (i, b) in bytes.reversed().enumerated() {
            out[i / 8] |= UInt64(b) << UInt64((i % 8) * 8)
        }
        self.init(limbs: out)
    }

    init?(hex: String) {
        let clean = hex.filter { !$0.isWhitespace }
        guard let bytes = [UInt8](hexString: clean) else { return nil }
        self.init(bigEndian: bytes)
    }

    private mutating func normalize() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return limbs.count * 64 - top.leadingZeroBitCount
    }

    func bit(_ i: Int) -> Bool {
        let l = i / 64
        guard l < limbs.count else { return false }
        return (limbs[l] >> UInt64(i % 64)) & 1 == 1
    }

    /// Minimal big-endian encoding, or left-padded with zeros to `length` (never truncated).
    func bigEndianBytes(length: Int? = nil) -> [UInt8] {
        let minimal = (bitWidth + 7) / 8
        let n = max(minimal, length ?? 0)
        var out = [UInt8](repeating: 0, count: n)
        for i in 0..<minimal {
            out[n - 1 - i] = UInt8(truncatingIfNeeded: limbs[i / 8] >> UInt64((i % 8) * 8))
        }
        return out
    }

    var description: String { bigEndianBytes().hexString }

    static func < (a: BigUInt, b: BigUInt) -> Bool {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count }
        var i = a.limbs.count - 1
        while i >= 0 {
            if a.limbs[i] != b.limbs[i] { return a.limbs[i] < b.limbs[i] }
            i -= 1
        }
        return false
    }

    static func + (a: BigUInt, b: BigUInt) -> BigUInt {
        let n = max(a.limbs.count, b.limbs.count)
        var out = [UInt64](repeating: 0, count: n + 1)
        var carry: UInt64 = 0
        for i in 0..<n {
            let x = i < a.limbs.count ? a.limbs[i] : 0
            let y = i < b.limbs.count ? b.limbs[i] : 0
            let (s1, c1) = x.addingReportingOverflow(y)
            let (s2, c2) = s1.addingReportingOverflow(carry)
            out[i] = s2
            carry = (c1 ? 1 : 0) + (c2 ? 1 : 0)
        }
        out[n] = carry
        return BigUInt(limbs: out)
    }

    /// a − b; requires a ≥ b.
    static func - (a: BigUInt, b: BigUInt) -> BigUInt {
        precondition(!(a < b), "BigUInt underflow")
        var out = a.limbs
        var borrow: UInt64 = 0
        for i in 0..<out.count {
            let y = i < b.limbs.count ? b.limbs[i] : 0
            let (d1, b1) = out[i].subtractingReportingOverflow(y)
            let (d2, b2) = d1.subtractingReportingOverflow(borrow)
            out[i] = d2
            borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
        }
        return BigUInt(limbs: out)
    }

    static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        if a.isZero || b.isZero { return BigUInt() }
        var out = [UInt64](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = a.limbs[i]
            for j in 0..<b.limbs.count {
                let (hi, lo) = ai.multipliedFullWidth(by: b.limbs[j])
                let (s1, c1) = out[i + j].addingReportingOverflow(lo)
                let (s2, c2) = s1.addingReportingOverflow(carry)
                out[i + j] = s2
                carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
            }
            out[i + b.limbs.count] = carry
        }
        return BigUInt(limbs: out)
    }
}

/// Arithmetic modulo a fixed odd modulus N with Montgomery multiplication (R = 2^(64·s)).
final class MontgomeryModulus {
    let modulus: BigUInt
    private let n: [UInt64]
    private let s: Int
    /// −N⁻¹ mod 2^64.
    private let n0inv: UInt64
    /// R² mod N.
    private let r2: [UInt64]

    init(_ modulus: BigUInt) {
        precondition(modulus.bit(0) && modulus.bitWidth > 1, "Montgomery modulus must be odd and > 1")
        self.modulus = modulus
        n = modulus.limbs
        s = n.count
        var inv: UInt64 = 1
        for _ in 0..<7 { inv = inv &* (2 &- n[0] &* inv) }   // Newton: doubles the correct bits each step
        n0inv = 0 &- inv
        // R² mod N by repeated doubling of 1 (2·64·s doublings).
        var x = [UInt64](repeating: 0, count: s + 1)
        x[0] = 1
        for _ in 0..<(2 * 64 * s) {
            var carry: UInt64 = 0
            for i in 0...s {
                let next = x[i] >> 63
                x[i] = (x[i] << 1) | carry
                carry = next
            }
            if Self.geq(x, n) { Self.subInPlace(&x, n) }
        }
        r2 = Array(x[0..<s])
    }

    private static func geq(_ x: [UInt64], _ m: [UInt64]) -> Bool {
        var i = x.count - 1
        while i >= 0 {
            let mi = i < m.count ? m[i] : 0
            if x[i] != mi { return x[i] > mi }
            i -= 1
        }
        return true
    }

    private static func subInPlace(_ x: inout [UInt64], _ m: [UInt64]) {
        var borrow: UInt64 = 0
        for i in 0..<x.count {
            let mi = i < m.count ? m[i] : 0
            let (d1, b1) = x[i].subtractingReportingOverflow(mi)
            let (d2, b2) = d1.subtractingReportingOverflow(borrow)
            x[i] = d2
            borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
        }
    }

    private func padded(_ v: BigUInt) -> [UInt64] {
        var l = v.limbs
        precondition(l.count <= s, "operand wider than the modulus")
        while l.count < s { l.append(0) }
        return l
    }

    /// a·b·R⁻¹ mod N for a, b < N (CIOS).
    private func montMul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var t = [UInt64](repeating: 0, count: s + 2)
        let s = self.s
        n.withUnsafeBufferPointer { n in
            a.withUnsafeBufferPointer { a in
                b.withUnsafeBufferPointer { b in
                    t.withUnsafeMutableBufferPointer { t in
                        for i in 0..<s {
                            var carry: UInt64 = 0
                            let bi = b[i]
                            for j in 0..<s {
                                let (hi, lo) = a[j].multipliedFullWidth(by: bi)
                                let (s1, c1) = t[j].addingReportingOverflow(lo)
                                let (s2, c2) = s1.addingReportingOverflow(carry)
                                t[j] = s2
                                carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
                            }
                            let (s3, c3) = t[s].addingReportingOverflow(carry)
                            t[s] = s3
                            t[s + 1] = c3 ? 1 : 0
                            let m = t[0] &* n0inv
                            let (hi0, lo0) = m.multipliedFullWidth(by: n[0])
                            let (_, cc) = t[0].addingReportingOverflow(lo0)
                            carry = hi0 &+ (cc ? 1 : 0)
                            for j in 1..<s {
                                let (hi, lo) = m.multipliedFullWidth(by: n[j])
                                let (s1, c1) = t[j].addingReportingOverflow(lo)
                                let (s2, c2) = s1.addingReportingOverflow(carry)
                                t[j - 1] = s2
                                carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
                            }
                            let (s4, c4) = t[s].addingReportingOverflow(carry)
                            t[s - 1] = s4
                            t[s] = t[s + 1] &+ (c4 ? 1 : 0)
                            t[s + 1] = 0
                        }
                    }
                }
            }
        }
        var r = Array(t[0...s])
        if Self.geq(r, n) { Self.subInPlace(&r, n) }
        return Array(r[0..<s])
    }

    /// x mod N for any x < N·R (e.g. a product of two values below N, or of a hash and a value).
    func reduce(_ x: BigUInt) -> BigUInt {
        if x < modulus { return x }
        var t = x.limbs
        precondition(t.count <= 2 * s, "value too large to reduce")
        while t.count < 2 * s + 1 { t.append(0) }
        // REDC: t·R⁻¹ mod N, then ×R² ×R⁻¹ restores t mod N.
        for i in 0..<s {
            let m = t[i] &* n0inv
            var carry: UInt64 = 0
            for j in 0..<s {
                let (hi, lo) = m.multipliedFullWidth(by: n[j])
                let (s1, c1) = t[i + j].addingReportingOverflow(lo)
                let (s2, c2) = s1.addingReportingOverflow(carry)
                t[i + j] = s2
                carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
            }
            var k = i + s
            while carry != 0 && k < t.count {
                let (sum, c) = t[k].addingReportingOverflow(carry)
                t[k] = sum
                carry = c ? 1 : 0
                k += 1
            }
        }
        var r = Array(t[s...])
        while Self.geq(r, n) { Self.subInPlace(&r, n) }
        let redc = Array(r[0..<s])
        return BigUInt(limbs: montMul(redc, r2))
    }

    func mulMod(_ a: BigUInt, _ b: BigUInt) -> BigUInt { reduce(reduce(a) * reduce(b)) }

    /// (a − b) mod N for a, b < N.
    func subMod(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        let x = reduce(a), y = reduce(b)
        return y < x || y == x ? x - y : (x + modulus) - y
    }

    /// base^exp mod N (left-to-right square-and-multiply in the Montgomery domain).
    func pow(_ base: BigUInt, _ exp: BigUInt) -> BigUInt {
        let one = padded(BigUInt(1))
        let bm = montMul(padded(reduce(base)), r2)
        var acc = montMul(one, r2)       // R mod N = 1 in Montgomery form
        var i = exp.bitWidth - 1
        while i >= 0 {
            acc = montMul(acc, acc)
            if exp.bit(i) { acc = montMul(acc, bm) }
            i -= 1
        }
        return BigUInt(limbs: montMul(acc, one))
    }
}

extension Array where Element == UInt8 {
    init?(hexString s: String) {
        let chars = Array(s.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(chars.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let h = nibble(chars[i]), let l = nibble(chars[i + 1]) else { return nil }
            out.append(h << 4 | l)
            i += 2
        }
        self = out
    }

    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
