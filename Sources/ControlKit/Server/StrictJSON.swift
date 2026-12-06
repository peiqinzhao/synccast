/// RFC 8259 syntax check run before `JSONDecoder` (which tolerates e.g. trailing commas). Bounded
/// nesting depth; no allocation proportional to input beyond the input itself.
enum StrictJSON {
    static func isValid(_ bytes: [UInt8], maxDepth: Int = 16) -> Bool {
        var p = Parser(bytes: bytes, maxDepth: maxDepth)
        p.skipWS()
        guard p.value(depth: 0) else { return false }
        p.skipWS()
        return p.i == bytes.count
    }

    private struct Parser {
        let bytes: [UInt8]
        let maxDepth: Int
        var i = 0

        init(bytes: [UInt8], maxDepth: Int) { self.bytes = bytes; self.maxDepth = maxDepth }

        var peek: UInt8? { i < bytes.count ? bytes[i] : nil }

        mutating func skipWS() {
            while let b = peek, b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 }
        }

        mutating func literal(_ s: StaticString) -> Bool {
            let n = s.utf8CodeUnitCount
            guard i + n <= bytes.count else { return false }
            let p = s.utf8Start
            for k in 0..<n where bytes[i + k] != p[k] { return false }
            i += n
            return true
        }

        mutating func value(depth: Int) -> Bool {
            guard depth <= maxDepth, let b = peek else { return false }
            switch b {
            case UInt8(ascii: "{"): return object(depth: depth + 1)
            case UInt8(ascii: "["): return array(depth: depth + 1)
            case UInt8(ascii: "\""): return string()
            case UInt8(ascii: "t"): return literal("true")
            case UInt8(ascii: "f"): return literal("false")
            case UInt8(ascii: "n"): return literal("null")
            default: return number()
            }
        }

        mutating func object(depth: Int) -> Bool {
            guard depth <= maxDepth else { return false }
            i += 1
            skipWS()
            if peek == UInt8(ascii: "}") { i += 1; return true }
            while true {
                skipWS()
                guard peek == UInt8(ascii: "\""), string() else { return false }
                skipWS()
                guard peek == UInt8(ascii: ":") else { return false }
                i += 1
                skipWS()
                guard value(depth: depth) else { return false }
                skipWS()
                if peek == UInt8(ascii: ",") { i += 1; continue }
                if peek == UInt8(ascii: "}") { i += 1; return true }
                return false
            }
        }

        mutating func array(depth: Int) -> Bool {
            guard depth <= maxDepth else { return false }
            i += 1
            skipWS()
            if peek == UInt8(ascii: "]") { i += 1; return true }
            while true {
                skipWS()
                guard value(depth: depth) else { return false }
                skipWS()
                if peek == UInt8(ascii: ",") { i += 1; continue }
                if peek == UInt8(ascii: "]") { i += 1; return true }
                return false
            }
        }

        mutating func string() -> Bool {
            i += 1
            while let b = peek {
                i += 1
                switch b {
                case UInt8(ascii: "\""): return true
                case UInt8(ascii: "\\"):
                    guard let e = peek else { return false }
                    i += 1
                    switch e {
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"),
                         UInt8(ascii: "f"), UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
                        continue
                    case UInt8(ascii: "u"):
                        for _ in 0..<4 {
                            guard let h = peek, isHex(h) else { return false }
                            i += 1
                        }
                    default: return false
                    }
                default:
                    if b < 0x20 { return false }
                }
            }
            return false
        }

        mutating func number() -> Bool {
            if peek == UInt8(ascii: "-") { i += 1 }
            guard let first = peek, isDigit(first) else { return false }
            i += 1
            if first != UInt8(ascii: "0") { while let d = peek, isDigit(d) { i += 1 } }
            if peek == UInt8(ascii: ".") {
                i += 1
                guard let d = peek, isDigit(d) else { return false }
                while let d = peek, isDigit(d) { i += 1 }
            }
            if peek == UInt8(ascii: "e") || peek == UInt8(ascii: "E") {
                i += 1
                if peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-") { i += 1 }
                guard let d = peek, isDigit(d) else { return false }
                while let d = peek, isDigit(d) { i += 1 }
            }
            return true
        }

        func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
        func isHex(_ b: UInt8) -> Bool { isDigit(b) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102) }
    }
}
