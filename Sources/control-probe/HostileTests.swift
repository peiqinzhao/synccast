import ControlKit
import Darwin
import Foundation
import SyncCastCore

@MainActor
enum HostileTests {
    static func run(_ t: TestContext) async {
        let d = FakeDelegate()
        guard let server = try? makeServer(d, name: "Hostile Target"), let token = await pair(server) else {
            t.check(false, "server + pairing"); return
        }
        defer { server.stop() }
        await framing(t, server, token)
        await slowClients(t, server, token)
        await originChecks(t, server, token)
        await connectionFlood(t, server, token, d)
        await slowReader(t)
        t.begin("server health after abuse")
        let ok = await Raw.request(port: server.port!, "GET", "/api/state", token: token)
        t.check(ok?.status == 200 && server.isRunning, "server still serves legitimate requests")
        let s = server.statistics
        t.measure("server counters after hostile suite",
                  "accepted \(s.connectionsAccepted), rejected requests \(s.requestsRejected), timeouts \(s.timeouts), evicted \(s.connectionsEvicted), refused \(s.connectionsRefused), 401s \(s.unauthorized), slow readers dropped \(s.slowConsumersDropped)")
    }

    // MARK: - Framing / parsing

    static func framing(_ t: TestContext, _ server: ControlServer, _ token: String) async {
        t.begin("hostile framing")
        let port = server.port!
        func expect(_ label: String, _ bytes: String, status: Int, mustClose: Bool = true) async {
            await expectData(label, Data(bytes.utf8), status: status, mustClose: mustClose)
        }
        func expectData(_ label: String, _ bytes: Data, status: Int, mustClose: Bool = true) async {
            let t0 = HostClock.now()
            let (r, closed) = await Raw.send(port: port, bytes: bytes, timeout: 3)
            let ms = (HostClock.now() - t0) * 1000
            t.check(r?.status == status && (!mustClose || closed),
                    "\(label) → \(r.map { String($0.status) } ?? "no response")\(mustClose ? (closed ? " + close" : " (left open!)") : "") in \(String(format: "%.0f", ms)) ms")
        }
        await expect("9 KB header", "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: \(String(repeating: "a", count: 9000))\r\n\r\n", status: 431)
        await expect("60 header fields", "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" + (0..<60).map { "X-H\($0): v\r\n" }.joined() + "\r\n", status: 431)
        await expect("Content-Length 10 MB", "POST /api/command HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: 10000000\r\n\r\n{", status: 413)
        await expect("3000-char URL", "GET /\(String(repeating: "x", count: 3000)) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", status: 414)
        await expect("TE + CL (smuggling)", "POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", status: 501)
        await expect("chunked body", "POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n", status: 501)
        await expect("conflicting Content-Length", "POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}", status: 400)
        await expect("signed Content-Length", "POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: +2\r\n\r\n{}", status: 400)
        await expect("obs-fold header", "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX-A: b\r\n  folded\r\n\r\n", status: 400)
        await expect("bare LF line endings", "GET / HTTP/1.1\nHost: 127.0.0.1\n\n\r\n\r\n", status: 400)
        await expect("NUL in header", "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX-A: a\u{0}b\r\n\r\n", status: 400)
        await expect("header without colon", "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nNoColonHere\r\n\r\n", status: 400)
        await expect("missing Host", "GET / HTTP/1.1\r\n\r\n", status: 400)
        await expect("duplicate Host", "GET / HTTP/1.1\r\nHost: a.local\r\nHost: b.local\r\n\r\n", status: 400)
        await expect("absolute-form target", "GET http://127.0.0.1/ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", status: 400)
        await expect("HTTP/2 preface", "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", status: 400)
        await expect("HTTP/9.9", "GET / HTTP/9.9\r\nHost: 127.0.0.1\r\n\r\n", status: 505)
        await expect("lowercase method", "get / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", status: 400)
        await expect("double space in request line", "GET  / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", status: 400)
        var garbage = [UInt8](repeating: 0, count: 4096)
        for i in 0..<garbage.count { garbage[i] = UInt8.random(in: 0...255) }
        garbage[0] = 0x16
        await expectData("4 KB random bytes", Data(garbage), status: 400)
        await expectData("TLS ClientHello", Data([0x16, 0x03, 0x01, 0x02, 0x00, 0x01, 0x00, 0x01, 0xFC, 0x03, 0x03] + [UInt8](repeating: 0x41, count: 64)), status: 400)

        for path in ["/../../etc/passwd", "/%2e%2e/%2e%2e/etc/passwd", "//etc/passwd", "/index.html/../../Package.swift", "/api/../../etc/passwd"] {
            let r = await Raw.request(port: port, "GET", path)
            t.check(r?.status == 404 || r?.status == 401, "path traversal \(path) → \(r?.status ?? 0) (no filesystem is ever read)")
        }
        let wrong: [(String, String, Int)] = [("DELETE", "/", 405), ("HEAD", "/", 405), ("PUT", "/api/state", 405), ("PATCH", "/api/command", 405),
                                              ("POST", "/", 405), ("TRACE", "/api/events", 405)]
        for (m, p, s) in wrong {
            let r = await Raw.request(port: port, m, p, token: token, body: m == "PUT" || m == "PATCH" || m == "POST" ? "{}" : nil)
            t.check(r?.status == s, "\(m) \(p) → \(r?.status ?? 0)")
        }
        let bad = await Raw.request(port: port, "POST", "/api/command", token: token, body: #"{"type":"setMasterVolume","volume":0.5,}"#)
        t.check(bad?.status == 400, "trailing-comma JSON → 400")
        let deep = String(repeating: "[", count: 5000) + String(repeating: "]", count: 5000)
        let nested = await Raw.request(port: port, "POST", "/api/command", token: token, body: deep)
        t.check(nested?.status == 400, "deeply nested JSON → 400")
        let nan = await Raw.request(port: port, "POST", "/api/command", token: token, body: #"{"type":"setMasterVolume","volume":1e999}"#)
        t.check(nan?.status == 400, "1e999 volume → 400")
    }

    // MARK: - Slow clients

    static func slowClients(_ t: TestContext, _ server: ControlServer, _ token: String) async {
        t.begin("slow clients (requestTimeout 2 s in the probe; 10 s default)")
        let port = server.port!
        let (closedAfter, status) = await background { () -> (Double?, Int?) in
            guard let s = RawSocket(port: port) else { return (nil, nil) }
            defer { s.close() }
            let t0 = HostClock.now()
            let req = Array("GET /api/state HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nX-Slow: ".utf8)
            var i = 0
            while HostClock.now() - t0 < 8 {
                if !s.send(Data([i < req.count ? req[i] : UInt8(ascii: "z")])) { break }
                i += 1
                if let chunk = s.receive(timeout: 0.25) {
                    if chunk.isEmpty { return (HostClock.now() - t0, nil) }
                    let text = String(decoding: chunk, as: UTF8.self)
                    let code = Int(text.split(separator: " ").dropFirst().first ?? "")
                    _ = s.waitForClose(timeout: 1)
                    return (HostClock.now() - t0, code)
                }
            }
            return (nil, nil)
        }
        t.check(closedAfter != nil && closedAfter! < 3, "slowloris trickle (4 bytes/s) cut off after \(closedAfter.map { String(format: "%.2f s", $0) } ?? "never") with \(status.map(String.init) ?? "close")")
        let idle = await background { () -> Double? in
            guard let s = RawSocket(port: port) else { return nil }
            defer { s.close() }
            let t0 = HostClock.now()
            return s.waitForClose(timeout: 6) ? HostClock.now() - t0 : nil
        }
        t.check(idle != nil && idle! < 3, "silent connection closed after \(idle.map { String(format: "%.2f s", $0) } ?? "never")")
        let body = await background { () -> Double? in
            guard let s = RawSocket(port: port) else { return nil }
            defer { s.close() }
            let t0 = HostClock.now()
            s.send("POST /api/command HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: 500\r\n\r\n{\"type\"")
            return s.waitForClose(timeout: 6) ? HostClock.now() - t0 : nil
        }
        t.check(body != nil && body! < 3, "body that never completes cut off after \(body.map { String(format: "%.2f s", $0) } ?? "never")")
        let keepIdle = await background { () -> Double? in
            guard let s = RawSocket(port: port) else { return nil }
            defer { s.close() }
            s.send(Raw.requestBytes("GET", "/api/state", token: token))
            guard s.readResponse()?.status == 200 else { return nil }
            let t0 = HostClock.now()
            return s.waitForClose(timeout: 8) ? HostClock.now() - t0 : nil
        }
        t.check(keepIdle != nil && keepIdle! > 3 && keepIdle! < 5.5, "idle keep-alive closed after \(keepIdle.map { String(format: "%.2f s", $0) } ?? "never") (idleTimeout 4 s)")
    }

    // MARK: - Origin / Host checks

    static func originChecks(_ t: TestContext, _ server: ControlServer, _ token: String) async {
        t.begin("origin / host checks")
        let port = server.port!
        let rebind = await Raw.request(port: port, "GET", "/", host: "evil.example.com")
        t.check(rebind?.status == 421, "Host: evil.example.com (DNS rebinding) → 421")
        let rebindAPI = await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"000000"}"#, host: "attacker.test:\(port)")
        t.check(rebindAPI?.status == 421, "rebinding host on /api/pair → 421")
        for host in ["127.0.0.1:\(port)", "localhost:\(port)", "Mac-mini.local:\(port)", "[::1]:\(port)", "[fe80::1%25en0]:\(port)", "192.168.1.20"] {
            let r = await Raw.request(port: port, "GET", "/manifest.webmanifest", host: host)
            t.check(r?.status == 200, "Host \(host) accepted")
        }
        let cross = await Raw.request(port: port, "POST", "/api/command", token: token, body: #"{"type":"setMasterVolume","volume":0.5}"#,
                                      extra: ["Origin: http://evil.example.com"])
        t.check(cross?.status == 403, "cross-origin Origin header → 403")
        let crossPair = await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"000000"}"#, extra: ["Origin: http://192.168.1.66:8080"])
        t.check(crossPair?.status == 403, "cross-origin pairing attempt → 403")
        let site = await Raw.request(port: port, "GET", "/api/state", token: token, extra: ["Sec-Fetch-Site: cross-site"])
        t.check(site?.status == 403, "Sec-Fetch-Site: cross-site → 403")
        let same = await Raw.request(port: port, "GET", "/api/state", token: token, extra: ["Origin: http://127.0.0.1", "Sec-Fetch-Site: same-origin"])
        t.check(same?.status == 200, "same-origin request accepted")
        let preflight = await Raw.request(port: port, "OPTIONS", "/api/command", extra: ["Origin: http://evil.example.com", "Access-Control-Request-Method: POST"])
        t.check(preflight?.status != 200 && preflight?.status != 204 && preflight?.headers["access-control-allow-origin"] == nil,
                "CORS preflight refused (\(preflight?.status ?? 0), no Allow-Origin)")
    }

