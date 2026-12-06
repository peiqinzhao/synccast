import Foundation
import SyncCastCore

/// AirPlay 2 control plane for realtime audio:
///
///   GET /info → pairing (pair-verify with stored keys; transient pair-setup; or pair-setup with
///   the receiver's on-screen code / password, then pair-verify) → everything else encrypted
///   (HAP framing) → SETUP {timingProtocol NTP, timingPort} → event channel → SETUP {streams:
///   [type 96, ALAC, shk]} → RECORD → SET_PARAMETER volume; then FLUSH, POST /feedback,
///   TEARDOWN.
///
/// Audio then flows through the same `RTPStreamer` as classic RAOP: RTP packets (ChaCha20-
/// Poly1305 instead of AES), 0xd4 sync packets on the control port, NTP timing replies and
/// resends — the receiver is told `timingProtocol: NTP`, so frame → time travels exactly as in
/// RAOP (see TimingModel.swift). No FairPlay and no MFi authentication are used.
final class AirPlay2ControlSession: AirPlayControlSession {
    let device: AirPlayDevice
    let options: AirPlaySinkOptions
    let pairing: AirPlay2PairingContext
    let protocolName = "AirPlay 2"
    var keepAliveInterval: Double { AirPlayTuning.feedbackInterval }

    private let abortLock = NSLock()
    private var aborted = false
    private var tcp: TCPByteStream?
    private var client: RTSPClient?
    private var resuming: PendingPairing?
    private var sessionURL = ""
    private var tornDown = false
    private var encrypted = false
    private var events: AirPlayEventChannel?
    private var sharedSecret: [UInt8] = []
    private let sessionID = UInt32.random(in: 1...UInt32.max)
    private let clientInstance: String
    private let activeRemote = UInt32.random(in: 1...UInt32.max)
    /// GET /info reply (diagnostics).
    private(set) var info: [String: Any] = [:]
    /// Stream SETUP reply `arrivalToRenderLatencyMs`, seconds, if the receiver states it.
    private(set) var arrivalToRenderLatency: Double?
    /// Host times of the session SETUP request / answer and of pair-verify completion (diagnostics).
    private(set) var verifiedAt: Double?
    private(set) var setupSessionSentAt: Double?
    private(set) var setupSessionAnsweredAt: Double?
    private var streamSetUp = false
    /// A request timed out while the receiver may still be working on it: TEARDOWN must outwait it.
    private var hadTimedOutRequest = false
    private let pendingLock = NSLock()
    private var pending: (label: String, since: Double)?

    /// The request we are waiting on and since when (for "slow to answer" notes).
    var pendingRequest: (label: String, since: Double)? {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return pending
    }
    private(set) var setupReplies: [String] = []

    init(device: AirPlayDevice, options: AirPlaySinkOptions, pairing: AirPlay2PairingContext, resuming: PendingPairing?) {
        self.device = device
        self.options = options
        self.pairing = pairing
        self.resuming = resuming
        clientInstance = Net.randomBytes(8).map { String(format: "%02X", $0) }.joined()
    }

    // MARK: AirPlayControlSession

    var isAlive: Bool {
        guard let tcp, !tornDown else { return false }
        return !tcp.peerHasClosed()
    }

    var lastRTT: Double { client?.lastRTT ?? 0 }

    var isAborted: Bool {
        abortLock.lock(); defer { abortLock.unlock() }
        return aborted
    }

    func abort() {
        abortLock.lock()
        aborted = true
        let s = tcp
        abortLock.unlock()
        s?.abort()
        events?.close()
    }

    private func checkAborted() throws {
        if isAborted { throw AirPlayError.cancelled }
    }

