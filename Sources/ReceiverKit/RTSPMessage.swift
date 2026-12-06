import Foundation

/// A parsed RTSP (or HTTP — AirPlay mixes both on one connection) request.
struct RTSPRequest {
    var method: String
    var uri: String
    var proto: String
    var headers: [(name: String, value: String)]
    var body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var bodyText: String { String(decoding: body, as: UTF8.self) }
}

/// Incremental request parser. Tolerates LF-only line endings, header-name case, leading blank
/// lines between pipelined requests and folded header lines.
struct RTSPRequestParser {
    private(set) var buffer = Data()
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 16 * 1024 * 1024   // artwork can be large

    enum Result { case request(RTSPRequest), needMore, malformed(String) }

    mutating func append(_ data: Data) { buffer.append(data) }

    mutating func next() -> Result {
        // Skip stray CR/LF between messages.
        while let f = buffer.first, f == 0x0D || f == 0x0A { buffer.removeFirst() }
        guard !buffer.isEmpty else { return .needMore }
        guard let (headerEnd, sepLen) = findHeaderEnd() else {
            return buffer.count > Self.maxHeaderBytes ? .malformed("header too large") : .needMore
        }
        let headerData = buffer.prefix(upTo: buffer.startIndex + headerEnd)
        let text = String(decoding: headerData, as: UTF8.self)
        var lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        guard !lines.isEmpty else { return .malformed("empty") }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else { return .malformed("request line") }
        let method = String(requestLine[0])
        let uri = String(requestLine[1])
        let proto = requestLine.count >= 3 ? String(requestLine[2]) : "RTSP/1.0"

        var headers: [(String, String)] = []
        for line in lines where !line.isEmpty {
            if (line.first == " " || line.first == "\t"), !headers.isEmpty {
                headers[headers.count - 1].1 += " " + line.trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
        }
        var req = RTSPRequest(method: method, uri: uri, proto: proto, headers: headers.map { (name: $0.0, value: $0.1) }, body: Data())
        let length = Int(req.header("Content-Length") ?? "0") ?? 0
        guard length >= 0, length <= Self.maxBodyBytes else { return .malformed("content length \(length)") }
        let bodyStart = headerEnd + sepLen
        guard buffer.count >= bodyStart + length else { return .needMore }
        req.body = Data(buffer[(buffer.startIndex + bodyStart)..<(buffer.startIndex + bodyStart + length)])
        buffer = Data(buffer[(buffer.startIndex + bodyStart + length)...])
        return .request(req)
    }

    /// Offset of the blank line ending the header block and the separator length.
    private func findHeaderEnd() -> (Int, Int)? {
        let bytes = [UInt8](buffer.prefix(Self.maxHeaderBytes + 4))
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0A {
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { return (i, 2) }
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A { return (i, 3) }
            }
            i += 1
        }
        return nil
    }
}

struct RTSPResponse {
    var status: Int
    var headers: [(String, String)] = []
    var body: Data = Data()
    var closeAfter = false

    init(_ status: Int) { self.status = status }

    mutating func add(_ name: String, _ value: String) { headers.append((name, value)) }

    static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 451: return "Parameter Not Understood"
        case 453: return "Not Enough Bandwidth"
        case 454: return "Session Not Found"
        case 455: return "Method Not Valid in This State"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        default: return "Unknown"
        }
    }

    func serialized(proto: String) -> Data {
        let p = proto.hasPrefix("HTTP") ? proto : "RTSP/1.0"
        var s = "\(p) \(status) \(Self.reason(status))\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        if !body.isEmpty || headers.contains(where: { $0.0 == "Content-Type" }) {
            s += "Content-Length: \(body.count)\r\n"
        }
        s += "\r\n"
        var d = Data(s.utf8)
        d.append(body)
        return d
    }
}

/// What an ANNOUNCE's SDP body tells us.
public struct AnnounceInfo {
    public var codec: RAOPCodec
    public var aesKey: Data?
    public var aesIV: Data?
    public var minLatency: Int64?
    public var maxLatency: Int64?
    public var encrypted: Bool { aesKey != nil }

    public enum ParseError: Error, CustomStringConvertible {
        case unsupported(String), badKey, missingIV
        public var description: String {
            switch self {
            case .unsupported(let s): return "unsupported stream: \(s)"
            case .badKey: return "cannot decrypt rsaaeskey"
            case .missingIV: return "rsaaeskey without aesiv"
            }
        }
    }

