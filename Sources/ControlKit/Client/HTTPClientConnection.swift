import Foundation
import Network

/// Minimal HTTP/1.1 client over one NWConnection (it can dial Bonjour service endpoints directly,
/// which URLSession cannot). One request at a time; keep-alive is honoured. All callbacks run on
/// `queue`.
final class HTTPClientConnection: @unchecked Sendable {
    struct Response {
        var status: Int
        var headers: [String: String]
        var body: Data
        var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
    }

    enum ClientError: Error, LocalizedError {
        case connectFailed(String)
        case timedOut
        case closed
        case malformed(String)

        var errorDescription: String? {
            switch self {
            case .connectFailed(let why): return "Cannot connect: \(why)"
            case .timedOut: return "The request timed out"
            case .closed: return "The connection closed"
            case .malformed(let why): return "Malformed response: \(why)"
            }
        }
    }

    enum StreamEnd {
        /// The server answered with a non-200 status instead of a stream.
        case http(Response)
        case failed(Error)
        /// The stream ended (server closed it).
        case ended
    }

    private let queue: DispatchQueue
    private let nw: NWConnection
    private var buffer: [UInt8] = []
    private var isReady = false
    private var failure: Error?
    private var readyWaiters: [(Error?) -> Void] = []
    private var cancelled = false
    /// False once the server said `Connection: close` or something failed.
    private(set) var isReusable = true
    private static let maxResponseBytes = 8 * 1024 * 1024