    func connect(stream: TCPByteStream, localControlPort: UInt16, localTimingPort: UInt16,
                 firstSequence: UInt16, firstRTPTime: UInt32) throws -> NegotiatedStream {
        abortLock.lock()
        tcp = stream
        let wasAborted = aborted
        abortLock.unlock()
        if wasAborted { stream.abort(); throw AirPlayError.cancelled }

        guard let local = stream.localAddress, let remote = stream.remoteAddress else {
            throw AirPlayError.socketError("no socket addresses")
        }
        sessionURL = local.isIPv6 ? "rtsp://[\(local.ipString)]/\(sessionID)" : "rtsp://\(local.ipString)/\(sessionID)"
        var notes: [String] = []

        let rtsp0: RTSPClient
        if let pending = resuming {
            rtsp0 = pending.rtsp
            info = pending.info
        } else {
            rtsp0 = makeClient(stream)
            do {
                info = try fetchInfo(rtsp0)
            } catch AirPlayError.passwordRequired {
                throw AirPlayError.pairingRequired(.password)
            } catch {
                info = [:]
            }
        }
        client = rtsp0
        if let flags = info["statusFlags"] as? Int { notes.append(String(format: "info statusFlags 0x%x", flags)) }
        if let sv = info["sourceVersion"] as? String { notes.append("receiver srcvers \(sv)") }
        try checkAborted()

        // ---- pairing → encrypted control channel (may move to a fresh connection)
        let rtsp = try establishPairing(rtsp0, remote: remote)
        client = rtsp
        resuming = nil
        notes.append("pairing: \(pairing.method)")
        try checkAborted()

        let identity = try pairing.store.identity()
        // ---- SETUP (session): NTP timing
        let sessionBody: [String: Any] = [
            "deviceID": identity.deviceIDString,
            "macAddress": identity.deviceIDString,
            "sessionUUID": UUID().uuidString,
            "timingPort": Int(localTimingPort),
            "timingProtocol": "NTP",
            "name": options.senderName,
            // This Mac, truthfully (some receivers like to see a model / OS).
            "model": Self.sysctlString("hw.model") ?? "Mac",
            "osName": "macOS",
            "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "osBuildVersion": Self.sysctlString("kern.osversion") ?? "",
            "isMultiSelectAirPlay": true,
            "groupContainsGroupLeader": false,
            "senderSupportsRelay": false,
            "statsCollectionEnabled": false,
        ]
        verifiedAt = HostClock.now()
        setupSessionSentAt = verifiedAt
        var r = try timed("SETUP (session)") {
            try rtsp.request("SETUP", uri: sessionURL, headers: [("Content-Type", Self.plistType)],
                             body: try Self.plist(sessionBody), timeout: AirPlayTuning.airPlay2SetupTimeout)
        }
        setupSessionAnsweredAt = HostClock.now()
        try expectOK(r, "SETUP (session)")
        let sessionReply = Self.parsePlist(r.body) ?? [:]
        setupReplies.append("session: \(Self.describe(sessionReply))")
        try checkAborted()

        if let eventPort = Self.int(sessionReply["eventPort"]), eventPort > 0 {
            var addr = remote
            addr.port = UInt16(eventPort)
            do {
                events = try AirPlayEventChannel(address: addr, secret: sharedSecret, timeout: options.connectTimeout)
                notes.append("event channel :\(eventPort)")
            } catch {
                notes.append("event channel :\(eventPort) failed (\(error))")
                Log.warn("airplay", "\(device.name): event channel: \(error)")
            }
        }
        try checkAborted()

        // ---- SETUP (stream): realtime, ALAC (or L16), ChaCha20-Poly1305 with our key
        let shk = Net.randomBytes(32)
        let encoder: AudioPacketEncoder
        let ct: Int, audioFormat: Int
        switch options.codec {
        case .pcm:
            encoder = L16Encoder(); ct = 1; audioFormat = 0x800
        case .alacUncompressed:
            encoder = UncompressedALACEncoder(); ct = 2; audioFormat = 0x40000
        case .alac:
            encoder = AppleALACEncoder() ?? UncompressedALACEncoder(); ct = 2; audioFormat = 0x40000
        }
        let stream: [String: Any] = [
            "audioFormat": audioFormat,
            "audioMode": "default",
            "controlPort": Int(localControlPort),
            "ct": ct,
            "isMedia": true,
            // The receiver's minimum / maximum buffering in frames. latencyMin = 11025 = the K
            // of the sync-packet model, so a receiver that applies latencyMin instead of the
            // fixed RAOP offset renders the same frame at the same instant.
            "latencyMax": options.airPlay2LatencyMax,
            "latencyMin": AirPlayTimingProfile.classicDefault.renderOffsetFrames,
            "shk": Data(shk),
            "spf": RAOPFormat.framesPerPacket,
            "sr": RAOPFormat.sampleRate,
            "type": 96,
            "supportsDynamicStreamID": false,
            "streamConnectionID": Int(sessionID),
        ]
        r = try timed("SETUP (stream)") {
            try rtsp.request("SETUP", uri: sessionURL, headers: [("Content-Type", Self.plistType)],
                             body: try Self.plist(["streams": [stream]]), timeout: AirPlayTuning.airPlay2SetupTimeout)
        }
        try expectOK(r, "SETUP (stream)")
        streamSetUp = true
        let streamReply = Self.parsePlist(r.body) ?? [:]
        setupReplies.append("stream: \(Self.describe(streamReply))")
        guard let s0 = (streamReply["streams"] as? [Any])?.first as? [String: Any],
              let dataPort = Self.int(s0["dataPort"]), let controlPort = Self.int(s0["controlPort"]),
              dataPort > 0, controlPort > 0 else {
            throw AirPlayError.protocolError("stream SETUP reply without ports: \(Self.describe(streamReply))")
        }
        notes.append("data :\(dataPort) control :\(controlPort)")
        // Apple TV (tvOS 18.3) answers e.g. arrivalToRenderLatencyMs: 108 — the least time a packet
        // must be in hand before it is rendered.
        if let ms = Self.int(s0["arrivalToRenderLatencyMs"]) {
            arrivalToRenderLatency = Double(ms) / 1000
            notes.append("arrivalToRenderLatencyMs \(ms)")
        }
        try checkAborted()

        // ---- RECORD
        r = try timed("RECORD") { try rtsp.request("RECORD", uri: sessionURL, timeout: AirPlayTuning.airPlay2RecordTimeout) }
        try expectOK(r, "RECORD")
        let audioLatency = r.header("Audio-Latency").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if let audioLatency { notes.append("Audio-Latency \(audioLatency)") }

        var receiverAddress = remote
        receiverAddress.port = UInt16(dataPort)
        return NegotiatedStream(receiverAddress: receiverAddress, audioPort: UInt16(dataPort), controlPort: UInt16(controlPort),
                                timingPort: Self.int(sessionReply["timingPort"]).map { UInt16(truncatingIfNeeded: $0) } ?? 0,
                                encoder: encoder, cipher: ChaChaPayloadCipher(key: shk),
                                firstSequence: firstSequence, firstRTPTime: firstRTPTime, ssrc: sessionID,
                                audioLatencyFrames: audioLatency, encrypted: true, notes: notes, cipherName: "ChaCha20-Poly1305")
    }

