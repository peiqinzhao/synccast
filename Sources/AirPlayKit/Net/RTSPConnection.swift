import CryptoKit
import Darwin
import Foundation
import SyncCastCore

struct RTSPResponse {
    var statusCode: Int
    var reason: String
    /// Header names lower-cased.
    var headers: [String: String]
    var body: [UInt8]

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// Byte transport under RTSP. Plain TCP for classic RAOP; AirPlay 2 wraps the same socket in
/// HAP's ChaCha20-Poly1305 framing after pair-verify (`HAPSecureStream`).
protocol RTSPByteStream: AnyObject {
    func write(_ bytes: [UInt8], deadline: Double) throws
    /// Returns at least one byte, or throws on EOF / timeout.
    func read(deadline: Double) throws -> [UInt8]
    var localAddress: SocketAddress? { get }
    var remoteAddress: SocketAddress? { get }
    /// True when the peer has closed the connection (non-blocking check, consumes nothing).
    func peerHasClosed() -> Bool
    /// Unblocks any thread blocked in read/write and closes the stream. Thread-safe.
    func abort()
}

final class TCPByteStream: RTSPByteStream {
    private let fdLock = NSLock()
    private var fd: Int32
    let localAddress: SocketAddress?
    let remoteAddress: SocketAddress?

    init(connectTo addr: SocketAddress, timeout: Double) throws {
        fd = try Net.tcpConnect(addr, timeout: timeout)
        localAddress = Net.localAddress(of: fd)
        remoteAddress = Net.peerAddress(of: fd)
    }

    /// Adopts a connected, blocking socket (e.g. the winner of `Net.connectFirst`).
    init(connectedFD: Int32) {
        fd = connectedFD
        localAddress = Net.localAddress(of: connectedFD)
        remoteAddress = Net.peerAddress(of: connectedFD)
    }

    deinit { abort() }

    private var currentFD: Int32 { fdLock.lock(); defer { fdLock.unlock() }; return fd }

    func write(_ bytes: [UInt8], deadline: Double) throws {
        var offset = 0
        while offset < bytes.count {
            let fd = currentFD
            guard fd >= 0 else { throw AirPlayError.connectionClosed("RTSP socket closed") }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let remainingMs = Int32(max(0, (deadline - HostClock.now()) * 1000))
            let n = poll(&pfd, 1, remainingMs)
            if n == 0 { throw AirPlayError.timeout("RTSP write") }
            if n < 0 { if errno == EINTR { continue }; throw AirPlayError.socketError("poll: \(errnoString())") }
            let sent = bytes.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress! + offset, bytes.count - offset, 0)
            }
            if sent < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw AirPlayError.connectionClosed("RTSP send: \(errnoString())")
            }
            offset += sent
        }
    }

    func read(deadline: Double) throws -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let fd = currentFD
            guard fd >= 0 else { throw AirPlayError.connectionClosed("RTSP socket closed") }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remainingMs = Int32(max(0, (deadline - HostClock.now()) * 1000))
            let n = poll(&pfd, 1, remainingMs)
            if n == 0 { throw AirPlayError.timeout("waiting for RTSP response") }
            if n < 0 { if errno == EINTR { continue }; throw AirPlayError.socketError("poll: \(errnoString())") }
            let got = Darwin.recv(fd, &buf, buf.count, 0)
            if got == 0 { throw AirPlayError.connectionClosed("speaker closed the RTSP connection") }
            if got < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw AirPlayError.connectionClosed("RTSP recv: \(errnoString())")
            }
            return Array(buf[0..<got])
        }
    }

    func peerHasClosed() -> Bool {
        let fd = currentFD
        guard fd >= 0 else { return true }
        var byte: UInt8 = 0
        let n = Darwin.recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if n == 0 { return true }
        if n < 0 { return !(errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) }
        return false
    }

    func abort() {
        fdLock.lock()
        let old = fd
        fd = -1
        fdLock.unlock()
        if old >= 0 {
            Darwin.shutdown(old, SHUT_RDWR)
            Darwin.close(old)
        }
    }
}

