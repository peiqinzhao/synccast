import ControlKit
import CryptoKit
import Foundation
import SyncCastCore

func testLimits() -> ControlServerLimits {
    var l = ControlServerLimits()
    l.requestTimeout = 2
    l.idleTimeout = 4
    l.pairingFreeAttempts = 3
    l.pairingBaseLockout = 1
    l.pairingMaxLockout = 4
    return l
}

@MainActor
func makeServer(_ delegate: ControlServerDelegate, name: String = "Probe Sender", limits: ControlServerLimits = testLimits(),
                storage: ControlCredentialStorage = .inMemory(), advertise: Bool = false, port: UInt16 = 0,
                allowPortFallback: Bool = true, publishesLevels: Bool = false) throws -> ControlServer {
    let server = ControlServer(configuration: ControlServerConfiguration(name: name, port: port, allowPortFallback: allowPortFallback,
                                                                         advertise: advertise, storage: storage, limits: limits,
                                                                         publishesLevels: publishesLevels))
    server.delegate = delegate
    if let d = delegate as? FakeDelegate { d.server = server }
    if let d = delegate as? DemoDelegate { d.server = server }
    try server.start()
    return server
}

@MainActor
func pair(_ server: ControlServer, name: String = "Probe") async -> String? {
    let r = await Raw.request(port: server.port!, "POST", "/api/pair", body: #"{"code":"\#(server.pairingCode)","name":"\#(name)"}"#)
    return r?.json?["token"] as? String
}

func ticket(of url: URL?) -> String? {
    guard let f = url?.fragment, f.hasPrefix("t=") else { return nil }
    return String(f.dropFirst(2))
}

@MainActor
enum ProtocolTests {
    static func run(_ t: TestContext) async {
        modelTests(t)
        await staticAndAuth(t)
        await pairing(t)
        await rateLimit(t)
        await stateAndCommands(t)
        await pushLatency(t)
        await coalescing(t)
        await pipelining(t)
        await revocation(t)
        await levels(t)
        await streamLimit(t)
        await exclusivePort(t)
    }

    // MARK: - Model

    static func modelTests(_ t: TestContext) {
        t.begin("model / JSON")
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let cmds: [RemoteCommand] = [.setSpeakerActive(id: "a", active: true), .setSpeakerVolume(id: "b", volume: 0.7), .setMasterVolume(0.25)]
        for c in cmds {
            let data = try! enc.encode(c)
            let back = try? JSONDecoder().decode(RemoteCommand.self, from: data)
            t.check(back == c, "round trip \(String(decoding: data, as: UTF8.self))")
        }
        let vjson = String(decoding: try! enc.encode(RemoteCommand.setSpeakerVolume(id: "b", volume: 0.7)), as: UTF8.self)
        t.check(vjson.contains("\"volume\":0.7"), "Float 0.7 encodes as 0.7 (\(vjson))")
        t.check((try? JSONDecoder().decode(RemoteCommand.self, from: Data(#"{"type":"setMasterVolume","volume":1.5}"#.utf8))) == nil, "volume > 1 rejected")
        t.check((try? JSONDecoder().decode(RemoteCommand.self, from: Data(#"{"type":"setMasterVolume","volume":-0.1}"#.utf8))) == nil, "volume < 0 rejected")
        var unknown = false
        do { _ = try JSONDecoder().decode(RemoteCommand.self, from: Data(#"{"type":"selfDestruct"}"#.utf8)) }
        catch RemoteCommand.DecodingFailure.unknownType { unknown = true } catch {}
        t.check(unknown, "unknown command type reported as unknownType")
        let minimal = try? JSONDecoder().decode(RemoteState.self, from: Data(#"{"speakers":[{"id":"x","kind":"zigbee","state":"levitating","future":1}],"newField":true}"#.utf8))
        t.check(minimal?.speakers.first?.kind == .airplay && minimal?.speakers.first?.state == .off,
                "state decoding tolerates missing/unknown fields and values")
        let st = FakeDelegate().state
        t.check((try? JSONDecoder().decode(RemoteState.self, from: enc.encode(st))) == st, "RemoteState round trip")
        let sp = RemoteSpeaker(descriptor: SinkDescriptor(id: "d", name: "D", kind: .airplay, detail: "x"), state: .failed("busy"), volume: 0.3)
        t.check(sp.state == .failed && sp.failure == "busy" && !sp.isActive, "RemoteSpeaker(descriptor:state:) maps SinkState")

        // Richer states (added later): round trip, `isActive` semantics, and what an older decoder sees.
        let desc = SinkDescriptor(id: "r", name: "R", kind: .airplay, detail: "y")
        for phase in [RemoteSpeakerState.reconnecting, .waiting] {
            let s = RemoteSpeaker(descriptor: desc, phase: phase, volume: 0.4, isAvailable: false)
            let json = String(decoding: try! enc.encode(s), as: UTF8.self)
            let back = try? JSONDecoder().decode(RemoteSpeaker.self, from: Data(json.utf8))
            t.check(back == s && s.isActive && json.contains("\"state\":\"\(phase.rawValue)\"") && json.contains("\"isActive\":true"),
                    "\(phase.rawValue): round trip, active, sent as \"\(phase.rawValue)\" with isActive")
        }
        let implicit = try? JSONDecoder().decode(RemoteSpeaker.self, from: Data(#"{"id":"q","state":"waiting"}"#.utf8))
        t.check(implicit?.isActive == true, "missing isActive is derived from the state (waiting → active)")
        // An older client knows only off/connecting/playing/failed: it maps unknown values to .off
        // (the same tolerant path as "levitating" above) and still reads isActive = true.
        let legacy = try? JSONDecoder().decode(LegacySpeaker.self, from: enc.encode(RemoteSpeaker(descriptor: desc, phase: .reconnecting, volume: 0.4)))
        t.check(legacy?.state == "off" && legacy?.isActive == true, "an older decoder reads reconnecting as off + isActive (no decode failure)")
    }

    /// Decoder of an earlier ControlKit build (four states only), for the compatibility check.
    private struct LegacySpeaker: Decodable {
        var state: String
        var isActive: Bool
        init(from decoder: Decoder) throws {
            enum K: String, CodingKey { case state, isActive }
            let c = try decoder.container(keyedBy: K.self)
            let raw = try c.decodeIfPresent(String.self, forKey: .state) ?? "off"
            state = ["off", "connecting", "playing", "failed"].contains(raw) ? raw : "off"
            isActive = try c.decodeIfPresent(Bool.self, forKey: .isActive) ?? (state == "connecting" || state == "playing")
        }
    }

    // MARK: - Exclusive port

    static func exclusivePort(_ t: TestContext) async {
        t.begin("exclusive port (two servers, one port)")
        let d1 = FakeDelegate(), d2 = FakeDelegate()
        guard let first = try? makeServer(d1, name: "First"), let port = first.port else { t.check(false, "first server"); return }
        defer { first.stop() }
        var refused: Error?
        do { let s = try makeServer(d2, name: "Second", port: port, allowPortFallback: false); s.stop() } catch { refused = error }
        t.check((refused as? ControlServerError) == .portInUse(port),
                "second server on the same port (no fallback) fails: \(refused?.localizedDescription ?? "it started!")")
        let fallback = try? makeServer(d2, name: "Second", port: port, allowPortFallback: true)
        defer { fallback?.stop() }
        t.check(fallback?.isRunning == true && fallback?.port != port, "with fallback it moves to another port (\(fallback?.port.map(String.init) ?? "-"))")
        // Every connection to the port still reaches the first server.
        if let token = await pair(first) {
            let r = await Raw.request(port: port, "GET", "/api/state", token: token)
            t.check(r?.status == 200 && (r?.json?["senderName"] as? String) == "First", "the port still belongs to the first server")
            // Restart on the same port right after stopping with a live stream (server-closed
            // connections linger in TIME_WAIT): must work without endpoint reuse.
            let sse = await RawSSE.open(port: port, token: token)
            first.stop()
            sse?.close()
            let again = try? makeServer(d1, name: "First again", port: port, allowPortFallback: false)
            t.check(again?.port == port, "restart on the same port right after stop (live connection closed by the server)")
            again?.stop()
        } else {
            t.check(false, "pair with the first server")
        }
    }

    // MARK: - Static shell + access control

    static func staticAndAuth(_ t: TestContext) async {
        t.begin("static shell + unauthorized access")
        let d = FakeDelegate()
        guard let server = try? makeServer(d) else { t.check(false, "server start"); return }
        defer { server.stop() }
        let port = server.port!
        t.check(port > 0, "listening on automatic port \(port)")

        let page = await Raw.request(port: port, "GET", "/")
        t.check(page?.status == 200, "GET / → 200 without credential")
        let csp = page?.headers["content-security-policy"] ?? ""
        t.check(csp.contains("default-src 'none'") && csp.contains("connect-src 'self'"), "page has a strict CSP")
        let html = page?.text ?? ""
        if let s = html.range(of: "<script>"), let e = html.range(of: "</script>", range: s.upperBound..<html.endIndex) {
            let script = String(html[s.upperBound..<e.lowerBound])
            let hash = Data(SHA256.hash(data: Data(script.utf8))).base64EncodedString()
            t.check(csp.contains("'sha256-\(hash)'"), "CSP script hash matches the inline script")
        } else { t.check(false, "page contains an inline script") }
        if let s = html.range(of: "<style>"), let e = html.range(of: "</style>", range: s.upperBound..<html.endIndex) {
            let css = String(html[s.upperBound..<e.lowerBound])
            let hash = Data(SHA256.hash(data: Data(css.utf8))).base64EncodedString()
            t.check(csp.contains("'sha256-\(hash)'"), "CSP style hash matches the inline style")
        }
        t.check(!html.contains("http://") || !html.replacingOccurrences(of: "http://www.w3.org/2000/svg", with: "").contains("http"),
                "page references no external resources")
        t.check(page?.headers["access-control-allow-origin"] == nil, "no CORS allow header")
        if let etag = page?.headers["etag"] {
            let cached = await Raw.request(port: port, "GET", "/", extra: ["If-None-Match: \(etag)"])
            t.check(cached?.status == 304, "If-None-Match → 304")
        }
        let manifest = await Raw.request(port: port, "GET", "/manifest.webmanifest")
        t.check(manifest?.status == 200 && manifest?.json?["name"] as? String == "SyncCast Remote", "manifest served")
        let png = await Raw.request(port: port, "GET", "/apple-touch-icon.png")
        t.check(png?.status == 200 && png?.body.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) && (png?.body.count ?? 0) > 1000,
                "touch icon is a PNG (\(png?.body.count ?? 0) bytes)")
        let svg = await Raw.request(port: port, "GET", "/icon.svg")
        t.check(svg?.status == 200 && svg?.headers["content-type"] == "image/svg+xml", "icon.svg served")

        let probes: [(String, String, String?)] = [
            ("GET", "/api/state", nil), ("POST", "/api/command", #"{"type":"setMasterVolume","volume":0.1}"#),
            ("GET", "/api/events", nil), ("POST", "/api/unpair", nil), ("GET", "/api/nope", nil),
            ("DELETE", "/api/state", nil), ("OPTIONS", "/api/command", nil), ("PUT", "/api/command", "{}"),
        ]
        let bogus = "sc1." + String(repeating: "A", count: 43)
        for (m, p, b) in probes {
            let none = await Raw.request(port: port, m, p, body: b)
            let bad = await Raw.request(port: port, m, p, token: bogus, body: b)
            let basic = await Raw.request(port: port, m, p, body: b, extra: ["Authorization: Basic YWRtaW46YWRtaW4="])
            t.check(none?.status == 401 && bad?.status == 401 && basic?.status == 401 && none?.errorCode == "unauthorized",
                    "\(m) \(p): 401 without / with bogus / with Basic credential")
        }
        t.check(d.performed.isEmpty, "no command reached the delegate")

        let evil = FakeDelegate()
        if let s2 = try? makeServer(evil, name: #"Evil <script>alert("x")</script> & 'co'"#) {
            let p2 = await Raw.request(port: s2.port!, "GET", "/")
            t.check(p2?.text.contains("Evil &lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt; &amp; &#39;co&#39;") == true,
                    "sender name is HTML-escaped in the page")
            s2.stop()
        }
    }

    // MARK: - Pairing

    static func pairing(_ t: TestContext) async {
        t.begin("pairing")
        let d = FakeDelegate()
        guard let server = try? makeServer(d) else { t.check(false, "server start"); return }
        defer { server.stop() }
        let port = server.port!
        var pairingChanges = 0
        server.onPairingChange = { pairingChanges += 1 }
        let code = server.pairingCode
        t.check(code.count == 6 && code.allSatisfy(\.isNumber), "pairing code is 6 digits (\(code))")
        let wrong = String(format: "%06d", (Int(code)! + 1) % 1_000_000)
        let r1 = await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"\#(wrong)"}"#)
        t.check(r1?.status == 403 && r1?.errorCode == "invalid_code", "wrong code → 403 invalid_code")
        let r2 = await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"\#(code.prefix(3)) \#(code.suffix(3))","name":"Test\u0007 Phone"}"#)
        let token = r2?.json?["token"] as? String
        t.check(r2?.status == 200 && token?.hasPrefix("sc1.") == true && (token?.count ?? 0) >= 40, "right code → 200 + token")
        t.check(r2?.json?["senderID"] as? String == server.senderID, "pair response carries senderID")
        await sleep(seconds: 0.05)
        t.check(server.pairingCode != code, "code rotates after use (single-use)")
        t.check(pairingChanges >= 1, "onPairingChange fired")
        let reuse = await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"\#(code)"}"#)
        t.check(reuse?.status == 403, "used code rejected")
        t.check(server.pairedRemotes.first?.name == "Test Phone", "client name sanitized (\(server.pairedRemotes.first?.name ?? "-"))")

        guard let tk = ticket(of: server.webRemoteURL) else { t.check(false, "web remote URL has #t= ticket"); return }
        t.check(server.webRemoteURL?.host?.hasSuffix(".local") == true, "web remote URL uses Bonjour host: \(server.webRemoteURL?.absoluteString.prefix(40) ?? "")…")
        t.check(server.webRemoteBaseURL?.fragment == nil, "base URL carries no credential")
        let t1 = await Raw.request(port: port, "POST", "/api/pair", body: #"{"ticket":"\#(tk)","name":"QR phone"}"#)
        t.check(t1?.status == 200 && t1?.json?["token"] is String, "ticket from QR URL pairs")
        let t2 = await Raw.request(port: port, "POST", "/api/pair", body: #"{"ticket":"\#(tk)"}"#)
        t.check(t2?.status == 403, "ticket is single-use")

        let noType = await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"123456"}"#, contentType: "text/plain")
        t.check(noType?.status == 415, "pair without JSON content type → 415")
        let junk = await Raw.request(port: port, "POST", "/api/pair", body: "{\"code\":")
        t.check(junk?.status == 400, "malformed pair body → 400")
        let get = await Raw.request(port: port, "GET", "/api/pair")
        t.check(get?.status == 405 && get?.headers["allow"] == "POST", "GET /api/pair → 405 Allow: POST")
        let huge = await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"1","name":""# + String(repeating: "x", count: 3000) + #""}"#)
        t.check(huge?.status == 400, "oversized pair body → 400")

        server.isPairingEnabled = false
        let closed = await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"\#(server.pairingCode)"}"#)
        t.check(closed?.status == 403 && closed?.errorCode == "pairing_closed", "pairing disabled → 403 pairing_closed")
        server.isPairingEnabled = true
        t.check(server.pairedRemotes.count == 2, "two remotes paired")
    }

    static func rateLimit(_ t: TestContext) async {
        t.begin("pairing rate limit")
        let d = FakeDelegate()
        guard let server = try? makeServer(d) else { t.check(false, "server start"); return }
        defer { server.stop() }
        let port = server.port!
        func attempt(_ code: String) async -> RawResponse? {
            await Raw.request(port: port, "POST", "/api/pair", body: #"{"code":"\#(code)"}"#)
        }
        func wrongCode() -> String { String(format: "%06d", (Int(server.pairingCode)! + 7) % 1_000_000) }
        var statuses: [Int] = []
        for _ in 0..<3 { statuses.append(await attempt(wrongCode())?.status ?? 0) }
        t.check(statuses == [403, 403, 403], "first 3 wrong codes → 403 (\(statuses))")
        let locked = await attempt(wrongCode())
        t.check(locked?.status == 429 && locked?.errorCode == "pairing_locked" && locked?.headers["retry-after"] != nil,
                "next attempt → 429 with Retry-After \(locked?.headers["retry-after"] ?? "-")")
        let rightDuringLock = await attempt(server.pairingCode)
        t.check(rightDuringLock?.status == 429, "even the right code is refused during lockout")
        if let tk = ticket(of: server.webRemoteURL) {
            let qr = await Raw.request(port: port, "POST", "/api/pair", body: #"{"ticket":"\#(tk)"}"#)
            t.check(qr?.status == 200, "valid QR ticket still pairs during a lockout")
        }
        // Lockout expires.
        for _ in 0..<3 { _ = await attempt(wrongCode()) }
        let l2 = await attempt(server.pairingCode)
        t.check(l2?.status == 429, "locked again after 3 more failures")
        await sleep(seconds: 1.2)
        let after = await attempt(server.pairingCode)
        t.check(after?.status == 200, "right code accepted after the lockout expires")

        // Parallel brute force against a fresh server.
        let s2Delegate = FakeDelegate()
        guard let s2 = try? makeServer(s2Delegate) else { return }
        defer { s2.stop() }
        let real = s2.pairingCode
        let guesses = (0..<60).map { String(format: "%06d", (Int(real)! + 1 + $0 * 7919) % 1_000_000) }
        let p2 = s2.port!
        let results: [Int] = await withTaskGroup(of: Int.self) { g in
            for gcode in guesses { g.addTask { await Raw.request(port: p2, "POST", "/api/pair", body: #"{"code":"\#(gcode)"}"#)?.status ?? 0 } }
            var out: [Int] = []
            for await s in g { out.append(s) }
            return out
        }
        let evaluated = results.filter { $0 == 403 }.count
        let refused = results.filter { $0 == 429 }.count
        t.check(evaluated <= 3 && evaluated + refused == 60, "60 parallel guesses: \(evaluated) evaluated, \(refused) refused (429)")
        t.measure("brute force", "60 parallel wrong codes → \(evaluated) evaluated, \(refused) rate-limited; lockout 15 s doubling to 15 min (defaults)")

        // Code rotation after too many failures against one code.
        var lim = testLimits()
        lim.pairingFreeAttempts = 100
        lim.pairingMaxFailuresPerCode = 4
        guard let s3 = try? makeServer(FakeDelegate(), limits: lim) else { return }
        defer { s3.stop() }
        let before = s3.pairingCode
        for i in 0..<4 { _ = await Raw.request(port: s3.port!, "POST", "/api/pair", body: #"{"code":"\#(String(format: "%06d", (Int(before)! + 1 + i) % 1_000_000))"}"#) }
        t.check(s3.pairingCode != before, "code replaced after 4 failures against it")
    }

    // MARK: - State + commands

    static func stateAndCommands(_ t: TestContext) async {
        t.begin("state fetch + commands")
        let d = FakeDelegate()
        guard let server = try? makeServer(d), let token = await pair(server) else { t.check(false, "server + pairing"); return }
        defer { server.stop() }
        let port = server.port!
        let r = await Raw.request(port: port, "GET", "/api/state", token: token)
        let st = r.flatMap { try? JSONDecoder().decode(RemoteState.self, from: $0.body) }
        t.check(r?.status == 200 && st != nil, "GET /api/state → 200 RemoteState")
        t.check(st?.senderID == server.senderID && st?.senderName == "Probe Sender" && (st?.revision ?? 0) >= 1,
                "server fills senderID/senderName/revision (rev \(st?.revision ?? 0))")
        t.check(st?.speakers.count == 4 && st?.sourceName == "Music", "state content matches delegate")
        t.check(r?.headers["cache-control"] == "no-store", "API responses are no-store")

        guard let sse = await RawSSE.open(port: port, token: token) else { t.check(false, "open events"); return }
        defer { sse.close() }
        t.check(sse.status == 200, "GET /api/events → 200 text/event-stream")
        let first = await waitUntil(timeout: 2) { sse.count("state") >= 1 }
        t.check(first != nil, "initial state pushed on subscribe (\(first.map { String(format: "%.1f ms", $0 * 1000) } ?? "timeout"))")
        t.check(server.connectedRemoteCount == 1 && server.connectedRemotes.first?.name == "Probe", "connectedRemoteCount = 1 (\(server.connectedRemotes.first?.name ?? "-"))")

        func command(_ json: String) async -> RawResponse? { await Raw.request(port: port, "POST", "/api/command", token: token, body: json) }

        let c1 = await command(#"{"type":"setSpeakerActive","id":"spk-1","active":true}"#)
        t.check(c1?.status == 200, "setSpeakerActive → 200")
        let a1 = await waitUntil(timeout: 1) { d.performed.contains(.setSpeakerActive(id: "spk-1", active: true)) && sse.lastState?.speaker("spk-1")?.isActive == true }
        t.check(a1 != nil, "setSpeakerActive applied by delegate and pushed")
        let c2 = await command(#"{"type":"setSpeakerVolume","id":"spk-2","volume":0.25}"#)
        let a2 = await waitUntil(timeout: 1) { d.state.speaker("spk-2")?.volume == 0.25 && sse.lastState?.speaker("spk-2")?.volume == 0.25 }
        t.check(c2?.status == 200 && a2 != nil, "setSpeakerVolume applied and pushed")
        let c3 = await command(#"{"type":"setMasterVolume","volume":0.33}"#)
        let a3 = await waitUntil(timeout: 1) { abs(d.state.masterVolume - 0.33) < 0.0001 && abs((sse.lastState?.masterVolume ?? 0) - 0.33) < 0.0001 }
        t.check(c3?.status == 200 && a3 != nil, "setMasterVolume applied and pushed")

        let e1 = await command(#"{"type":"formatDisk"}"#)
        t.check(e1?.status == 400 && e1?.errorCode == "unknown_command", "unknown command → 400 unknown_command")
        let e2 = await command(#"{"type":"setMasterVolume","volume":1.5}"#)
        t.check(e2?.status == 400 && e2?.errorCode == "bad_request", "out-of-range volume → 400")
        let e3 = await command(#"{"type":"setSpeakerVolume","id":"nope","volume":0.5}"#)
        t.check(e3?.status == 404 && e3?.errorCode == "unknown_speaker", "unknown speaker → 404")
        let e4 = await Raw.request(port: port, "POST", "/api/command", token: token, body: #"{"type":"setMasterVolume","volume":0.5}"#, contentType: "text/plain")
        t.check(e4?.status == 415, "non-JSON content type → 415")
        let e5 = await command("{\"type\":")
        let e6 = await command("")
        let e7 = await command(#"{"type":"setSpeakerActive","id":"spk-1","active":"yes"}"#)
        t.check(e5?.status == 400 && e6?.status == 400 && e7?.status == 400, "malformed / empty / mistyped JSON → 400")
        let e8 = await Raw.request(port: port, "GET", "/api/command", token: token)
        t.check(e8?.status == 405 && e8?.headers["allow"] == "POST", "GET /api/command → 405")
        let e9 = await Raw.request(port: port, "POST", "/api/state", token: token, body: "{}")
        t.check(e9?.status == 405, "POST /api/state → 405")

        let pushesBefore = sse.count("state")
        d.change { $0.sourceName = "Podcasts" }
        let a4 = await waitUntil(timeout: 1) { sse.lastState?.sourceName == "Podcasts" }
        t.check(a4 != nil, "host-side change pushed")
        let afterChange = sse.count("state")
        server.stateDidChange(); server.stateDidChange(); server.stateDidChange()
        await sleep(seconds: 0.25)
        t.check(sse.count("state") == afterChange, "stateDidChange without a change pushes nothing")
        t.check(afterChange > pushesBefore, "pushes counted (\(afterChange - pushesBefore))")
        let revs = sse.states().map(\.revision)
        t.check(revs == revs.sorted() && Set(revs).count == revs.count, "revisions strictly increase \(revs)")
    }

    // MARK: - Push latency

    static func pushLatency(_ t: TestContext) async {
        t.begin("push latency, 20 subscribers")
        let d = FakeDelegate()
        guard let server = try? makeServer(d), let token = await pair(server) else { t.check(false, "server + pairing"); return }
        defer { server.stop() }
        let port = server.port!
        let n = 20
        let subs: [RawSSE] = await withTaskGroup(of: RawSSE?.self) { g in
            for _ in 0..<n { g.addTask { await RawSSE.open(port: port, token: token) } }
            var out: [RawSSE] = []
            for await s in g { if let s { out.append(s) } }
            return out
        }
        defer { subs.forEach { $0.close() } }
        t.check(subs.count == n && subs.allSatisfy { $0.status == 200 }, "\(n) event streams open")
        _ = await waitUntil(timeout: 2) { subs.allSatisfy { $0.count("state") >= 1 } }
        t.check(server.connectedRemoteCount == n, "server reports \(server.connectedRemoteCount) connected remotes")

        var latencies: [Double] = []
        var spread: [Double] = []
        for trial in 0..<25 {
            let marker = "Track \(trial)"
            let needle = "\"sourceName\":\"\(marker)\""
            let t0 = HostClock.now()
            d.change { $0.sourceName = marker }
            let ok = await waitUntil(timeout: 2) { subs.allSatisfy { $0.events.contains { $0.event.data.contains(needle) } } }
            if ok == nil { t.check(false, "trial \(trial) delivered to all"); continue }
            var arrivals: [Double] = []
            for s in subs {
                if let e = s.events.first(where: { $0.event.data.contains(needle) }) { arrivals.append(e.at - t0) }
            }
            latencies += arrivals
            spread.append((arrivals.max() ?? 0) - (arrivals.min() ?? 0))
            await sleep(seconds: 0.08)
        }
        let s = Stats(latencies)
        t.check(s.count == 25 * n, "all \(25 * n) deliveries received")
        t.check(s.percentile(0.95) < 0.05, "p95 push latency < 50 ms")
        t.measure("push latency (stateDidChange → event at subscriber, \(n) subscribers × 25)", s.summaryMS)
        t.measure("push fan-out spread (first → last subscriber)", Stats(spread).summaryMS)

        // Command → push round trip on a keep-alive connection.
        let rtts: [Double] = await {
            var out: [Double] = []
            let sock = await background { RawSocket(port: port) }
            guard let sock else { return out }
            defer { sock.close() }
            for i in 0..<25 {
                let v = 0.2 + Double(i) * 0.02
                let vs = String(format: "%.2f", v)
                let t0 = HostClock.now()
                let resp = await background { () -> RawResponse? in
                    sock.send(Raw.requestBytes("POST", "/api/command", token: token, body: #"{"type":"setMasterVolume","volume":\#(vs)}"#))
                    return sock.readResponse()
                }
                guard resp?.status == 200 else { continue }
                let needle = "\"masterVolume\":\(Float(vs)!)"
                if await waitUntil(timeout: 1, { subs[0].events.contains { $0.event.data.contains(needle) } }) != nil,
                   let e = subs[0].events.first(where: { $0.event.data.contains(needle) }) {
                    out.append(e.at - t0)
                }
                await sleep(seconds: 0.1)
            }
            return out
        }()
        t.check(rtts.count == 25, "25 command round trips observed")
        t.measure("command → push round trip (POST → event, keep-alive)", Stats(rtts).summaryMS)
    }

    // MARK: - Coalescing

    static func coalescing(_ t: TestContext) async {
        t.begin("coalescing under slider bursts")
        let d = FakeDelegate()
        guard let server = try? makeServer(d), let token = await pair(server) else { t.check(false, "server + pairing"); return }
        defer { server.stop() }
        let port = server.port!
        guard let sse = await RawSSE.open(port: port, token: token) else { return }
        defer { sse.close() }
        _ = await waitUntil(timeout: 2) { sse.count("state") >= 1 }

        // (a) A realistic drag: 60 values at 60 Hz, one request each, sequential on keep-alive.
        d.resetCounters()
        let pushes0 = sse.count("state")
        let values = (1...60).map { Double($0) / 60.0 * 0.9 }
        let sent = await background { () -> Int in
            guard let s = RawSocket(port: port) else { return 0 }
            defer { s.close() }
            var ok = 0
            let start = HostClock.now()
            for (i, v) in values.enumerated() {
                while HostClock.now() < start + Double(i) / 60.0 { usleep(500) }
                s.send(Raw.requestBytes("POST", "/api/command", token: token, body: String(format: #"{"type":"setSpeakerVolume","id":"spk-0","volume":%.4f}"#, v)))
                if s.readResponse()?.status == 200 { ok += 1 }
            }
            return ok
        }
        _ = await waitUntil(timeout: 2) { abs(Double(sse.lastState?.speaker("spk-0")?.volume ?? 0) - values.last!) < 0.0005 }
        await sleep(seconds: 0.2)
        let calls = d.performed.count
        let pushes = sse.count("state") - pushes0
        t.check(sent == 60, "60 drag commands accepted")
        t.check(abs(Double(d.state.speaker("spk-0")!.volume) - values.last!) < 0.0005, "delegate ends at the final value")
        t.check(abs(Double(sse.lastState?.speaker("spk-0")?.volume ?? 0) - values.last!) < 0.0005, "last push carries the final value")
        t.check(calls <= 40 && pushes <= 25, "delegate calls (\(calls)) ≤ 40 and pushes (\(pushes)) ≤ 25 for 60 commands over 1 s")
        t.measure("60 Hz drag (60 cmds / 1 s)", "commands sent 60 → delegate calls \(calls) → pushes \(pushes)")

        // (b) A flood: 300 pipelined commands in one write.
        d.resetCounters()
        let pushes1 = sse.count("state")
        let flood = (1...300).map { 0.1 + Double($0) / 300.0 * 0.8 }
        let floodOK = await background { () -> Int in
            guard let s = RawSocket(port: port) else { return 0 }
            defer { s.close() }
            var blob = ""
            for v in flood { blob += Raw.requestBytes("POST", "/api/command", token: token, body: String(format: #"{"type":"setMasterVolume","volume":%.4f}"#, v)) }
            s.send(blob)
            var ok = 0
            for _ in flood { if s.readResponse()?.status == 200 { ok += 1 } else { break } }
            return ok
        }
        _ = await waitUntil(timeout: 2) { abs(Double(sse.lastState?.masterVolume ?? 0) - flood.last!) < 0.0005 }
        await sleep(seconds: 0.2)
        let fcalls = d.performed.count
        let fpushes = sse.count("state") - pushes1
        t.check(floodOK == 300, "300 pipelined commands answered in order (\(floodOK))")
        t.check(abs(Double(d.state.masterVolume) - flood.last!) < 0.0005, "delegate ends at the last flooded value")
        t.check(fcalls < 60, "flood coalesced: \(fcalls) delegate calls")
        t.measure("pipelined flood (300 cmds in one write)", "commands 300 → delegate calls \(fcalls) → pushes \(fpushes); server coalesced \(server.statistics.commandsCoalesced) total")
    }

    // MARK: - Pipelining / keep-alive

    static func pipelining(_ t: TestContext) async {
        t.begin("keep-alive + pipelining")
        let d = FakeDelegate()
        guard let server = try? makeServer(d), let token = await pair(server) else { t.check(false, "server + pairing"); return }
        defer { server.stop() }
        let port = server.port!
        let (statuses, kinds) = await background { () -> ([Int], [String]) in
            guard let s = RawSocket(port: port) else { return ([], []) }
            defer { s.close() }
            s.send(Raw.requestBytes("GET", "/api/state", token: token) +
                   Raw.requestBytes("POST", "/api/command", token: token, body: #"{"type":"setMasterVolume","volume":0.4}"#) +
                   "\r\n" + Raw.requestBytes("GET", "/api/state", token: token) +
                   Raw.requestBytes("GET", "/manifest.webmanifest"))
            var st: [Int] = [], k: [String] = []
            for _ in 0..<4 {
                guard let r = s.readResponse() else { break }
                st.append(r.status)
                k.append(r.text.contains("\"revision\"") ? "state" : r.text.contains("\"ok\"") ? "ok" : r.text.contains("SyncCast Remote") ? "manifest" : "?")
            }
            return (st, k)
        }
        t.check(statuses == [200, 200, 200, 200] && kinds == ["state", "ok", "state", "manifest"],
                "4 pipelined requests answered in order \(kinds)")
        let (count, elapsed) = await background { () -> (Int, Double) in
            guard let s = RawSocket(port: port) else { return (0, 0) }
            defer { s.close() }
            let t0 = HostClock.now()
            var ok = 0
            for _ in 0..<200 {
                s.send(Raw.requestBytes("GET", "/api/state", token: token))
                if s.readResponse()?.status == 200 { ok += 1 } else { break }
            }
            return (ok, HostClock.now() - t0)
        }
        t.check(count == 200, "200 sequential requests on one keep-alive connection")
        t.measure("GET /api/state on keep-alive", String(format: "%.2f ms per request (incl. main-actor state read)", elapsed / 200 * 1000))
        let (http10, closed) = await Raw.send(port: port, bytes: Data("GET /api/state HTTP/1.0\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\n\r\n".utf8))
        t.check(http10?.status == 200 && http10?.headers["connection"] == "close" && closed, "HTTP/1.0 request → Connection: close")
        let (cl, closed2) = await Raw.send(port: port, bytes: Data(Raw.requestBytes("GET", "/api/state", token: token, extra: ["Connection: close"]).utf8))
        t.check(cl?.status == 200 && closed2, "Connection: close honoured")
    }

    // MARK: - Revocation

    static func revocation(_ t: TestContext) async {
        t.begin("token revocation")
        let d = FakeDelegate()
        guard let server = try? makeServer(d), let a = await pair(server, name: "A"), let b = await pair(server, name: "B") else {
            t.check(false, "server + pairing"); return
        }
        defer { server.stop() }
        let port = server.port!
        guard let sse = await RawSSE.open(port: port, token: a) else { return }
        _ = await waitUntil(timeout: 2) { sse.count("state") >= 1 }
        let codeBefore = server.pairingCode
        let t0 = HostClock.now()
        server.revokeAllRemotes()
        let closedIn = await waitUntil(timeout: 2) { sse.isClosed }
        t.check(sse.count("revoked") == 1, "open stream receives a `revoked` event")
        t.check(closedIn != nil, "and is closed (\(String(format: "%.1f ms", (HostClock.now() - t0) * 1000)))")
        let ra = await Raw.request(port: port, "GET", "/api/state", token: a)
        let rb = await Raw.request(port: port, "GET", "/api/state", token: b)
        t.check(ra?.status == 401 && rb?.status == 401, "all old tokens → 401")
        t.check(server.pairedRemotes.isEmpty && server.pairingCode != codeBefore, "paired list empty, code replaced")
        sse.close()

        guard let c = await pair(server, name: "C"), let e = await pair(server, name: "E") else { return }
        let un = await Raw.request(port: port, "POST", "/api/unpair", token: c)
        let rc = await Raw.request(port: port, "GET", "/api/state", token: c)
        t.check(un?.status == 200 && rc?.status == 401, "POST /api/unpair revokes the caller's own token")
        let re = await Raw.request(port: port, "GET", "/api/state", token: e)
        t.check(re?.status == 200, "other tokens unaffected")
        if let eid = server.pairedRemotes.first(where: { $0.name == "E" })?.id {
            server.revokeRemote(id: eid)
            let re2 = await Raw.request(port: port, "GET", "/api/state", token: e)
            t.check(re2?.status == 401, "revokeRemote(id:) revokes one remote")
        }
    }

    // MARK: - Levels

    static func levels(_ t: TestContext) async {
        t.begin("optional level stream")
        let d = FakeDelegate()
        guard let quiet = try? makeServer(FakeDelegate()), let quietToken = await pair(quiet) else { t.check(false, "server + pairing"); return }
        quiet.publishLevels(RemoteLevels(left: 0.5, right: 0.5))
        let quietState = await Raw.request(port: quiet.port!, "GET", "/api/state", token: quietToken)
        t.check(!((quietState?.json?["capabilities"] as? [String]) ?? []).contains("levels"),
                "a host that did not declare levels never advertises them (even after publishLevels)")
        quiet.stop()
        guard let server = try? makeServer(d, publishesLevels: true), let token = await pair(server) else { t.check(false, "server + pairing"); return }
        defer { server.stop() }
        let port = server.port!
        let first = await Raw.request(port: port, "GET", "/api/state", token: token)
        t.check(((first?.json?["capabilities"] as? [String]) ?? []).contains("levels"),
                "`levels` advertised from the first state when declared by configuration (before any sample)")
        guard let withLevels = await RawSSE.open(port: port, token: token, levels: true),
              let without = await RawSSE.open(port: port, token: token) else { return }
        defer { withLevels.close(); without.close() }
        t.check(server.hasLevelSubscribers, "hasLevelSubscribers while a level stream is open")
        let stop = LockedFlag()
        let srv = server
        Thread.detachNewThread {
            var i = 0
            while !stop.value {
                srv.publishLevels(RemoteLevels(left: Float(i % 100) / 100, right: 0.5))
                i += 1
                usleep(10_000)
            }
        }
        await sleep(seconds: 2.0)
        stop.value = true
        let lv = withLevels.count("levels")
        t.check(lv >= 15 && lv <= 25, "≈10 level events/s on the level stream (\(lv) in 2 s, published at 100/s)")
        t.check(without.count("levels") == 0, "no level events on a plain stream")
        t.check(without.lastState?.capabilities.contains("levels") == true, "`levels` capability on the stream's state too")
        let bytesPerEvent = withLevels.events.first { $0.event.event == "levels" }.map { $0.event.data.utf8.count } ?? 0
        t.measure("level event payload", "\(bytesPerEvent) bytes JSON, ≈10/s, only on ?levels=1 streams")
        withLevels.close()
        _ = await waitUntil(timeout: 1) { !server.hasLevelSubscribers }
        t.check(!server.hasLevelSubscribers, "hasLevelSubscribers false after the level stream closes")
    }

    // MARK: - Stream limit

    static func streamLimit(_ t: TestContext) async {
        t.begin("event stream limit")
        var lim = testLimits()
        lim.maxEventStreams = 4
        let d = FakeDelegate()
        guard let server = try? makeServer(d, limits: lim), let token = await pair(server) else { t.check(false, "server + pairing"); return }
        defer { server.stop() }
        var remoteChanges = 0
        server.onRemotesChange = { remoteChanges += 1 }
        var subs: [RawSSE] = []
        for _ in 0..<4 { if let s = await RawSSE.open(port: server.port!, token: token) { subs.append(s) } }
        let fifth = await RawSSE.open(port: server.port!, token: token, read: false)
        t.check(subs.allSatisfy { $0.status == 200 } && fifth?.status == 503, "4 streams accepted, 5th → 503")
        await sleep(seconds: 0.05)
        t.check(server.connectedRemoteCount == 4 && remoteChanges >= 4, "connectedRemoteCount 4, onRemotesChange fired \(remoteChanges)×")
        subs.forEach { $0.close() }
        fifth?.close()
        let gone = await waitUntil(timeout: 2) { server.connectedRemoteCount == 0 }
        t.check(gone != nil, "count returns to 0 when remotes disconnect")
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