    func flush(nextSequence: UInt16, nextRTPTime: UInt32) throws {
        guard let client else { throw AirPlayError.connectionClosed("not connected") }
        let r = try client.request("FLUSH", uri: sessionURL, headers: [("RTP-Info", "seq=\(nextSequence);rtptime=\(nextRTPTime)")])
        try expectOK(r, "FLUSH")
    }

    func setVolume(_ airplayDB: Double) throws {
        guard let client else { throw AirPlayError.connectionClosed("not connected") }
        let body = String(format: "volume: %.6f\r\n", airplayDB)
        let r = try client.request("SET_PARAMETER", uri: sessionURL, headers: [("Content-Type", "text/parameters")],
                                   body: Array(body.utf8))
        try expectOK(r, "SET_PARAMETER")
    }

    /// POST /feedback: the realtime-stream keep-alive senders repeat every couple of seconds.
    func keepAlive() throws -> Double {
        guard let client else { throw AirPlayError.connectionClosed("not connected") }
        let r = try client.request("POST", uri: "/feedback")
        try expectOK(r, "POST /feedback")
        return client.lastRTT
    }

    /// Ends the session on the receiver: TEARDOWN of the stream (if one was set up), then of the
    /// session (an empty dictionary ends it, as iOS does), then the event channel, then the
    /// connection. Runs on its own thread with generous deadlines — a macOS receiver can take
    /// seconds, and when one of our requests timed out the receiver is still working on it and
    /// answers that first (RTSP answers in order) — so the receiver is never left with a session
    /// whose sender just vanished. The caller waits at most `AirPlayTuning.teardownWait`.
    func teardown() {
        guard !tornDown else { return }
        tornDown = true
        let client = self.client, tcp = self.tcp, events = self.events
        let url = sessionURL, stream = streamSetUp, stale = hadTimedOutRequest, name = device.name
        guard let client, let tcp, encrypted, !tcp.peerHasClosed() else {
            events?.close()
            tcp?.abort()
            return
        }
        let budget = stale ? AirPlayTuning.airPlay2SetupTimeout : AirPlayTuning.teardownTimeout
        let done = DispatchSemaphore(value: 0)
        let t = Thread {
            let t0 = HostClock.now()
            var outcome: [String] = []
            func send(_ what: String, _ body: [String: Any]) {
                let left = max(0.5, budget - (HostClock.now() - t0))
                guard let b = try? Self.plist(body) else { return }
                do {
                    let r = try client.request("TEARDOWN", uri: url, headers: [("Content-Type", Self.plistType)], body: b, timeout: left)
                    outcome.append(String(format: "%@ %d (%.0f ms)", what, r.statusCode, (HostClock.now() - t0) * 1000))
                } catch {
                    outcome.append(String(format: "%@ no answer (%.0f ms)", what, (HostClock.now() - t0) * 1000))
                }
            }
            if stream { send("stream", ["streams": [["type": 96]]]) }
            send("session", [String: Any]())
            events?.close()
            tcp.abort()
            Log.info("airplay", "\(name): TEARDOWN " + outcome.joined(separator: ", ") + (stale ? " (after a timed-out request)" : ""))
            done.signal()
        }
        t.name = "synccast.airplay.teardown"
        t.start()
        if done.wait(timeout: .now() + AirPlayTuning.teardownWait) == .timedOut {
            Log.info("airplay", "\(name): TEARDOWN continues in the background (receiver slow to answer)")
        }
    }