/// RTSP/1.0 client with CSeq bookkeeping and HTTP-Digest / Basic authentication retry.
/// Requests are serialized by an internal lock; any thread may call `request`.
final class RTSPClient {
    struct Credentials {
        var password: String
        var username = "iTunes"
    }

    private(set) var stream: RTSPByteStream
    var timeout: Double
    var credentials: Credentials?
    /// Headers added to every request (User-Agent, DACP-ID, Session, …).
    private(set) var commonHeaders: [(String, String)] = []

    private let lock = NSLock()
    private var cseq = 0
    private var pending: [UInt8] = []
    private var digest: (realm: String, nonce: String, uppercase: Bool)?
    private var basicAuth = false
    /// Round-trip time of the most recent request, seconds.
    private(set) var lastRTT: Double = 0

    init(stream: RTSPByteStream, timeout: Double) {
        self.stream = stream
        self.timeout = timeout
    }

    /// Switches the transport (e.g. to the encrypted stream after pair-verify). Bytes already
    /// buffered from the old transport would be misinterpreted, so there must be none.
    func upgradeStream(_ newStream: RTSPByteStream) throws {
        lock.lock(); defer { lock.unlock() }
        guard pending.isEmpty else { throw AirPlayError.protocolError("unexpected bytes before encryption started") }
        stream = newStream
    }

    func setCommonHeader(_ name: String, _ value: String?) {
        lock.lock(); defer { lock.unlock() }
        commonHeaders.removeAll { $0.0.caseInsensitiveCompare(name) == .orderedSame }
        if let value { commonHeaders.append((name, value)) }
    }

    func request(_ method: String, uri: String, headers: [(String, String)] = [],
                 body: [UInt8]? = nil, timeout: Double? = nil) throws -> RTSPResponse {
        lock.lock(); defer { lock.unlock() }
        var attempt = 0
        while true {
            let response = try roundTrip(method, uri: uri, headers: headers, body: body, timeout: timeout ?? self.timeout)
            guard response.statusCode == 401 else { return response }
            Log.info("airplay", "RTSP \(method) \(uri) → 401 \(response.reason); WWW-Authenticate: \(response.header("WWW-Authenticate") ?? "-")"
                     + (credentials == nil ? " (no password supplied)" : ""))
            // Authentication: digest first (the RAOP norm), Basic for receivers that only offer it.
            guard let creds = credentials else { throw AirPlayError.passwordRequired }
            let challenge = response.header("WWW-Authenticate") ?? ""
            attempt += 1
            if attempt > 3 { throw AirPlayError.authenticationFailed }
            if challenge.lowercased().hasPrefix("digest") {
                let realm = Self.authParam("realm", in: challenge) ?? "raop"
                let nonce = Self.authParam("nonce", in: challenge) ?? ""
                // Most receivers compare lower-case hex (RFC 2617); the first-generation AirPort
                // Express wants upper-case. Retry once with the other spelling.
                if let d = digest, d.nonce == nonce || attempt > 1 {
                    if d.uppercase { throw AirPlayError.authenticationFailed }
                    digest = (realm, nonce, true)
                } else {
                    digest = (realm, nonce, false)
                }
                _ = creds
            } else if challenge.lowercased().hasPrefix("basic") {
                if basicAuth { throw AirPlayError.authenticationFailed }
                basicAuth = true
            } else {
                throw AirPlayError.authenticationFailed
            }
        }
    }

