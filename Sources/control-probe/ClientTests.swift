import ControlKit
import CoreImage
import Darwin
import Foundation
import Network
import SyncCastCore

@MainActor
enum ClientTests {
    static func run(_ t: TestContext) async {
        await nativeClient(t)
        await sliderDrag(t)
        await restart(t)
        await stallDetection(t)
        await bonjour(t)
        qrCode(t)
    }

    // MARK: - QR code

    static func qrCode(_ t: TestContext) {
        t.begin("QR code helper")
        let url = URL(string: "http://Mac-mini.local:47474/#t=_d_CcCxUuyKW56BRzT_K4g")!
        guard let img = ControlQRCode.image(for: url, pixelsPerModule: 6) else { t.check(false, "QR image"); return }
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let decoded = (detector?.features(in: CIImage(cgImage: img)).first as? CIQRCodeFeature)?.messageString
        t.check(decoded == url.absoluteString, "QR (\(img.width)×\(img.height) px) decodes back to the web-remote URL")
        // Quiet zone: count white columns on the middle row.
        if let data = img.dataProvider?.data, let ptr = CFDataGetBytePtr(data) {
            let bpr = img.bytesPerRow, bpp = img.bitsPerPixel / 8, row = img.height / 2
            var white = 0
            while white < img.width, ptr[row * bpr + white * bpp] > 128 { white += 1 }
            t.check(white >= 4 * 6, "quiet zone ≥ 4 modules (\(white / 6) modules)")
        }
    }

    // MARK: - Stall detection

    /// A server that answers the event-stream request, sends one state, then goes silent with the
    /// socket open (what a dead Wi-Fi link or a sleeping sender looks like).
    static func stallDetection(_ t: TestContext) async {
        t.begin("ControlClient stall detection (silent link)")
        let hole = BlackHole()
        guard let port = hole.start() else { t.check(false, "black hole server"); return }
        defer { hole.stop() }
        let client = ControlClient(endpoint: ControlEndpoint(host: "127.0.0.1", port: port), token: "sc1.blackhole-token-xxxxxxxxxxxxxxxx", clientName: "Stall")
        client.stallTimeout = 2
        defer { client.disconnect() }
        client.connect()
        let up = await waitUntil(timeout: 3) { client.connectionState == .connected && client.state?.sourceName == "Black hole" }
        t.check(up != nil, "connected and received a state from the silent server")
        let t0 = HostClock.now()
        let noticed = await waitUntil(timeout: 6) {
            if case .reconnecting = client.connectionState { return true }
            return false
        }
        t.check(noticed != nil, "silent stream detected after \(String(format: "%.1f s", HostClock.now() - t0)) (stallTimeout 2 s) and reconnect started")
        let again = await waitUntil(timeout: 4) { hole.connections >= 2 }
        t.check(again != nil, "client dialled again (\(hole.connections) connections)")
    }

    static func describe(_ s: ControlClient.ConnectionState) -> String {
        switch s {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .needsPairing: return "needsPairing"
        case .reconnecting(let n): return "reconnecting(\(n))"
        }
    }

    // MARK: - End to end