    var eventCount: Int { events?.received ?? 0 }
    var eventSummary: [String] { events?.summary ?? [] }

    // MARK: - Pairing

    private func post(_ rtsp: RTSPClient, _ path: String, _ body: [UInt8]?, hkp: Int, timeout: Double = 10,
                      label: String? = nil) throws -> RTSPResponse {
        let headers = [("X-Apple-HKP", String(hkp)), ("Content-Type", "application/octet-stream")]
        let t = HostClock.now()
        pendingLock.lock(); pending = (label ?? "POST \(path)", t); pendingLock.unlock()
        defer { pendingLock.lock(); pending = nil; pendingLock.unlock() }
        let r: RTSPResponse
        do {
            r = try rtsp.request("POST", uri: path, headers: headers, body: body, timeout: timeout)
        } catch {
            pairing.note(String(format: "%@ → no answer (%@) after %.0f ms", label ?? "POST \(path)", "\(error)", (HostClock.now() - t) * 1000))
            throw error
        }
        var line = String(format: "%@ → %d %@ (%d bytes, %.0f ms)", label ?? "POST \(path)", r.statusCode, r.reason, r.body.count,
                          (HostClock.now() - t) * 1000)
        if let tlv = TLV8.decode(r.body), let e = tlv[.error]?.first { line += " TLV error \(e)" }
        pairing.note(line)
        return r
    }

    /// Runs a request; a timeout or transport error is noted with the elapsed time before rethrowing.
    private func timed(_ label: String, _ body: () throws -> RTSPResponse) throws -> RTSPResponse {
        let t = HostClock.now()
        pendingLock.lock(); pending = (label, t); pendingLock.unlock()
        defer { pendingLock.lock(); pending = nil; pendingLock.unlock() }
        do {
            let r = try body()
            let ms = (HostClock.now() - t) * 1000
            if ms > 3000 { pairing.note(String(format: "%@ answered after %.0f ms (slow receiver)", label, ms)) }
            return r
        } catch {
            if case AirPlayError.timeout = error { hadTimedOutRequest = true }
            pairing.note(String(format: "%@ → no answer (%@) after %.0f ms", label, "\(error)", (HostClock.now() - t) * 1000))
            throw error
        }
    }

    private func makeClient(_ stream: TCPByteStream) -> RTSPClient {
        let rtsp = RTSPClient(stream: stream, timeout: options.requestTimeout)
        // Some password-protected receivers answer 401 + Digest instead of using the password as
        // the pairing secret; owntone's AirPlay 2 sender then authenticates with an empty user.
        if let pw = pairing.password, !pw.isEmpty { rtsp.credentials = .init(password: pw, username: "") }
        rtsp.setCommonHeader("User-Agent", options.airPlay2UserAgent)
        if options.airPlay2SendsDACPHeaders {
            rtsp.setCommonHeader("Client-Instance", clientInstance)
            rtsp.setCommonHeader("DACP-ID", clientInstance)
            rtsp.setCommonHeader("Active-Remote", String(activeRemote))
        }
        rtsp.setCommonHeader("X-Apple-Client-Name", options.senderName)
        return rtsp
    }

    /// After pair-setup, pair-verify runs on a new connection — what the reference senders do
    /// (pairing and playback are separate sessions there); the setup connection is closed.
    private func freshConnection(to remote: SocketAddress) throws -> RTSPClient {
        tcp?.abort()
        let stream = try TCPByteStream(connectTo: remote, timeout: options.connectTimeout)
        abortLock.lock()
        tcp = stream
        let wasAborted = aborted
        abortLock.unlock()
        if wasAborted { stream.abort(); throw AirPlayError.cancelled }
        guard let local = stream.localAddress else { throw AirPlayError.socketError("no local address") }
        sessionURL = local.isIPv6 ? "rtsp://[\(local.ipString)]/\(sessionID)" : "rtsp://\(local.ipString)/\(sessionID)"
        pairing.note("pairing stored; verifying on a new connection to \(remote)")
        return makeClient(stream)
    }