    /// Mirrors shairport-sync's handle_announce: L16 rtpmap wins over an fmtp line (pyatv sends
    /// both); otherwise an fmtp line means ALAC.
    public static func parse(sdp: String) throws -> AnnounceInfo {
        var rtpmap: String?
        var fmtp: String?
        var rsaKey: String?
        var iv: String?
        var fpKey = false
        var minL: Int64?, maxL: Int64?
        for raw in sdp.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("a=rtpmap:") { rtpmap = String(line.dropFirst(9)) }
            else if line.hasPrefix("a=fmtp:") { fmtp = String(line.dropFirst(7)) }
            else if line.hasPrefix("a=rsaaeskey:") { rsaKey = String(line.dropFirst(12)) }
            else if line.hasPrefix("a=aesiv:") { iv = String(line.dropFirst(8)) }
            else if line.hasPrefix("a=fpaeskey:") { fpKey = true }
            else if line.hasPrefix("a=min-latency:") { minL = Int64(line.dropFirst(14).trimmingCharacters(in: .whitespaces)) }
            else if line.hasPrefix("a=max-latency:") { maxL = Int64(line.dropFirst(14).trimmingCharacters(in: .whitespaces)) }
        }
        if fpKey && rsaKey == nil { throw ParseError.unsupported("FairPlay-encrypted (fpaeskey)") }
        let map = (rtpmap ?? "").lowercased()
        let codec: RAOPCodec
        if map.contains("l16") {
            let parts = map.split(separator: "/")
            let channels = parts.count >= 3 ? Int(parts[2]) ?? 2 : 2
            if parts.count >= 2, let rate = Int(parts[1]), rate != 44_100 { throw ParseError.unsupported("L16 at \(rate) Hz") }
            codec = .pcm16BigEndian(channels: channels)
        } else if let fmtp {
            if !map.isEmpty, !map.contains("applelossless") { throw ParseError.unsupported(rtpmap ?? "") }
            guard let cfg = ALACConfig(fmtp: fmtp) else { throw ParseError.unsupported("fmtp \(fmtp)") }
            if cfg.sampleRate != 44_100 { throw ParseError.unsupported("ALAC at \(cfg.sampleRate) Hz") }
            codec = .alac(cfg)
        } else if map.contains("applelossless") {
            codec = .alac(ALACConfig())
        } else {
            throw ParseError.unsupported(rtpmap ?? "no rtpmap")
        }
        var info = AnnounceInfo(codec: codec, aesKey: nil, aesIV: nil, minLatency: minL, maxLatency: maxL)
        if let rsaKey {
            guard let iv, let ivData = RAOPCrypto.base64Decode(iv), ivData.count == 16 else { throw ParseError.missingIV }
            guard let key = RAOPCrypto.decryptSessionKey(base64: rsaKey), key.count == 16 else { throw ParseError.badKey }
            info.aesKey = key
            info.aesIV = ivData
        }
        return info
    }
}

/// DMAP-tagged track metadata (SET_PARAMETER application/x-dmap-tagged).
public enum DMAP {
    static let containers: Set<String> = ["mlit", "mlcl", "cmst", "mdcl", "msrv", "mccr"]

    /// Flattens a DMAP blob into tag → raw value for leaf items.
    public static func parse(_ data: Data) -> [String: Data] {
        var out: [String: Data] = [:]
        walk([UInt8](data), 0, data.count, &out, depth: 0)
        return out
    }

    private static func walk(_ b: [UInt8], _ start: Int, _ end: Int, _ out: inout [String: Data], depth: Int) {
        var off = start
        while off + 8 <= end {
            let tag = String(decoding: b[off..<(off + 4)], as: UTF8.self)
            let len = Int(UInt32(b[off + 4]) << 24 | UInt32(b[off + 5]) << 16 | UInt32(b[off + 6]) << 8 | UInt32(b[off + 7]))
            off += 8
            guard len >= 0, off + len <= end else { return }
            if containers.contains(tag), depth < 4 {
                walk(b, off, off + len, &out, depth: depth + 1)
            } else if out[tag] == nil {
                out[tag] = Data(b[off..<(off + len)])
            }
            off += len
        }
    }

    public static func string(_ items: [String: Data], _ tag: String) -> String? {
        guard let d = items[tag], !d.isEmpty else { return nil }
        let s = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
        return s.isEmpty ? nil : s
    }
}