    static func nativeClient(_ t: TestContext) async {
        t.begin("native ControlClient end to end")
        let d = FakeDelegate()
        guard let server = try? makeServer(d) else { t.check(false, "server"); return }
        defer { server.stop() }
        let client = ControlClient(endpoint: ControlEndpoint(host: "127.0.0.1", port: server.port!), clientName: "Probe Satellite")
        defer { client.disconnect() }
        var states: [String] = []
        var tokens: [String?] = []
        var updates = 0
        client.onConnectionStateChange = { states.append(describe($0)) }
        client.onTokenChange = { tokens.append($0) }
        client.onStateChange = { _ in updates += 1 }
        client.connect()
        t.check(client.connectionState == .needsPairing, "without a token: needsPairing")
        do {
            try await client.pair(code: String(format: "%06d", (Int(server.pairingCode)! + 3) % 1_000_000))
            t.check(false, "wrong code must throw")
        } catch let e as ControlClient.PairingError {
            t.check(e == .invalidCode, "wrong code → PairingError.invalidCode")
        } catch { t.check(false, "unexpected error \(error)") }
        let t0 = HostClock.now()
        do { try await client.pair(code: server.pairingCode) } catch { t.check(false, "pairing failed: \(error)") }
        t.check(client.token != nil && tokens.count == 1 && tokens[0] == client.token, "pair(code:) stores the token and reports it via onTokenChange")
        let connected = await waitUntil(timeout: 3) { client.connectionState == .connected && client.state != nil }
        t.check(connected != nil, "connected with state \(String(format: "%.1f ms", (HostClock.now() - t0) * 1000)) after pairing (\(states))")
        t.check(client.state?.speakers.count == 4 && client.state?.senderID == server.senderID, "client state mirrors the sender")
        t.check(server.pairedRemotes.contains { $0.name == "Probe Satellite" }, "sender lists the client by name")

        client.send(.setSpeakerActive(id: "spk-1", active: true))
        t.check(client.state?.speaker("spk-1")?.isActive == true && client.state?.speaker("spk-1")?.state == .connecting,
                "toggle is reflected optimistically (connecting) before the round trip")
        let a1 = await waitUntil(timeout: 1) { d.performed.contains(.setSpeakerActive(id: "spk-1", active: true)) && client.serverState?.speaker("spk-1")?.state == .playing }
        t.check(a1 != nil, "toggle reached the delegate and the confirmed state came back")
        client.send(.setMasterVolume(0.42))
        let a2 = await waitUntil(timeout: 1) { abs(d.state.masterVolume - 0.42) < 0.0001 }
        t.check(a2 != nil, "master volume reached the delegate")
        client.send(.setSpeakerVolume(id: "spk-3", volume: 0.12))
        let a3 = await waitUntil(timeout: 1) { d.state.speaker("spk-3")?.volume == 0.12 }
        t.check(a3 != nil, "speaker volume reached the delegate")

        var lat: [Double] = []
        for i in 0..<15 {
            let name = "Station \(i)"
            let s0 = HostClock.now()
            d.change { $0.sourceName = name }
            if await waitUntil(timeout: 1, { client.state?.sourceName == name }) != nil { lat.append(HostClock.now() - s0) }
            await sleep(seconds: 0.07)
        }
        t.check(lat.count == 15, "sender-side changes reach the client")
        t.measure("sender change → ControlClient.onStateChange", Stats(lat).summaryMS)

        client.wantsLevels = true
        let stop = LockedFlag()     // (levels flow to subscribers whether or not the host declared them)
        let srv = server
        Thread.detachNewThread { while !stop.value { srv.publishLevels(RemoteLevels(left: 0.3, right: Float.random(in: 0...1))); usleep(20_000) } }
        var levelCount = 0
        client.onLevels = { _ in levelCount += 1 }
        _ = await waitUntil(timeout: 2) { client.connectionState == .connected && levelCount > 0 }
        let l0 = levelCount
        await sleep(seconds: 1.5)
        stop.value = true
        t.check(levelCount - l0 >= 10, "levels delivered to the client (\(levelCount - l0) in 1.5 s)")
        client.wantsLevels = false

        server.revokeAllRemotes()
        let revoked = await waitUntil(timeout: 2) { client.connectionState == .needsPairing }
        t.check(revoked != nil && client.token == nil && tokens.last == .some(nil), "revocation → needsPairing, onTokenChange(nil)")
        t.check(updates > 0, "onStateChange fired \(updates)×")
    }

    // MARK: - Slider drag / echo suppression

