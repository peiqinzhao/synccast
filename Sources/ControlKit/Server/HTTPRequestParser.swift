import Foundation

/// A parsed HTTP/1.x request. Header names are lowercased.
struct HTTPRequest {
    var method: String
    /// Raw request target, e.g. `/api/events?levels=1`.
    var target: String
    /// Target without the query.
    var path: String
    var query: [String: String]
    /// 0 for HTTP/1.0, 1 for HTTP/1.1.
    var minorVersion: Int
    var headers: [(name: String, value: String)]
    var body: [UInt8]

    func header(_ name: String) -> String? {
        headers.first { $0.name == name }?.value
    }

    /// HTTP/1.1 defaults to persistent connections, HTTP/1.0 to close.
    var wantsKeepAlive: Bool {
        let tokens = (header("connection") ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if tokens.contains("close") { return false }
        return minorVersion == 1 || tokens.contains("keep-alive")
    }
}

/// A request the server refuses before routing. `close` is always implied: after a framing error
/// the byte stream can no longer be trusted.
struct HTTPParseError: Error, Equatable {
    var status: Int
    var message: String
}

struct HTTPParserLimits {
    var maxHeaderBytes = 8 * 1024
    var maxHeaderCount = 48
    var maxTargetLength = 2048
    var maxBodyBytes = 16 * 1024
}

/// Strict, incremental HTTP/1.x request parser. It accepts exactly what the web remote and the
/// native client send and rejects everything ambiguous (request-smuggling vectors in particular):
/// CRLF line endings only, no obs-fold, no `Transfer-Encoding` (request bodies must carry a single
/// `Content-Length`), origin-form targets only, visible-ASCII targets, no control bytes in headers.
enum HTTPRequestParser {
    enum Result {
        case needMore
        case request(HTTPRequest, consumed: Int)
        case failure(HTTPParseError)
    }

    private static let crlfcrlf: [UInt8] = [13, 10, 13, 10]

    static func parse(_ buf: [UInt8], limits: HTTPParserLimits) -> Result {
        // Tolerate (and skip) stray CRLFs between pipelined requests, as RFC 9112 §2.2 allows.
        var start = 0
        while start + 1 < buf.count, buf[start] == 13, buf[start + 1] == 10 { start += 2 }
        if start >= buf.count { return .needMore }

        guard let headerEnd = find(crlfcrlf, in: buf, from: start, limit: start + limits.maxHeaderBytes) else {
            if buf.count - start > limits.maxHeaderBytes {
                return .failure(HTTPParseError(status: 431, message: "Request header too large"))
            }
            // Reject garbage early instead of waiting for a header terminator that never comes.
            if let early = earlyReject(buf, from: start) { return .failure(early) }
            return .needMore
        }

        let headBytes = buf[start..<headerEnd]
        var lines: [ArraySlice<UInt8>] = []
        var lineStart = headBytes.startIndex
        var i = headBytes.startIndex
        while i < headBytes.endIndex {
            let b = headBytes[i]
            if b == 13 {
                guard i + 1 < headBytes.endIndex, headBytes[i + 1] == 10 else {
                    return .failure(HTTPParseError(status: 400, message: "Bare CR in header"))
                }
                lines.append(headBytes[lineStart..<i])
                i += 2
                lineStart = i
                continue
            }
            if b == 10 { return .failure(HTTPParseError(status: 400, message: "Bare LF in header")) }
            i += 1
        }
        lines.append(headBytes[lineStart..<headBytes.endIndex])

        guard let requestLine = lines.first else { return .failure(HTTPParseError(status: 400, message: "Empty request")) }
        let parts = requestLine.split(separator: 32, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .failure(HTTPParseError(status: 400, message: "Malformed request line")) }

        let methodBytes = parts[0]
        guard !methodBytes.isEmpty, methodBytes.count <= 16, methodBytes.allSatisfy({ $0 >= 65 && $0 <= 90 }) else {
            return .failure(HTTPParseError(status: 400, message: "Malformed method"))
        }
        let targetBytes = parts[1]
        guard targetBytes.count <= limits.maxTargetLength else {
            return .failure(HTTPParseError(status: 414, message: "URI too long"))
        }
        guard targetBytes.first == UInt8(ascii: "/"), targetBytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            return .failure(HTTPParseError(status: 400, message: "Malformed request target"))
        }
        let minor: Int
        switch Array(parts[2]) {
        case Array("HTTP/1.1".utf8): minor = 1
        case Array("HTTP/1.0".utf8): minor = 0
        default:
            return .failure(HTTPParseError(status: parts[2].starts(with: Array("HTTP/".utf8)) ? 505 : 400,
                                           message: "Unsupported protocol version"))
        }