    private func establishPairing(_ rtsp: RTSPClient, remote: SocketAddress) throws -> RTSPClient {
        let store = pairing.store
        let identity = try store.identity()
        let flags = Self.int(info["statusFlags"]).map { UInt64($0) } ?? device.statusFlags
        let wantsCode = flags & 0x8 != 0 || flags & 0x200 != 0
        let wantsPassword = flags & 0x80 != 0

        if let pending = resuming {
            guard let code = pending.submittedCode else {
                // Still waiting for the user: keep the receiver showing its code.
                AirPlayPairingRegistry.putBack(pending)
                resuming = nil
                tcp = nil
                throw AirPlayError.pairingRequired(.onScreenCode)
            }
            pairing.note("continuing the pairing parked \(String(format: "%.0f", HostClock.now() - pending.parkedAt)) s ago with the entered code")
            try pairSetup(rtsp, code: code, identity: identity, kind: .onScreenCode)
            let fresh = try freshConnection(to: remote)
            try pairVerifyAndEncrypt(fresh, identity: identity)
            pairing.method = "pair-setup with the on-screen code, then pair-verify"
            return fresh
        }

        if let known = store.receiver(deviceID: device.id) {
            do {
                try pairVerifyAndEncrypt(rtsp, identity: identity, receiver: known)
                pairing.method = "pair-verify with stored keys (paired \(Self.dateString(known.pairedAt)))"
                return rtsp
            } catch let e as HAPPairingError {
                switch e {
                case .receiver(_, let code, _) where code == TLV8.ErrorCode.authentication.rawValue:
                    break
                case .badSignature:
                    break
                default:
                    // Our side could not parse something: keep the keys, report the problem.
                    throw AirPlayError.protocolError("pair-verify: \(e)")
                }
                // The receiver no longer knows this Mac (pairing removed on its side).
                pairing.note("pair-verify with stored keys refused (\(e)); forgetting them")
                try? store.removeReceiver(deviceID: device.id)
                guard tcp.map({ !$0.peerHasClosed() }) ?? false else {
                    throw AirPlayError.pairingRequired(wantsPassword && !wantsCode ? .password : .onScreenCode)
                }
            }
        }

        if !wantsCode && !wantsPassword || pairing.forceTransientAttempt {
            switch try transientPairSetup(rtsp) {
            case .paired:
                return rtsp
            case .refused(let why):
                pairing.transientOutcome = "refused: \(why)"
                pairing.note("transient pairing refused: \(why)")
                if !wantsCode && !wantsPassword {
                    if why.contains("RTSP 403") { throw refusedAccess("transient pair-setup → 403") }
                    throw AirPlayError.unsupportedDevice("\(device.name) refused transient pairing (\(why))")
                }
                // The refused attempt may have closed the connection; park a fresh one instead.
                if tcp?.peerHasClosed() ?? true {
                    throw AirPlayError.connectionClosed("speaker closed the connection after refusing transient pairing")
                }
            }
        }

        if wantsPassword && !wantsCode {
            guard let password = pairing.password, !password.isEmpty else { throw AirPlayError.pairingRequired(.password) }
            try pairSetup(rtsp, code: password, identity: identity, kind: .password)
            let fresh = try freshConnection(to: remote)
            try pairVerifyAndEncrypt(fresh, identity: identity)
            pairing.method = "pair-setup with the password, then pair-verify"
            return fresh
        }

        // On-screen code.
        guard pairing.allowCodePrompt else {
            pairing.note("a pairing code is needed but prompting is not allowed for this attempt")
            throw AirPlayError.pairingRequired(.onScreenCode)
        }
        // A Mac receiver takes 8 s and more to put its code on screen (measured 8.05 s; the first
        // attempt after its settings changed exceeded 10 s).
        let r = try post(rtsp, "/pair-pin-start", nil, hkp: 3, timeout: AirPlayTuning.pinStartTimeout, label: "POST /pair-pin-start")
        guard r.statusCode == 200 else {
            if r.statusCode == 403 { logUnexpected(r, "POST /pair-pin-start"); throw refusedAccess("/pair-pin-start → 403") }
            try expectOK(r, "POST /pair-pin-start")
            throw AirPlayError.protocolError("unreachable")
        }
        guard let tcp else { throw AirPlayError.connectionClosed("no connection") }
        let pending = PendingPairing(deviceID: device.id, stream: tcp, rtsp: rtsp, address: remote, info: info,
                                     timeout: pairing.codeTimeout)
        AirPlayPairingRegistry.park(pending)
        self.tcp = nil      // owned by the registry now; teardown must not close it
        pairing.note("the speaker now shows a pairing code; connection parked for \(Int(pairing.codeTimeout)) s")
        throw AirPlayError.pairingRequired(.onScreenCode)
    }