    init(endpoint: NWEndpoint, queue: DispatchQueue) {
        self.queue = queue
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.connectionTimeout = 5
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 20
            tcp.keepaliveInterval = 5
            tcp.keepaliveCount = 3
        }
        nw = NWConnection(to: endpoint, using: params)
        nw.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        nw.start(queue: queue)
    }

    deinit { nw.cancel() }

    func cancel() {
        queue.async {
            self.cancelled = true
            self.isReusable = false
            self.nw.cancel()
            self.finishReady(ClientError.closed)
        }
    }

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            isReady = true
            finishReady(nil)
        case .waiting(let error):
            // No route yet (service not resolvable, connection refused…): fail fast, the caller retries.
            fail(ClientError.connectFailed(error.localizedDescription))
        case .failed(let error):
            fail(ClientError.connectFailed(error.localizedDescription))
        case .cancelled:
            fail(ClientError.closed)
        default:
            break
        }
    }

    private func fail(_ error: Error) {
        isReusable = false
        if failure == nil { failure = error }
        finishReady(error)
        if !cancelled { cancelled = true; nw.cancel() }
    }

    private func finishReady(_ error: Error?) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        waiters.forEach { $0(error) }
    }

    private func whenReady(timeout: Double, _ body: @escaping (Error?) -> Void) {
        if let failure { body(failure); return }
        if isReady { body(nil); return }
        var done = false
        let once: (Error?) -> Void = { e in if !done { done = true; body(e) } }
        readyWaiters.append(once)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard !done else { return }
            self?.fail(ClientError.timedOut)
            once(ClientError.timedOut)
        }
    }

    /// `Host` header: the resolved address once connected (accepted by the server's DNS-rebinding
    /// check), else a `.local` placeholder.
    private var hostHeader: String {
        if case .hostPort(let host, let port)? = nw.currentPath?.remoteEndpoint {
            switch host {
            case .ipv4(let a): return "\(a):\(port)"
            case .ipv6(let a):
                let s = "\(a)"
                return "[\(s.split(separator: "%").first.map(String.init) ?? s)]:\(port)"
            case .name(let n, _): return "\(n):\(port)"
            @unknown default: break
            }
        }
        return "synccast.local"
    }

    private func requestBytes(method: String, path: String, headers: [(String, String)], body: Data?) -> Data {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nUser-Agent: SyncCast-ControlKit/1\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        if let body {
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        if let body { data.append(body) }
        return data
    }

    // MARK: - Plain request

    func request(method: String, path: String, headers: [(String, String)] = [], body: Data? = nil,
                 timeout: Double = 8, completion: @escaping (Result<Response, Error>) -> Void) {
        queue.async {
            var finished = false
            let finish: (Result<Response, Error>) -> Void = { r in
                guard !finished else { return }
                finished = true
                if case .failure = r { self.isReusable = false }
                completion(r)
            }
            self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard !finished else { return }
                self?.fail(ClientError.timedOut)
                finish(.failure(ClientError.timedOut))
            }
            self.whenReady(timeout: timeout) { error in
                if let error { finish(.failure(error)); return }
                let bytes = self.requestBytes(method: method, path: path, headers: headers, body: body)
                self.nw.send(content: bytes, completion: .contentProcessed { error in
                    if let error { finish(.failure(ClientError.connectFailed(error.localizedDescription))) }
                })
                self.readHead { result in
                    switch result {
                    case .failure(let e): finish(.failure(e))
                    case .success(let (status, headers)):
                        if headers["connection"]?.lowercased() == "close" { self.isReusable = false }
                        if let cl = headers["content-length"] {
                            guard let n = Int(cl), n >= 0, n <= HTTPClientConnection.maxResponseBytes else {
                                finish(.failure(ClientError.malformed("content-length"))); return
                            }
                            self.readBody(count: n) { r in finish(r.map { Response(status: status, headers: headers, body: $0) }) }
                        } else if status == 204 || status == 304 {
                            finish(.success(Response(status: status, headers: headers, body: Data())))
                        } else {
                            self.isReusable = false
                            self.readToEnd { r in finish(r.map { Response(status: status, headers: headers, body: $0) }) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Event stream

    /// Opens `path` as an event stream. `onOpen` fires on a 200 response, `onBytes` for every chunk
    /// of the body, `onEnd` exactly once.
    func openStream(path: String, headers: [(String, String)], timeout: Double = 8,
                    onOpen: @escaping () -> Void, onBytes: @escaping ([UInt8]) -> Void, onEnd: @escaping (StreamEnd) -> Void) {
        queue.async {
            var ended = false
            var opened = false
            let end: (StreamEnd) -> Void = { e in
                guard !ended else { return }
                ended = true
                self.isReusable = false
                onEnd(e)
            }
            self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard !opened, !ended else { return }
                self?.fail(ClientError.timedOut)
                end(.failed(ClientError.timedOut))
            }
            self.whenReady(timeout: timeout) { error in
                if let error { end(.failed(error)); return }
                let bytes = self.requestBytes(method: "GET", path: path,
                                              headers: headers + [("Accept", "text/event-stream")], body: nil)
                self.nw.send(content: bytes, completion: .contentProcessed { error in
                    if let error { end(.failed(ClientError.connectFailed(error.localizedDescription))) }
                })
                self.readHead { result in
                    switch result {
                    case .failure(let e): end(.failed(e))
                    case .success(let (status, headers)):
                        guard status == 200 else {
                            let n = Int(headers["content-length"] ?? "0") ?? 0
                            self.readBody(count: min(max(n, 0), 64 * 1024)) { r in
                                end(.http(Response(status: status, headers: headers, body: (try? r.get()) ?? Data())))
                            }
                            return
                        }
                        opened = true
                        onOpen()
                        if !self.buffer.isEmpty { let b = self.buffer; self.buffer = []; onBytes(b) }
                        self.pumpStream(onBytes: onBytes, end: end)
                    }
                }
            }
        }
    }

    private func pumpStream(onBytes: @escaping ([UInt8]) -> Void, end: @escaping (StreamEnd) -> Void) {
        nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { onBytes(Array(data)) }
            if let error { end(.failed(error)); return }
            if isComplete || self.cancelled { end(.ended); return }
            self.pumpStream(onBytes: onBytes, end: end)
        }
    }

    // MARK: - Reading

    private func receiveMore(_ body: @escaping (Error?) -> Void) {
        nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                body(nil)
                return
            }
            if let error { body(error); return }
            if isComplete { body(ClientError.closed); return }
            body(nil)
        }
    }

    private func readHead(_ completion: @escaping (Result<(Int, [String: String]), Error>) -> Void) {
        if let end = HTTPRequestParser.find([13, 10, 13, 10], in: buffer, from: 0, limit: 16 * 1024) {
            let head = String(decoding: buffer[0..<end], as: UTF8.self)
            buffer.removeFirst(end + 4)
            var lines = head.components(separatedBy: "\r\n")
            let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2)
            guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), let status = Int(statusLine[1]) else {
                completion(.failure(ClientError.malformed("status line"))); return
            }
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            completion(.success((status, headers)))
            return
        }
        if buffer.count > 16 * 1024 { completion(.failure(ClientError.malformed("header too large"))); return }
        receiveMore { [weak self] error in
            if let error { completion(.failure(error)); return }
            self?.readHead(completion)
        }
    }

    private func readBody(count: Int, _ completion: @escaping (Result<Data, Error>) -> Void) {
        if buffer.count >= count {
            let body = Data(buffer[0..<count])
            buffer.removeFirst(count)
            completion(.success(body))
            return
        }
        receiveMore { [weak self] error in
            if let error { completion(.failure(error)); return }
            self?.readBody(count: count, completion)
        }
    }

    private func readToEnd(_ completion: @escaping (Result<Data, Error>) -> Void) {
        if buffer.count > HTTPClientConnection.maxResponseBytes { completion(.failure(ClientError.malformed("too large"))); return }
        receiveMore { [weak self] error in
            guard let self else { return }
            if let error {
                if case ClientError.closed = error { let b = Data(self.buffer); self.buffer = []; completion(.success(b)) }
                else { completion(.failure(error)) }
                return
            }
            self.readToEnd(completion)
        }
    }
}