        var headers: [(String, String)] = []
        for line in lines.dropFirst() {
            if headers.count >= limits.maxHeaderCount {
                return .failure(HTTPParseError(status: 431, message: "Too many header fields"))
            }
            guard let first = line.first, first != 32, first != 9 else {
                return .failure(HTTPParseError(status: 400, message: "Obsolete line folding"))
            }
            guard let colon = line.firstIndex(of: 58) else {
                return .failure(HTTPParseError(status: 400, message: "Header without colon"))
            }
            let nameBytes = line[line.startIndex..<colon]
            guard !nameBytes.isEmpty, nameBytes.allSatisfy(isTokenByte) else {
                return .failure(HTTPParseError(status: 400, message: "Malformed header name"))
            }
            var valueBytes = line[(colon + 1)...]
            while let f = valueBytes.first, f == 32 || f == 9 { valueBytes = valueBytes.dropFirst() }
            while let l = valueBytes.last, l == 32 || l == 9 { valueBytes = valueBytes.dropLast() }
            guard valueBytes.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else {
                return .failure(HTTPParseError(status: 400, message: "Control character in header"))
            }
            let name = String(decoding: nameBytes, as: UTF8.self).lowercased()
            let value = String(decoding: valueBytes, as: UTF8.self)
            headers.append((name, value))
        }

        if headers.contains(where: { $0.0 == "transfer-encoding" }) {
            return .failure(HTTPParseError(status: 501, message: "Transfer-Encoding is not supported"))
        }
        let hosts = headers.filter { $0.0 == "host" }
        if minor == 1 && hosts.count != 1 { return .failure(HTTPParseError(status: 400, message: "Missing or duplicate Host")) }
        if hosts.count > 1 { return .failure(HTTPParseError(status: 400, message: "Duplicate Host")) }

        var contentLength = 0
        let lengths = headers.filter { $0.0 == "content-length" }.map { $0.1 }
        if let first = lengths.first {
            guard lengths.allSatisfy({ $0 == first }), !first.isEmpty, first.count <= 9,
                  first.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let n = Int(first) else {
                return .failure(HTTPParseError(status: 400, message: "Invalid Content-Length"))
            }
            contentLength = n
        }
        if contentLength > limits.maxBodyBytes {
            return .failure(HTTPParseError(status: 413, message: "Request body too large"))
        }

        let bodyStart = headerEnd + 4
        guard buf.count >= bodyStart + contentLength else { return .needMore }

        let target = String(decoding: targetBytes, as: UTF8.self)
        let path: String
        var query: [String: String] = [:]
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            for pair in target[target.index(after: q)...].split(separator: "&").prefix(16) {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0])
                query[key] = kv.count > 1 ? String(kv[1]) : ""
            }
        } else {
            path = target
        }

        let request = HTTPRequest(method: String(decoding: methodBytes, as: UTF8.self), target: target, path: path,
                                  query: query, minorVersion: minor, headers: headers,
                                  body: Array(buf[bodyStart..<(bodyStart + contentLength)]))
        return .request(request, consumed: bodyStart + contentLength)
    }

    /// Fails fast on bytes that can never start a valid request (binary garbage, TLS hellos,
    /// HTTP/2 prefaces) so such peers do not occupy a connection until the header timeout.
    private static func earlyReject(_ buf: [UInt8], from start: Int) -> HTTPParseError? {
        var i = start
        while i < buf.count {
            let b = buf[i]
            if b == 32 { break }                                   // end of method
            if !(b >= 65 && b <= 90) || i - start >= 16 {
                return HTTPParseError(status: 400, message: "Malformed request")
            }
            i += 1
        }
        // Within the request line no control bytes may appear before its CRLF.
        while i < buf.count {
            let b = buf[i]
            if b == 13 { break }
            if b < 32 || b == 127 { return HTTPParseError(status: 400, message: "Malformed request line") }
            i += 1
        }
        return nil
    }

    private static func isTokenByte(_ b: UInt8) -> Bool {
        switch b {
        case 48...57, 65...90, 97...122: return true
        case UInt8(ascii: "!"), UInt8(ascii: "#"), UInt8(ascii: "$"), UInt8(ascii: "%"), UInt8(ascii: "&"),
             UInt8(ascii: "'"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."),
             UInt8(ascii: "^"), UInt8(ascii: "_"), UInt8(ascii: "`"), UInt8(ascii: "|"), UInt8(ascii: "~"):
            return true
        default: return false
        }
    }

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int, limit: Int) -> Int? {
        let end = min(hay.count, limit + needle.count) - needle.count
        guard end >= from else { return nil }
        var i = from
        while i <= end {
            if hay[i] == needle[0] && hay[i + 1] == needle[1] && hay[i + 2] == needle[2] && hay[i + 3] == needle[3] {
                return i
            }
            i += 1
        }
        return nil
    }
}
