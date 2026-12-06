import Foundation
import Network
import SyncCastCore

// Connection handling and routing. Everything here runs on `ControlServer.queue`.
//
// Connection policy: HTTP/1.1 persistent connections with in-order pipelining. One request is
// handled at a time per connection; while it is being handled nothing more is read from the
// socket (pipelined requests wait in the bounded buffer), so responses are always written in
// request order. `/api/events` and every error response end with `Connection: close`.
extension ControlServer {
    var parserLimits: HTTPParserLimits {
        var p = HTTPParserLimits()
        p.maxHeaderBytes = limits.maxHeaderBytes
        p.maxBodyBytes = limits.maxBodyBytes
        return p
    }

    // MARK: - Connections

    func accept(_ nw: NWConnection) {
        guard running else { nw.cancel(); return }
        if connections.count >= limits.maxConnections {
            // Make room by evicting the stalest connection that never authenticated; authenticated
            // clients (open remotes) are never pushed out by a flood of anonymous connections.
            let victim = connections.values
                .filter { $0.remoteID == nil && $0.phase != .streaming }
                .min { $0.lastActivity < $1.lastActivity }
            if let victim {
                stats.connectionsEvicted += 1
                close(victim)
            } else {
                stats.connectionsRefused += 1
                nw.cancel()
                return
            }
        }
        let c = ServerConnection(id: nextConnectionID, nw: nw, now: HostClock.now())
        nextConnectionID += 1
        connections[c.id] = c
        stats.connectionsAccepted += 1
        nw.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .failed, .cancelled: self.close(c)
            default: break
            }
        }
        nw.start(queue: queue)
        receive(c)
    }

    func receive(_ c: ServerConnection) {
        guard !c.isReceiving, c.phase == .reading || c.phase == .streaming else { return }
        c.isReceiving = true
        c.nw.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self, weak c] data, _, isComplete, error in
            guard let self, let c else { return }
            c.isReceiving = false
            guard c.phase != .closed else { return }
            if let data, !data.isEmpty {
                c.lastActivity = HostClock.now()
                if c.phase == .streaming {
                    // Nothing is expected from a stream reader; tolerate a little, then hang up.
                    c.ignoredStreamBytes += data.count
                    if c.ignoredStreamBytes > 4096 { self.close(c); return }
                } else {
                    c.buffer.append(contentsOf: data)
                    if c.buffer.count > self.limits.maxHeaderBytes + self.limits.maxBodyBytes + 4096 {
                        self.stats.requestsRejected += 1
                        self.fail(c, 413, "Request too large")
                        return
                    }
                }
            }
            if isComplete || error != nil { c.peerClosed = true }
            switch c.phase {
            case .reading: self.processBuffer(c)
            case .streaming: if c.peerClosed { self.close(c) } else { self.receive(c) }
            default: break
            }
        }
    }

    func processBuffer(_ c: ServerConnection) {
        guard c.phase == .reading else { return }
        if c.buffer.isEmpty {
            c.requestStartedAt = nil
            if c.peerClosed { close(c) } else { receive(c) }
            return
        }
        if c.requestStartedAt == nil { c.requestStartedAt = HostClock.now() }
        switch HTTPRequestParser.parse(c.buffer, limits: parserLimits) {
        case .needMore:
            if c.peerClosed { close(c) } else { receive(c) }
        case .failure(let e):
            stats.requestsRejected += 1
            fail(c, e.status, e.message)
        case .request(let request, let consumed):
            c.buffer.removeFirst(consumed)
            c.requestStartedAt = nil
            c.phase = .processing
            c.lastActivity = HostClock.now()
            handle(c, request)
        }
    }

    func respond(_ c: ServerConnection, _ response: HTTPResponse, keepAlive: Bool) {
        guard c.phase == .processing else { return }
        c.requestsServed += 1
        let keep = keepAlive && !response.forceClose && !c.peerClosed && running
            && c.requestsServed < limits.maxRequestsPerConnection
        let data = response.serialized(keepAlive: keep)
        c.lastActivity = HostClock.now()
        if keep {
            send(c, data)
            c.phase = .reading
            // Asynchronously: a deep pipeline must not turn into deep recursion.
            queue.async { [weak self, weak c] in
                guard let self, let c else { return }
                self.processBuffer(c)
            }
        } else {
            c.phase = .closing
            send(c, data, final: true)
        }
    }

    /// Error before/while reading a request: answer and close (the stream can't be trusted).
    func fail(_ c: ServerConnection, _ status: Int, _ message: String) {
        guard c.phase != .closed, c.phase != .closing else { return }
        let r = HTTPResponse.error(status, ControlProtocol.ErrorCode.badRequest, message)
        c.phase = .closing
        c.buffer = []
        c.lastActivity = HostClock.now()
        send(c, r.serialized(keepAlive: false), final: true)
    }

    func send(_ c: ServerConnection, _ data: Data, final: Bool = false) {
        guard c.phase != .closed else { return }
        c.pendingSendBytes += data.count
        if c.pendingSendBytes > limits.maxPendingSendBytes {
            stats.slowConsumersDropped += 1
            Log.warn("control", "dropping connection \(c.id) (\(c.address)): \(c.pendingSendBytes) bytes unsent")
            close(c)
            return
        }
        c.lastSendAt = HostClock.now()
        if c.pendingSendBytes == data.count { c.lastSendProgressAt = c.lastSendAt }
        c.nw.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true,
                  completion: .contentProcessed { [weak self, weak c] error in
            guard let self, let c else { return }
            c.pendingSendBytes -= data.count
            c.lastSendProgressAt = HostClock.now()
            if error != nil || final { self.close(c); return }
            // A backlogged stream skipped states; now that it drained, send it the latest one.
            if c.phase == .streaming, c.stateBacklogged, c.pendingSendBytes <= self.limits.streamBacklogBytes / 2 {
                c.stateBacklogged = false
                if c.lastSentRevision < self.revision, let json = self.lastStateJSON {
                    self.send(c, self.sseEvent(ControlProtocol.Event.state, id: self.revision, data: json))
                    c.lastSentRevision = self.revision
                    self.stats.eventsDelivered += 1
                }
            }
        })
    }

    func close(_ c: ServerConnection) {
        guard c.phase != .closed else { return }
        let wasStream = c.phase == .streaming || (c.phase == .closing && c.wasStream)
        c.phase = .closed
        c.buffer = []
        c.nw.stateUpdateHandler = nil
        c.nw.cancel()
        connections[c.id] = nil
        if wasStream {
            updateLevelTimer()
            notifyRemotesChange()
        }
    }

    func sweep() {
        let now = HostClock.now()
        for c in Array(connections.values) {
            switch c.phase {
            case .reading:
                if let started = c.requestStartedAt, now - started > limits.requestTimeout {
                    stats.timeouts += 1
                    stats.requestsRejected += 1
                    fail(c, 408, "Request timeout")
                } else if c.requestStartedAt == nil, c.buffer.isEmpty {
                    let limit = c.requestsServed == 0 ? limits.requestTimeout : limits.idleTimeout
                    if now - c.lastActivity > limit { close(c) }
                }
            case .streaming:
                if c.pendingSendBytes > limits.streamBacklogBytes, now - c.lastSendProgressAt > limits.stalledStreamTimeout {
                    stats.slowConsumersDropped += 1
                    Log.warn("control", "dropping stalled event stream \(c.id) (\(c.address)): \(c.pendingSendBytes) bytes unsent")
                    close(c)
                } else if now - c.lastSendAt >= limits.heartbeatInterval, c.pendingSendBytes == 0 {
                    send(c, Data(": ping\n\n".utf8))
                }
            case .closing:
                if now - c.lastActivity > 5 { close(c) }
            case .processing, .closed:
                break
            }
        }
    }

    // MARK: - Routing

    func handle(_ c: ServerConnection, _ req: HTTPRequest) {
        stats.requestsServed += 1
        let keep = req.wantsKeepAlive

        // DNS-rebinding defence: only IP literals, localhost, *.local (and configured names).
        guard let host = req.header("host"), HostInfo.isAllowedHost(host, extra: configuration.additionalAllowedHosts) else {
            respond(c, .error(421, ControlProtocol.ErrorCode.forbidden, "Unknown host name", forceClose: true), keepAlive: false)
            return
        }

        if req.path.hasPrefix("/api/") {
            // Same-origin only: refuse any browser request coming from another origin.
            if let origin = req.header("origin"), origin.lowercased() != "http://" + host.lowercased() {
                respond(c, .error(403, ControlProtocol.ErrorCode.forbidden, "Cross-origin requests are not allowed"), keepAlive: keep)
                return
            }
            if let site = req.header("sec-fetch-site")?.lowercased(), site == "cross-site" || site == "same-site" {
                respond(c, .error(403, ControlProtocol.ErrorCode.forbidden, "Cross-origin requests are not allowed"), keepAlive: keep)
                return
            }
            if req.path == ControlProtocol.Path.pair {
                guard req.method == "POST" else { return methodNotAllowed(c, "POST", keep) }
                return handlePair(c, req, keep)
            }
            guard let remoteID = authorize(req) else {
                stats.unauthorized += 1
                respond(c, .error(401, ControlProtocol.ErrorCode.unauthorized, "A valid token is required",
                                  extraHeaders: [("WWW-Authenticate", "Bearer realm=\"SyncCast\"")]), keepAlive: keep)
                return
            }
            c.remoteID = remoteID
            switch req.path {
            case ControlProtocol.Path.state:
                guard req.method == "GET" else { return methodNotAllowed(c, "GET", keep) }
                handleState(c, keep)
            case ControlProtocol.Path.command:
                guard req.method == "POST" else { return methodNotAllowed(c, "POST", keep) }
                handleCommand(c, req, keep)
            case ControlProtocol.Path.events:
                guard req.method == "GET" else { return methodNotAllowed(c, "GET", keep) }
                handleEvents(c, req)
            case ControlProtocol.Path.unpair:
                guard req.method == "POST" else { return methodNotAllowed(c, "POST", keep) }
                credentials.revoke(id: remoteID)
                disconnect(where: { $0 == remoteID })
                c.remoteID = nil
                respond(c, .json(200, ["ok": true]), keepAlive: keep)
                notifyRemotesChange()
            default:
                respond(c, .error(404, ControlProtocol.ErrorCode.notFound, "No such endpoint"), keepAlive: keep)
            }
            return
        }

        // Static shell: fixed in-memory assets, no filesystem access of any kind.
        let asset: WebAsset?
        switch req.path {
        case ControlProtocol.Path.page, "/index.html": asset = WebRemote.page(senderName: registeredName ?? configuration.name)
        case ControlProtocol.Path.manifest: asset = WebRemote.manifest
        case ControlProtocol.Path.touchIcon: asset = WebRemote.touchIcon
        case ControlProtocol.Path.iconSVG: asset = WebRemote.iconSVG
        default: asset = nil
        }
        guard let asset else {
            respond(c, .error(404, ControlProtocol.ErrorCode.notFound, "Not found"), keepAlive: keep)
            return
        }
        guard req.method == "GET" else { return methodNotAllowed(c, "GET", keep) }
        if req.header("if-none-match") == asset.etag {
            respond(c, HTTPResponse(status: 304, headers: [("ETag", asset.etag), ("Cache-Control", asset.cacheControl)]), keepAlive: keep)
            return
        }
        var headers: [(String, String)] = [("Content-Type", asset.contentType), ("Cache-Control", asset.cacheControl), ("ETag", asset.etag)]
        if let csp = asset.contentSecurityPolicy { headers.append(("Content-Security-Policy", csp)) }
        respond(c, HTTPResponse(status: 200, headers: headers, body: asset.body), keepAlive: keep)
    }

    private func methodNotAllowed(_ c: ServerConnection, _ allow: String, _ keep: Bool) {
        respond(c, .error(405, ControlProtocol.ErrorCode.methodNotAllowed, "Method not allowed", extraHeaders: [("Allow", allow)]), keepAlive: keep)
    }

    private func authorize(_ req: HTTPRequest) -> String? {
        guard let value = req.header("authorization") else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return credentials.validate(parts[1].trimmingCharacters(in: .whitespaces))
    }

    private func isJSON(_ req: HTTPRequest) -> Bool {
        let type = (req.header("content-type") ?? "").lowercased()
        return type == "application/json" || type.hasPrefix("application/json;")
    }

    // MARK: - Handlers

    private func handlePair(_ c: ServerConnection, _ req: HTTPRequest, _ keep: Bool) {
        guard isJSON(req) else {
            respond(c, .error(415, ControlProtocol.ErrorCode.badRequest, "Expected application/json"), keepAlive: keep)
            return
        }
        guard req.body.count <= 1024, StrictJSON.isValid(req.body),
              let body = try? ControlJSON.decode(PairRequest.self, from: Data(req.body)) else {
            respond(c, .error(400, ControlProtocol.ErrorCode.badRequest, "Malformed pairing request"), keepAlive: keep)
            return
        }
        let (outcome, rotated) = gate.attempt(code: body.code, ticket: body.ticket, open: pairingOpen, now: HostClock.now())
        switch outcome {
        case .success:
            let name = ControlServer.sanitizedName(body.name)
            let (token, id) = credentials.issueToken(name: name)
            c.remoteID = id
            stats.pairingSuccesses += 1
            Log.info("control", "paired \"\(name)\" from \(c.address) via \(body.ticket != nil ? "ticket" : "code")")
            respond(c, .json(200, PairResponse(token: token, senderID: credentials.serverID,
                                               senderName: registeredName ?? configuration.name,
                                               protocolVersion: ControlProtocol.version)), keepAlive: keep)
            notifyRemotesChange()
        case .invalid:
            stats.pairingFailures += 1
            Log.warn("control", "wrong pairing \(body.ticket != nil ? "ticket" : "code") from \(c.address) (\(gate.failures) failures)")
            respond(c, .error(403, ControlProtocol.ErrorCode.invalidCode, "That code is not correct"), keepAlive: keep)
        case .locked(let retryAfter):
            stats.pairingFailures += 1
            respond(c, .error(429, ControlProtocol.ErrorCode.pairingLocked, "Too many wrong codes. Try again later.",
                              retryAfter: retryAfter), keepAlive: keep)
        case .closed:
            respond(c, .error(403, ControlProtocol.ErrorCode.pairingClosed, "Pairing is turned off on the Mac"), keepAlive: keep)
        }
        if rotated { notifyPairingChange() }
    }

    static func sanitizedName(_ raw: String?) -> String {
        let cleaned = String((raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map(Character.init)).trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = String(cleaned.prefix(64))
        return clipped.isEmpty ? "Remote" : clipped
    }

    private func handleState(_ c: ServerConnection, _ keep: Bool) {
        readFreshNow { [weak self, weak c] json in
            guard let self, let c else { return }
            if let json {
                self.respond(c, HTTPResponse(status: 200, headers: [("Content-Type", "application/json; charset=utf-8"),
                                                                   ("Cache-Control", "no-store")], body: json), keepAlive: keep)
            } else {
                self.respond(c, .error(503, ControlProtocol.ErrorCode.unavailable, "The sender is not ready"), keepAlive: keep)
            }
        }
    }

    private func handleCommand(_ c: ServerConnection, _ req: HTTPRequest, _ keep: Bool) {
        guard isJSON(req) else {
            respond(c, .error(415, ControlProtocol.ErrorCode.badRequest, "Expected application/json"), keepAlive: keep)
            return
        }
        guard StrictJSON.isValid(req.body) else {
            respond(c, .error(400, ControlProtocol.ErrorCode.badRequest, "Malformed command"), keepAlive: keep)
            return
        }
        let command: RemoteCommand
        do {
            command = try ControlJSON.decode(RemoteCommand.self, from: Data(req.body))
        } catch RemoteCommand.DecodingFailure.unknownType(let type) {
            respond(c, .error(400, ControlProtocol.ErrorCode.unknownCommand, "Unknown command \"\(type.prefix(40))\""), keepAlive: keep)
            return
        } catch {
            respond(c, .error(400, ControlProtocol.ErrorCode.badRequest, "Malformed command"), keepAlive: keep)
            return
        }
        if let state = lastState {
            guard state.capabilities.contains(command.requiredCapability) else {
                respond(c, .error(400, ControlProtocol.ErrorCode.unsupported, "This sender does not support that command"), keepAlive: keep)
                return
            }
            if let sid = command.speakerID, state.speaker(sid) == nil {
                respond(c, .error(404, ControlProtocol.ErrorCode.unknownSpeaker, "No such speaker"), keepAlive: keep)
                return
            }
        }
        enqueue(command)
        respond(c, .json(200, ["ok": true]), keepAlive: keep)
    }

    private func handleEvents(_ c: ServerConnection, _ req: HTTPRequest) {
        let open = connections.values.filter { $0.phase == .streaming }.count
        guard open < limits.maxEventStreams else {
            respond(c, .error(503, ControlProtocol.ErrorCode.tooManyStreams, "Too many remotes are connected",
                              retryAfter: 10, forceClose: true), keepAlive: false)
            return
        }
        c.wantsLevels = req.query["levels"] == "1"
        let head = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream; charset=utf-8\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n" +
            "X-Accel-Buffering: no\r\n" +
            HTTPResponse.commonSecurityHeaders +
            "\r\n" +
            "retry: 2000\n\n"
        c.requestsServed += 1
        c.phase = .streaming
        c.wasStream = true
        c.buffer = []
        send(c, Data(head.utf8))
        guard c.phase == .streaming else { return }
        updateLevelTimer()
        notifyRemotesChange()
        receive(c)
        // Send the last known state right away, then refresh (a newer state follows if any).
        if let json = lastStateJSON {
            send(c, sseEvent(ControlProtocol.Event.state, id: revision, data: json))
            c.lastSentRevision = revision
            stats.eventsDelivered += 1
        }
        withFreshState { [weak self, weak c] _ in
            guard let self, let c, c.phase == .streaming, c.lastSentRevision < self.revision,
                  let json = self.lastStateJSON else { return }
            self.send(c, self.sseEvent(ControlProtocol.Event.state, id: self.revision, data: json))
            c.lastSentRevision = self.revision
            self.stats.eventsDelivered += 1
        }
    }
}