    private func authorization(method: String, uri: String) -> String? {
        guard let creds = credentials else { return nil }
        if let d = digest {
            func md5hex(_ s: String) -> String {
                let h = Insecure.MD5.hash(data: Array(s.utf8))
                return h.map { String(format: d.uppercase ? "%02X" : "%02x", $0) }.joined()
            }
            let ha1 = md5hex("\(creds.username):\(d.realm):\(creds.password)")
            let ha2 = md5hex("\(method):\(uri)")
            let response = md5hex("\(ha1):\(d.nonce):\(ha2)")
            return "Digest username=\"\(creds.username)\", realm=\"\(d.realm)\", nonce=\"\(d.nonce)\", uri=\"\(uri)\", response=\"\(response)\""
        }
        if basicAuth {
            return "Basic " + Data("\(creds.username):\(creds.password)".utf8).base64EncodedString()
        }
        return nil
    }

    private func roundTrip(_ method: String, uri: String, headers: [(String, String)], body: [UInt8]?,
                           timeout: Double) throws -> RTSPResponse {
        cseq += 1
        var text = "\(method) \(uri) RTSP/1.0\r\nCSeq: \(cseq)\r\n"
        for (k, v) in commonHeaders { text += "\(k): \(v)\r\n" }
        for (k, v) in headers { text += "\(k): \(v)\r\n" }
        if let auth = authorization(method: method, uri: uri) { text += "Authorization: \(auth)\r\n" }
        if let body { text += "Content-Length: \(body.count)\r\n" }
        text += "\r\n"
        var bytes = Array(text.utf8)
        if let body { bytes += body }

        let start = HostClock.now()
        let deadline = start + timeout
        try stream.write(bytes, deadline: deadline)
        while true {
            let response = try readResponse(deadline: deadline)
            // A reply to an earlier request that timed out arrives late: skip it.
            if let cs = response.header("CSeq"), let n = Int(cs.trimmingCharacters(in: .whitespaces)), n < cseq {
                Log.warn("airplay", "RTSP: discarding stale reply CSeq \(n) (waiting for \(cseq))")
                continue
            }
            lastRTT = HostClock.now() - start
            return response
        }
    }

    private func readResponse(deadline: Double) throws -> RTSPResponse {
        let separator: [UInt8] = [13, 10, 13, 10]
        while true {
            if let headerEnd = Self.find(separator, in: pending) {
                let headerBytes = Array(pending[0..<headerEnd])
                guard let headerText = String(bytes: headerBytes, encoding: .utf8) ?? String(bytes: headerBytes, encoding: .isoLatin1) else {
                    throw AirPlayError.protocolError("undecodable RTSP header")
                }
                var lines = headerText.components(separatedBy: "\r\n")
                let statusLine = lines.removeFirst()
                let parts = statusLine.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count >= 2, parts[0].hasPrefix("RTSP/") || parts[0].hasPrefix("HTTP/"),
                      let code = Int(parts[1]) else {
                    throw AirPlayError.protocolError("bad status line '\(statusLine)'")
                }
                var headers: [String: String] = [:]
                for line in lines {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[name] = value
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let total = headerEnd + 4 + contentLength
                while pending.count < total { pending += try stream.read(deadline: deadline) }
                let body = Array(pending[(headerEnd + 4)..<total])
                pending.removeFirst(total)
                return RTSPResponse(statusCode: code, reason: parts.count > 2 ? parts[2] : "", headers: headers, body: body)
            }
            pending += try stream.read(deadline: deadline)
        }
    }

    static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        var i = 0
        while i <= hay.count - needle.count {
            if hay[i] == needle[0] && hay[i + 1] == needle[1] && hay[i + 2] == needle[2] && hay[i + 3] == needle[3] {
                return i
            }
            i += 1
        }
        return nil
    }

    static func authParam(_ name: String, in header: String) -> String? {
        guard let range = header.range(of: "\(name)=", options: .caseInsensitive) else { return nil }
        var rest = header[range.upperBound...]
        if rest.hasPrefix("\"") {
            rest = rest.dropFirst()
            guard let end = rest.firstIndex(of: "\"") else { return String(rest) }
            return String(rest[..<end])
        }
        let end = rest.firstIndex(where: { $0 == "," || $0 == " " }) ?? rest.endIndex
        return String(rest[..<end])
    }
}