    /// 403 to every pairing route: the receiver admits only its owner's devices.
    private func refusedAccess(_ evidence: String) -> AirPlayError {
        let ownerOnly = device.airPlay2Pairing == .ownerAccountOnly
        pairing.note("pairing refused (\(evidence))" + (ownerOnly ? "; the receiver advertises act=2 (Current User)" : ""))
        if ownerOnly {
            return .unsupportedDevice("\(device.name) only accepts AirPlay from devices signed in to its owner's Apple Account. "
                                      + "On that Mac, set System Settings › General › AirDrop & Handoff › Allow AirPlay for "
                                      + "to “Anyone on the Same Network”, then pair once with the code it shows.")
        }
        return .unsupportedDevice("\(device.name) refuses pairing with this Mac (\(evidence)); check its AirPlay access settings.")
    }

    private enum TransientResult { case paired, refused(String) }

    private func transientPairSetup(_ rtsp: RTSPClient) throws -> TransientResult {
        for attempt in 0..<3 {
            var setup = HAPPairSetupClient(code: "3939", transient: true)
            let r1 = try post(rtsp, "/pair-setup", setup.m1(), hkp: 4, label: "transient pair-setup M1")
            guard r1.statusCode == 200 else { return .refused("M1 → RTSP \(r1.statusCode) \(r1.reason)") }
            let m3: [UInt8]
            do {
                m3 = try setup.m3(fromM2: r1.body)
            } catch SRPError.ambiguousEncoding {
                pairing.note("transient M2 has a leading-zero value; restarting (attempt \(attempt + 1))")
                continue
            } catch let e as HAPPairingError {
                return .refused("M2: \(e)")
            }
            let r3 = try post(rtsp, "/pair-setup", m3, hkp: 4, label: "transient pair-setup M3")
            guard r3.statusCode == 200 else { return .refused("M3 → RTSP \(r3.statusCode) \(r3.reason)") }
            do {
                try setup.verifyM4(r3.body)
            } catch let e as HAPPairingError {
                return .refused("M4: \(e)")
            }
            sharedSecret = setup.sessionKey
            try enableEncryption(rtsp)
            pairing.transientOutcome = "accepted"
            pairing.method = "transient pair-setup (no code)"
            return .paired
        }
        return .refused("no unambiguous SRP exchange after 3 tries")
    }

    /// Full pair-setup with `code` (on-screen code or password); stores the receiver's identity.
    private func pairSetup(_ rtsp: RTSPClient, code: String, identity: AirPlayPairingIdentity, kind: AirPlayCredentialKind) throws {
        for attempt in 0..<4 {
            var setup = HAPPairSetupClient(code: code, transient: false)
            let r1 = try post(rtsp, "/pair-setup", setup.m1(), hkp: 3, label: "pair-setup M1")
            guard r1.statusCode == 200 else { try expectOK(r1, "pair-setup M1"); return }
            let m3: [UInt8]
            do {
                m3 = try setup.m3(fromM2: r1.body)
            } catch SRPError.ambiguousEncoding {
                // Nothing was proven yet: asking for fresh SRP values costs no attempt.
                pairing.note("pair-setup M2 has a leading-zero value; restarting M1 (attempt \(attempt + 1))")
                continue
            } catch let HAPPairingError.receiver(step, code, delay) {
                throw Self.mapReceiverError(step: step, code: code, delay: delay, kind: kind)
            }
            let r3 = try post(rtsp, "/pair-setup", m3, hkp: 3, timeout: 20, label: "pair-setup M3")
            guard r3.statusCode == 200 else { try expectOK(r3, "pair-setup M3"); return }
            do {
                try setup.verifyM4(r3.body)
            } catch let HAPPairingError.receiver(step, code, delay) {
                throw Self.mapReceiverError(step: step, code: code, delay: delay, kind: kind)
            }
            let r5 = try post(rtsp, "/pair-setup", try setup.m5(identity: identity), hkp: 3, timeout: 20, label: "pair-setup M5")
            guard r5.statusCode == 200 else { try expectOK(r5, "pair-setup M5"); return }
            let receiver = try setup.verifyM6(r5.body, deviceID: device.id)
            try pairing.store.save(receiver: receiver)
            let advertised = (device.airplayTXT["pk"] ?? device.txt["pk"])?.lowercased()
            let matches = advertised.map { $0 == receiver.publicKey.hexString }
            pairing.note("paired; receiver id \(String(decoding: receiver.pairingIdentifier, as: UTF8.self)), long-term key "
                         + (matches == true ? "matches the advertised pk" : matches == false ? "differs from the advertised pk" : "(no pk advertised)"))
            return
        }
        throw AirPlayError.protocolError("no unambiguous SRP exchange after 4 tries")
    }