    // MARK: - Connection flood

    static func connectionFlood(_ t: TestContext, _ server: ControlServer, _ token: String, _ d: FakeDelegate) async {
        t.begin("connection flood (400 sockets, maxConnections 64)")
        let port = server.port!
        // A legitimate remote that is already connected: one event stream + one keep-alive connection.
        guard let sse = await RawSSE.open(port: port, token: token) else { t.check(false, "legit stream"); return }
        defer { sse.close() }
        let legit = await background { RawSocket(port: port) }
        guard let legit else { return }
        defer { legit.close() }
        _ = await background { () -> Int in legit.send(Raw.requestBytes("GET", "/api/state", token: token)); return legit.readResponse()?.status ?? 0 }
        _ = await waitUntil(timeout: 2) { sse.count("state") >= 1 }

        let memBefore = physFootprint()
        let statsBefore = server.statistics
        let flood: [RawSocket] = await background {
            var socks: [RawSocket] = []
            for i in 0..<400 {
                guard let s = RawSocket(port: port) else { continue }
                switch i % 4 {
                case 0: break                                                  // silent
                case 1: s.send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n")          // partial headers
                case 2: s.send("POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 100\r\n\r\n{")  // partial body
                default: s.send("GET /api/state HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer x\r\n\r\n") // unauthorized, kept alive
                }
                socks.append(s)
            }
            return socks
        }
        t.check(flood.count >= 350, "\(flood.count) flood connections opened")
        await sleep(seconds: 0.3)
        let during = server.statistics
        t.check(during.connectionsOpen <= 64, "server holds ≤ 64 connections (\(during.connectionsOpen))")
        t.measure("flood handling", "evicted \(during.connectionsEvicted - statsBefore.connectionsEvicted), refused \(during.connectionsRefused - statsBefore.connectionsRefused), open \(during.connectionsOpen)")

        // Legitimate traffic during the flood.
        let existing = await background { () -> Int in
            legit.send(Raw.requestBytes("GET", "/api/state", token: token))
            return legit.readResponse()?.status ?? 0
        }
        t.check(existing == 200, "existing authenticated keep-alive connection unaffected")
        var newOK = 0
        var newLatency: [Double] = []
        for _ in 0..<10 {
            let t0 = HostClock.now()
            if await Raw.request(port: port, "POST", "/api/command", token: token, body: #"{"type":"setSpeakerVolume","id":"spk-3","volume":0.66}"#)?.status == 200 {
                newOK += 1
                newLatency.append(HostClock.now() - t0)
            }
        }
        t.check(newOK == 10, "new legitimate connections succeed during the flood (\(newOK)/10)")
        t.measure("legit request latency during flood", Stats(newLatency).summaryMS)
        let pushed = await waitUntil(timeout: 2) { abs(Double(sse.lastState?.speaker("spk-3")?.volume ?? 0) - 0.66) < 0.001 }
        t.check(pushed != nil && !sse.isClosed, "existing event stream keeps receiving pushes")

        // Second wave while the first is still open.
        let wave2: [RawSocket] = await background { (0..<200).compactMap { _ in RawSocket(port: port) } }
        await sleep(seconds: 0.3)
        let memDuring = physFootprint()
        t.check(server.statistics.connectionsOpen <= 64, "still ≤ 64 connections after a second wave (\(server.statistics.connectionsOpen))")
        let afterWave = await Raw.request(port: port, "GET", "/api/state", token: token)
        t.check(afterWave?.status == 200, "legitimate request after second wave")
        flood.forEach { $0.close() }
        wave2.forEach { $0.close() }
        let drained = await waitUntil(timeout: 4) { server.statistics.connectionsOpen <= 3 }
        t.check(drained != nil, "connections drain when the flood stops (\(server.statistics.connectionsOpen) open)")
        let memAfter = physFootprint()
        t.check(memDuring < memBefore + 40 * 1_048_576, "memory bounded: \(mb(memBefore)) → \(mb(memDuring)) during → \(mb(memAfter)) after")
        t.measure("process footprint (server + 600 client sockets in-process)", "\(mb(memBefore)) → \(mb(memDuring)) → \(mb(memAfter))")
        _ = d
    }