    static func sliderDrag(_ t: TestContext) async {
        t.begin("ControlClient slider drag (coalescing + no echo jumps)")
        let d = FakeDelegate()
        guard let server = try? makeServer(d), let token = await pair(server) else { t.check(false, "server"); return }
        defer { server.stop() }
        let client = ControlClient(endpoint: ControlEndpoint(host: "127.0.0.1", port: server.port!), token: token, clientName: "Drag")
        defer { client.disconnect() }
        client.connect()
        _ = await waitUntil(timeout: 3) { client.connectionState == .connected && client.state != nil }

        var seenLocal: [Float] = []
        var staleServerPushes = 0
        var lastServerRevision: UInt64 = 0
        client.onStateChange = { s in
            if let v = s?.speaker("spk-0")?.volume { seenLocal.append(v) }
            if let ss = client.serverState, ss.revision != lastServerRevision {
                lastServerRevision = ss.revision
                if let sv = ss.speaker("spk-0")?.volume, let lv = s?.speaker("spk-0")?.volume, sv + 0.001 < lv { staleServerPushes += 1 }
            }
        }
        d.resetCounters()
        let pushes0 = client.statistics.stateEvents
        let steps = 120
        let start = HostClock.now()
        for i in 1...steps {
            client.send(.setSpeakerVolume(id: "spk-0", volume: Float(i) / Float(steps)))
            let next = start + Double(i) / 120.0
            await sleep(seconds: next - HostClock.now())
        }
        let settled = await waitUntil(timeout: 2) { d.state.speaker("spk-0")?.volume == 1 && client.serverState?.speaker("spk-0")?.volume == 1 }
        await sleep(seconds: 0.3)
        var monotonic = true
        for i in 1..<max(1, seenLocal.count) where seenLocal[i] + 0.0001 < seenLocal[i - 1] { monotonic = false }
        t.check(settled != nil, "delegate and pushed state end at 1.0")
        t.check(monotonic, "slider value never jumped backwards during the drag (\(seenLocal.count) UI updates)")
        t.check(staleServerPushes > 0, "\(staleServerPushes) pushes carried an older value than the slider and were suppressed")
        let st = client.statistics
        t.check(st.commandsSent < steps / 2, "client coalesced \(steps) slider steps into \(st.commandsSent) requests")
        t.measure("ControlClient 120 Hz drag (120 steps / 1 s)",
                  "send() \(steps) → HTTP requests \(st.commandsSent) → delegate calls \(d.performed.count) → pushes \(client.statistics.stateEvents - pushes0); \(staleServerPushes) stale echoes suppressed")

        // Another remote moves the same slider afterwards: the server wins once we are idle.
        await sleep(seconds: client.holdAfterAck + 0.1)
        _ = await Raw.request(port: server.port!, "POST", "/api/command", token: token, body: #"{"type":"setSpeakerVolume","id":"spk-0","volume":0.2}"#)
        let other = await waitUntil(timeout: 1) { client.state?.speaker("spk-0")?.volume == 0.2 }
        t.check(other != nil, "a change from another remote shows up once this client is idle")
    }

    // MARK: - Restart

    static func restart(_ t: TestContext) async {
        t.begin("reconnect after sender restart")
        let storage = ControlCredentialStorage.inMemory()
        let d1 = FakeDelegate()
        guard let s1 = try? makeServer(d1, storage: storage), let token = await pair(s1) else { t.check(false, "server"); return }
        let port = s1.port!
        let id1 = s1.senderID
        let client = ControlClient(endpoint: ControlEndpoint(host: "127.0.0.1", port: port), token: token, clientName: "Restart")
        defer { client.disconnect() }
        var states: [String] = []
        client.onConnectionStateChange = { states.append(describe($0)) }
        client.connect()
        _ = await waitUntil(timeout: 3) { client.connectionState == .connected && client.state != nil }
        let t0 = HostClock.now()
        s1.stop()
        let noticed = await waitUntil(timeout: 2) {
            if case .reconnecting = client.connectionState { return true }
            return false
        }
        t.check(noticed != nil, "client notices the sender going away (\(noticed.map { String(format: "%.1f ms", $0 * 1000) } ?? "-"))")
        await sleep(seconds: 1.0)
        let d2 = FakeDelegate()
        d2.state.sourceName = "After restart"
        let t1 = HostClock.now()
        guard let s2 = try? makeServer(d2, storage: storage, port: port) else { t.check(false, "restart on port \(port)"); return }
        defer { s2.stop() }
        t.check(s2.port == port && s2.senderID == id1, "sender restarted on the same port with the same identity")
        let back = await waitUntil(timeout: 10) { client.connectionState == .connected && client.state?.sourceName == "After restart" }
        t.check(back != nil, "client reconnected with its stored token")
        t.measure("restart recovery", String(format: "down %.2f s; reconnected %.0f ms after the new server started (backoff %@)",
                                             t1 - t0, (back ?? -1) * 1000, states.filter { $0.hasPrefix("reconnecting") }.joined(separator: ",")))
        client.send(.setMasterVolume(0.61))
        let ok = await waitUntil(timeout: 1) { abs(d2.state.masterVolume - 0.61) < 0.0001 }
        t.check(ok != nil, "commands work after the reconnect")
    }

    // MARK: - Bonjour

    static func resolveOverLoopback(name: String, type: String, domain: String) async -> (host: String, port: UInt16)? {
        await withCheckedContinuation { cont in
            let params = NWParameters.tcp
            params.requiredInterfaceType = .loopback
            let conn = NWConnection(to: .service(name: name, type: type, domain: domain, interface: nil), using: params)
            let done = LockedFlag()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard !done.value else { return }
                    done.value = true
                    var out: (String, UInt16)?
                    if case .hostPort(let h, let p)? = conn.currentPath?.remoteEndpoint {
                        switch h {
                        case .ipv4(let a): out = ("\(a)", p.rawValue)
                        case .ipv6(let a): out = ("\(a)".split(separator: "%").first.map(String.init) ?? "::1", p.rawValue)
                        default: out = nil
                        }
                    }
                    conn.cancel()
                    cont.resume(returning: out)
                case .failed, .waiting:
                    guard !done.value else { return }
                    done.value = true
                    conn.cancel()
                    cont.resume(returning: nil)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                guard !done.value else { return }
                done.value = true
                conn.cancel()
                cont.resume(returning: nil)
            }
        }
    }