    private static func mapReceiverError(step: String, code: UInt8, delay: Int?, kind: AirPlayCredentialKind) -> AirPlayError {
        switch TLV8.ErrorCode(rawValue: code) {
        case .authentication?:
            return .pairingRefused(kind == .password ? "wrong password" : "wrong code")
        case .backoff?:
            return .pairingBlocked("the speaker asks to wait \(delay ?? 0) s before the next pairing attempt")
        case .maxTries?:
            return .pairingBlocked("the speaker refuses further pairing attempts (too many failures)")
        case .maxPeers?:
            return .pairingBlocked("the speaker cannot store another paired device")
        case .busy?:
            return .receiverBusy
        default:
            return .protocolError("pairing \(step): receiver error \(code)")
        }
    }

    private func pairVerifyAndEncrypt(_ rtsp: RTSPClient, identity: AirPlayPairingIdentity, receiver: AirPlayPairedReceiver? = nil) throws {
        guard let receiver = receiver ?? pairing.store.receiver(deviceID: device.id) else {
            throw AirPlayError.protocolError("no stored pairing to verify")
        }
        var verify = HAPPairVerifyClient()
        let r1 = try post(rtsp, "/pair-verify", verify.m1(), hkp: 3, label: "pair-verify M1")
        guard r1.statusCode == 200 else {
            throw HAPPairingError.receiver(step: "pair-verify M1 (RTSP \(r1.statusCode))", code: TLV8.ErrorCode.authentication.rawValue, retryDelay: nil)
        }
        let m3 = try verify.m3(fromM2: r1.body, identity: identity, receiver: receiver)
        let r3 = try post(rtsp, "/pair-verify", m3, hkp: 3, label: "pair-verify M3")
        guard r3.statusCode == 200 else {
            throw HAPPairingError.receiver(step: "pair-verify M3 (RTSP \(r3.statusCode))", code: TLV8.ErrorCode.authentication.rawValue, retryDelay: nil)
        }
        try verify.verifyM4(r3.body)
        sharedSecret = verify.sharedSecret
        try enableEncryption(rtsp)
    }

    private func enableEncryption(_ rtsp: RTSPClient) throws {
        guard let tcp else { throw AirPlayError.connectionClosed("no connection") }
        let write = HAPKeys.derive(sharedSecret, salt: "Control-Salt", info: "Control-Write-Encryption-Key")
        let read = HAPKeys.derive(sharedSecret, salt: "Control-Salt", info: "Control-Read-Encryption-Key")
        try rtsp.upgradeStream(HAPSecureStream(inner: tcp, writeKey: write, readKey: read))
        encrypted = true
    }

    // MARK: - Helpers

    private func fetchInfo(_ rtsp: RTSPClient) throws -> [String: Any] {
        let t = HostClock.now()
        let r: RTSPResponse
        do { r = try rtsp.request("GET", uri: "/info") } catch {
            pairing.note(String(format: "GET /info → no answer (%@) after %.0f ms; continuing with the advertised flags", "\(error)",
                                (HostClock.now() - t) * 1000))
            throw error
        }
        guard r.statusCode == 200 else { return [:] }
        return Self.parsePlist(r.body) ?? [:]
    }

    /// Non-200 answers are logged in full (status, auth challenge, TLV error) so a receiver's
    /// unexpected reply can be diagnosed from the app log; they end the attempt without retries
    /// except "busy", which is worth retrying later.
    private func expectOK(_ r: RTSPResponse, _ method: String) throws {
        guard r.statusCode != 200 else { return }
        logUnexpected(r, method)
        switch r.statusCode {
        case 401: throw pairing.password == nil ? AirPlayError.pairingRequired(.password) : AirPlayError.pairingRefused("wrong password")
        case 453: throw AirPlayError.receiverBusy
        case 470: throw AirPlayError.unsupportedDevice("\(device.name) answered \(method) with 470 Connection Authorization Required")
        default: throw AirPlayError.unsupportedDevice("\(device.name) answered \(method) with \(r.statusCode) \(r.reason)")
        }
    }

