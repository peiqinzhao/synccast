import ControlKit
import Darwin
import Foundation
import SyncCastCore

/// Blocking POSIX-socket HTTP client used to talk to the server byte-exactly (including hostile
/// input). Never call from the main actor except through `background { }`.
final class RawSocket: @unchecked Sendable {
    let fd: Int32
    private var buffer: [UInt8] = []
    private var closed = false

    init?(port: UInt16, host: String = "127.0.0.1", receiveBuffer: Int32? = nil) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        if var rb = receiveBuffer {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rb, socklen_t(MemoryLayout<Int32>.size))
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else { Darwin.close(fd); return nil }
        self.fd = fd
    }

    deinit { close() }

    func close() {
        if !closed { closed = true; Darwin.close(fd) }
    }

    @discardableResult
    func send(_ data: Data) -> Bool {
        var ok = true
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var off = 0
            while off < p.count {
                let n = Darwin.send(fd, p.baseAddress! + off, p.count - off, 0)
                if n <= 0 { ok = false; return }
                off += n
            }
        }
        return ok
    }

    @discardableResult
    func send(_ s: String) -> Bool { send(Data(s.utf8)) }

    /// Reads whatever arrives within `timeout`. nil = timeout, empty = EOF/error.
    func receive(timeout: Double, max: Int = 65536) -> [UInt8]? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let r = poll(&pfd, 1, Int32(timeout * 1000))
        if r == 0 { return nil }
        if r < 0 { return [] }
        var tmp = [UInt8](repeating: 0, count: max)
        let n = recv(fd, &tmp, max, 0)
        if n <= 0 { return [] }
        return Array(tmp[0..<n])
    }

    /// True if the peer closes (EOF/RST) within `timeout`; consumes any data meanwhile.
    func waitForClose(timeout: Double) -> Bool {
        let deadline = HostClock.now() + timeout
        while HostClock.now() < deadline {
            guard let chunk = receive(timeout: max(0.001, deadline - HostClock.now())) else { return false }
            if chunk.isEmpty { return true }
            buffer.append(contentsOf: chunk)
        }
        return false
    }

    /// Reads one HTTP response (Content-Length or read-to-EOF bodies).
    func readResponse(timeout: Double = 5) -> RawResponse? {
        let deadline = HostClock.now() + timeout
        var headEnd: Int?
        while headEnd == nil {
            headEnd = find(buffer, [13, 10, 13, 10])
            if headEnd != nil { break }
            let left = deadline - HostClock.now()
            guard left > 0, let chunk = receive(timeout: left), !chunk.isEmpty else { return nil }
            buffer.append(contentsOf: chunk)
        }
        let he = headEnd!
        let head = String(decoding: buffer[0..<he], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let statusParts = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            if let c = l.firstIndex(of: ":") { headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces) }
        }
        buffer.removeFirst(he + 4)
        if status == 204 || status == 304 { return RawResponse(status: status, headers: headers, body: Data()) }
        if let cl = headers["content-length"], let n = Int(cl) {
            while buffer.count < n {
                let left = deadline - HostClock.now()
                guard left > 0, let chunk = receive(timeout: left), !chunk.isEmpty else { return nil }
                buffer.append(contentsOf: chunk)
            }
            let body = Data(buffer[0..<n])
            buffer.removeFirst(n)
            return RawResponse(status: status, headers: headers, body: body)
        }
        if headers["content-type"]?.hasPrefix("text/event-stream") == true {
            return RawResponse(status: status, headers: headers, body: Data())
        }
        while true {
            let left = deadline - HostClock.now()
            guard left > 0, let chunk = receive(timeout: left) else { break }
            if chunk.isEmpty { break }
            buffer.append(contentsOf: chunk)
        }
        let body = Data(buffer)
        buffer = []
        return RawResponse(status: status, headers: headers, body: body)
    }

    func takeBuffered() -> [UInt8] { let b = buffer; buffer = []; return b }

    private func find(_ hay: [UInt8], _ needle: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i }
        return nil
    }
}

