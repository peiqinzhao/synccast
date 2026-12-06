import Foundation

/// TLV8 as used by HomeKit-style pairing: 1-byte type, 1-byte length, value. Values longer than
/// 255 bytes are split into consecutive items of the same type, which a reader joins again.
struct TLV8: Equatable {
    enum Tag: UInt8 {
        case method = 0x00
        case identifier = 0x01
        case salt = 0x02
        case publicKey = 0x03
        case proof = 0x04
        case encryptedData = 0x05
        case state = 0x06
        case error = 0x07
        case retryDelay = 0x08
        case certificate = 0x09
        case signature = 0x0A
        case permissions = 0x0B
        case name = 0x11
        case flags = 0x13
        case separator = 0xFF
    }

    /// Error codes of the `error` item.
    enum ErrorCode: UInt8, CustomStringConvertible {
        case unknown = 1, authentication = 2, backoff = 3, maxPeers = 4, maxTries = 5, unavailable = 6, busy = 7
        var description: String {
            switch self {
            case .unknown: return "unknown"
            case .authentication: return "authentication"
            case .backoff: return "backoff"
            case .maxPeers: return "max peers"
            case .maxTries: return "max tries"
            case .unavailable: return "unavailable"
            case .busy: return "busy"
            }
        }
    }

    /// Items in order (type, value); a type appears once per logical value.
    private(set) var items: [(UInt8, [UInt8])] = []

    init() {}

    init(_ pairs: [(Tag, [UInt8])]) {
        for (t, v) in pairs { append(t, v) }
    }

    static func == (a: TLV8, b: TLV8) -> Bool {
        a.items.count == b.items.count && zip(a.items, b.items).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    mutating func append(_ tag: Tag, _ value: [UInt8]) { items.append((tag.rawValue, value)) }
    mutating func append(_ tag: Tag, byte: UInt8) { items.append((tag.rawValue, [byte])) }

    subscript(_ tag: Tag) -> [UInt8]? { items.first { $0.0 == tag.rawValue }?.1 }

    var state: UInt8? { self[.state]?.first }
    var error: ErrorCode? { self[.error]?.first.map { ErrorCode(rawValue: $0) ?? .unknown } }

    func encoded() -> [UInt8] {
        var out: [UInt8] = []
        var previousType: UInt8?
        for (type, value) in items {
            // Two consecutive logical values of the same type need a separator between them.
            if previousType == type { out += [Tag.separator.rawValue, 0] }
            if value.isEmpty {
                out += [type, 0]
            } else {
                var offset = 0
                while offset < value.count {
                    let n = min(255, value.count - offset)
                    out.append(type)
                    out.append(UInt8(n))
                    out += value[offset..<(offset + n)]
                    offset += n
                }
            }
            previousType = type
        }
        return out
    }

    /// Parses; returns nil for truncated input.
    static func decode(_ bytes: [UInt8]) -> TLV8? {
        var result = TLV8()
        var i = 0
        var lastType: UInt8?
        var lastWasFull = false
        while i < bytes.count {
            guard i + 2 <= bytes.count else { return nil }
            let type = bytes[i], len = Int(bytes[i + 1])
            i += 2
            guard i + len <= bytes.count else { return nil }
            let value = Array(bytes[i..<(i + len)])
            i += len
            if type == Tag.separator.rawValue {
                lastType = nil
                lastWasFull = false
                continue
            }
            if type == lastType && lastWasFull, !result.items.isEmpty {
                result.items[result.items.count - 1].1 += value   // continuation fragment
            } else {
                result.items.append((type, value))
            }
            lastType = type
            lastWasFull = len == 255
        }
        return result
    }
}