    // MARK: - Slow reader

    static func slowReader(_ t: TestContext) async {
        t.begin("event-stream reader that stops reading")
        var lim = testLimits()
        lim.minPushInterval = 0.002
        lim.stalledStreamTimeout = 1.5
        let d = FakeDelegate(speakers: 600)
        for i in d.state.speakers.indices { d.state.speakers[i].detail = String(repeating: "detail ", count: 20) }
        guard let server = try? makeServer(d, limits: lim), let token = await pair(server) else { t.check(false, "server"); return }
        defer { server.stop() }
        guard let stuck = await RawSSE.open(port: server.port!, token: token, receiveBuffer: 4096, read: false),
              let healthy = await RawSSE.open(port: server.port!, token: token) else { return }
        defer { stuck.close(); healthy.close() }
        let memBefore = physFootprint()
        let size = (try? JSONEncoder().encode(d.state).count) ?? 0
        var pushes = 0
        let t0 = HostClock.now()
        while HostClock.now() - t0 < 3, server.statistics.slowConsumersDropped == 0 {
            d.change { $0.masterVolume = Float(pushes % 100) / 100 }
            pushes += 1
            await sleep(seconds: 0.01)
        }
        let lastValue = d.state.masterVolume
        _ = await waitUntil(timeout: 3) { healthy.lastState?.masterVolume == lastValue }
        t.check(healthy.lastState?.masterVolume == lastValue, "healthy reader converges on the latest state (\(healthy.count("state")) of \(pushes) states delivered, rest skipped as superseded)")
        t.check(server.statistics.slowConsumersDropped >= 1, "stuck reader dropped (\(pushes) pushes of \(size / 1024) KB; skipped while behind, dropped after 1.5 s without progress)")
        t.check(!healthy.isClosed && healthy.count("state") > 0, "healthy reader unaffected (\(healthy.count("state")) states)")
        let memAfter = physFootprint()
        t.check(memAfter < memBefore + 64 * 1_048_576, "memory bounded (\(mb(memBefore)) → \(mb(memAfter)))")
    }
}