struct RawResponse {
    var status: Int
    var headers: [String: String]
    var body: Data
    var text: String { String(decoding: body, as: UTF8.self) }
    var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
    var errorCode: String? { json?["error"] as? String }
}

enum Raw {
    static func requestBytes(_ method: String, _ path: String, token: String? = nil, body: String? = nil,
                             contentType: String? = "application/json", extra: [String] = [], host: String = "127.0.0.1") -> String {
        var s = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\n"
        if let token { s += "Authorization: Bearer \(token)\r\n" }
        for e in extra { s += e + "\r\n" }
        if let body {
            if let contentType { s += "Content-Type: \(contentType)\r\n" }
            s += "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
        } else {
            s += "\r\n"
        }
        return s
    }

    /// One request on a fresh connection.
    static func request(port: UInt16, _ method: String, _ path: String, token: String? = nil, body: String? = nil,
                        contentType: String? = "application/json", extra: [String] = [], host: String = "127.0.0.1",
                        timeout: Double = 5) async -> RawResponse? {
        await background {
            guard let s = RawSocket(port: port) else { return nil }
            defer { s.close() }
            s.send(requestBytes(method, path, token: token, body: body, contentType: contentType, extra: extra, host: host))
            return s.readResponse(timeout: timeout)
        }
    }

    /// Sends raw bytes on a fresh connection and reads one response.
    static func send(port: UInt16, bytes: Data, timeout: Double = 5) async -> (RawResponse?, closed: Bool) {
        await background {
            guard let s = RawSocket(port: port) else { return (nil, true) }
            defer { s.close() }
            s.send(bytes)
            let r = s.readResponse(timeout: timeout)
            let closed = s.waitForClose(timeout: 1)
            return (r, closed)
        }
    }
}

/// A raw `/api/events` subscriber that timestamps every event on arrival (own reader thread).
final class RawSSE: @unchecked Sendable {
    let socket: RawSocket
    let status: Int
    private let lock = NSLock()
    private var _events: [(event: SSEEvent, at: Double)] = []
    private var _closed = false
    private var _bytes = 0

    private init(socket: RawSocket, status: Int) {
        self.socket = socket
        self.status = status
    }

    static func open(port: UInt16, token: String, levels: Bool = false, receiveBuffer: Int32? = nil, read: Bool = true) async -> RawSSE? {
        await background {
            guard let s = RawSocket(port: port, receiveBuffer: receiveBuffer) else { return nil }
            s.send(Raw.requestBytes("GET", "/api/events" + (levels ? "?levels=1" : ""), token: token))
            guard let head = s.readResponse(timeout: 5) else { s.close(); return nil }
            let sse = RawSSE(socket: s, status: head.status)
            if head.status == 200 && read {
                let leftover = s.takeBuffered()
                let t = Thread { sse.readLoop(initial: leftover) }
                t.stackSize = 256 * 1024
                t.start()
            }
            return sse
        }
    }

    private func readLoop(initial: [UInt8]) {
        var parser = SSEParser()
        var pending = initial
        while true {
            if !pending.isEmpty {
                let now = HostClock.now()
                let events = (try? parser.feed(pending)) ?? []
                lock.lock()
                _bytes += pending.count
                for e in events { _events.append((e, now)) }
                lock.unlock()
                pending = []
            }
            guard let chunk = socket.receive(timeout: 0.5) else {
                lock.lock(); let c = _closed; lock.unlock()
                if c { return }
                continue
            }
            if chunk.isEmpty { lock.lock(); _closed = true; lock.unlock(); return }
            pending = chunk
        }
    }

    var events: [(event: SSEEvent, at: Double)] { lock.lock(); defer { lock.unlock() }; return _events }
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return _closed }
    var bytes: Int { lock.lock(); defer { lock.unlock() }; return _bytes }
    func count(_ name: String) -> Int { events.filter { $0.event.event == name }.count }
    func states() -> [RemoteState] {
        events.filter { $0.event.event == "state" }.compactMap { try? JSONDecoder().decode(RemoteState.self, from: Data($0.event.data.utf8)) }
    }
    var lastState: RemoteState? { states().last }

    func close() {
        lock.lock(); _closed = true; lock.unlock()
        socket.close()
    }
}