    static func bonjour(_ t: TestContext) async {
        t.begin("Bonjour advertise + browse round trip")
        let d = FakeDelegate()
        let name = "SyncCast Probe \(Int.random(in: 1000...9999))"
        let t0 = HostClock.now()
        guard let server = try? makeServer(d, name: name, advertise: true) else { t.check(false, "server"); return }
        defer { server.stop() }
        let browser = ControlBrowser()
        var changes = 0
        browser.onChange = { _ in changes += 1 }
        browser.start()
        defer { browser.stop() }
        let found = await waitUntil(timeout: 10, interval: 0.01) { browser.endpoints.contains { $0.id == server.senderID } }
        let ep = browser.endpoints.first { $0.id == server.senderID }
        t.check(found != nil, "browser found the sender by its id in \(String(format: "%.0f ms", (HostClock.now() - t0) * 1000)) (\(browser.lastError ?? "no error"))")
        guard let ep else { return }
        t.check(ep.name == server.advertisedName && ep.protocolVersion == 1, "endpoint name \"\(ep.name)\", protocol v\(ep.protocolVersion ?? 0)")
        if case .service = ep.address { t.check(true, "endpoint is a Bonjour service (resolved on each connect)") }
        t.measure("Bonjour discovery", String(format: "%.0f ms from server start to ControlBrowser result", (found ?? 0) * 1000 + 0))

        // The macOS Application Firewall (enabled here, stealth mode) silently drops incoming LAN
        // connections to this unsigned probe binary, so a same-host connection to the service's
        // LAN address cannot succeed. Resolve the discovered service over loopback instead: this
        // still exercises advertise → browse → SRV/TXT resolve → connect → pair → stream.
        guard case .service(let sname, let stype, let sdomain) = ep.address else { return }
        let resolved = await resolveOverLoopback(name: sname, type: stype, domain: sdomain)
        t.check(resolved?.port == server.port, "service resolves to the server's port \(resolved.map { "\($0.host):\($0.port)" } ?? "-")")
        guard let resolved else { return }
        let client = ControlClient(endpoint: ControlEndpoint(id: ep.id, name: ep.name, address: .host(resolved.host, port: resolved.port)),
                                   clientName: "Bonjour Client")
        defer { client.disconnect() }
        client.connect()
        let c0 = HostClock.now()
        do { try await client.pair(code: server.pairingCode) } catch { t.check(false, "pair over Bonjour endpoint: \(error.localizedDescription)") }
        let up = await waitUntil(timeout: 5) { client.connectionState == .connected && client.state != nil }
        t.check(up != nil, "paired + connected through the discovered service (\(String(format: "%.0f ms", (HostClock.now() - c0) * 1000)))")
        client.send(.setSpeakerActive(id: "spk-2", active: true))
        let applied = await waitUntil(timeout: 2) { d.performed.contains(.setSpeakerActive(id: "spk-2", active: true)) }
        t.check(applied != nil, "command over the Bonjour-resolved connection reached the delegate")
        let s0 = HostClock.now()
        server.stop()
        let gone = await waitUntil(timeout: 15, interval: 0.02) { !browser.endpoints.contains { $0.id == server.senderID } }
        t.check(gone != nil, "browser drops the sender after it stops (\(String(format: "%.0f ms", (HostClock.now() - s0) * 1000)))")
        t.check(changes >= 2, "onChange fired \(changes)×")
    }
}

/// Minimal POSIX server for the stall test.
final class BlackHole: @unchecked Sendable {
    private var fd: Int32 = -1
    private let lock = NSLock()
    private var _connections = 0
    private var clients: [Int32] = []
    private var stopped = false
    var connections: Int { lock.lock(); defer { lock.unlock() }; return _connections }

    func start() -> UInt16? {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0, listen(fd, 8) == 0 else { return nil }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        let listenFD = fd
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(listenFD, nil, nil)
                guard let self, c >= 0 else { return }
                self.lock.lock(); self._connections += 1; self.clients.append(c); let s = self.stopped; self.lock.unlock()
                if s { Darwin.close(c); return }
                var buf = [UInt8](repeating: 0, count: 4096)
                _ = recv(c, &buf, buf.count, 0)
                let state = #"{"senderID":"bh","senderName":"Black hole","revision":1,"sourceName":"Black hole","sourceDetail":"","isCapturing":false,"masterVolume":0.5,"speakers":[],"capabilities":[]}"#
                let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\nevent: state\nid: 1\ndata: \(state)\n\n"
                _ = reply.withCString { send(c, $0, strlen($0), 0) }
                // …and then nothing, with the socket left open.
            }
        }
        return UInt16(bigEndian: bound.sin_port)
    }

    func stop() {
        lock.lock(); stopped = true; let all = clients; clients.removeAll(); lock.unlock()
        all.forEach { Darwin.close($0) }
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}