    private func logUnexpected(_ r: RTSPResponse, _ method: String) {
        var parts = ["\(method) → \(r.statusCode) \(r.reason)"]
        for h in ["WWW-Authenticate", "Server", "Content-Type", "Audio-Latency"] {
            if let v = r.header(h) { parts.append("\(h): \(v)") }
        }
        if !r.body.isEmpty {
            if let tlv = TLV8.decode(r.body), let e = tlv[.error]?.first { parts.append("TLV error \(e)") }
            else if let p = Self.parsePlist(r.body) { parts.append("body \(Self.describe(p))") }
            else { parts.append("body \(r.body.count) bytes: \(String(decoding: r.body.prefix(160), as: UTF8.self))") }
        }
        pairing.note(parts.joined(separator: "; "))
    }

    static let plistType = "application/x-apple-binary-plist"

    static func plist(_ object: Any) throws -> [UInt8] {
        Array(try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0))
    }

    static func parsePlist(_ bytes: [UInt8]) -> [String: Any]? {
        guard !bytes.isEmpty else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(bytes), options: [], format: nil)) as? [String: Any]
    }

    static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let i = v as? Int { return i }
        return nil
    }

    /// Compact one-line rendering of a plist (keys sorted; data shown as its length).
    static func describe(_ v: Any) -> String {
        switch v {
        case let d as [String: Any]:
            return "{" + d.keys.sorted().map { "\($0): \(describe(d[$0]!))" }.joined(separator: ", ") + "}"
        case let a as [Any]:
            return "[" + a.map(describe).joined(separator: ", ") + "]"
        case let data as Data:
            return "<\(data.count) bytes>"
        case let s as String:
            return "\"\(s)\""
        default:
            return "\(v)"
        }
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    static func dateString(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        return f.string(from: d)
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

/// The reverse "event" connection of an AirPlay 2 session: we connect to the receiver's
/// `eventPort`; the receiver sends RTSP-style requests over it (HAP-encrypted with keys from
/// "Events-Salt"; it writes with the "…-Write-…" key) and expects 200 replies.
final class AirPlayEventChannel {
    private let stream: TCPByteStream
    private let secure: HAPSecureStream
    private let lock = NSLock()
    private var closed = false
    private var receivedCount = 0
    private var lines: [String] = []
    private let done = DispatchSemaphore(value: 0)

    var received: Int { lock.lock(); defer { lock.unlock() }; return receivedCount }
    var summary: [String] { lock.lock(); defer { lock.unlock() }; return lines }

    init(address: SocketAddress, secret: [UInt8], timeout: Double) throws {
        stream = try TCPByteStream(connectTo: address, timeout: timeout)
        let ourWrite = HAPKeys.derive(secret, salt: "Events-Salt", info: "Events-Read-Encryption-Key")
        let ourRead = HAPKeys.derive(secret, salt: "Events-Salt", info: "Events-Write-Encryption-Key")
        secure = HAPSecureStream(inner: stream, writeKey: ourWrite, readKey: ourRead)
        let t = Thread { [self] in run() }
        t.name = "synccast.airplay.events"
        t.start()
    }

    private func run() {
        defer { done.signal() }
        var buffer: [UInt8] = []
        while true {
            lock.lock(); let c = closed; lock.unlock()
            if c { return }
            do {
                buffer += try secure.read(deadline: HostClock.now() + 0.5)
            } catch AirPlayError.timeout {
                continue
            } catch {
                return
            }
            while let (head, consumed) = Self.parseRequest(buffer) {
                buffer.removeFirst(consumed)
                let firstLine = head.components(separatedBy: "\r\n").first ?? ""
                lock.lock()
                receivedCount += 1
                if lines.count < 20 { lines.append(firstLine) }
                lock.unlock()
                Log.info("airplay", "event channel: \(firstLine)")
                let cseq = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("cseq:") }?
                    .split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? "0"
                let reply = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nContent-Length: 0\r\nAudio-Latency: 0\r\n\r\n"
                try? secure.write(Array(reply.utf8), deadline: HostClock.now() + 1)
            }
        }
    }

    /// One complete request at the front of `buf`: (header text, total bytes incl. body).
    static func parseRequest(_ buf: [UInt8]) -> (String, Int)? {
        guard let end = RTSPClient.find([13, 10, 13, 10], in: buf) else { return nil }
        let head = String(decoding: buf[0..<end], as: UTF8.self)
        var length = 0
        for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            length = Int(line.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
        }
        let total = end + 4 + length
        guard buf.count >= total else { return nil }
        return (head, total)
    }

    func close() {
        lock.lock()
        let was = closed
        closed = true
        lock.unlock()
        guard !was else { return }
        stream.abort()
        _ = done.wait(timeout: .now() + 1)
    }
}
