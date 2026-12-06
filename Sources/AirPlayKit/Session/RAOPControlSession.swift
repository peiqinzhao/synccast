import Foundation
import SyncCastCore

/// Classic AirPlay 1 / RAOP control plane: RTSP with an SDP ANNOUNCE (ALAC 44100/16/2, 352 frames
/// per packet), UDP transport SETUP, RECORD, SET_PARAMETER volume, FLUSH, TEARDOWN; HTTP digest
/// for password-protected receivers; RSA-wrapped AES key for `et=1` receivers.
final class RAOPControlSession: AirPlayControlSession {
    let device: AirPlayDevice
    let password: String?
    let options: AirPlaySinkOptions
    let protocolName = "RAOP"

    private let abortLock = NSLock()
    private var aborted = false
    private var stream: RTSPByteStream?
    private var client: RTSPClient?
    private var sessionURL = ""
    private var tornDown = false

    /// Identifies this sender to the receiver (DACP pairing ids are derived from it).
    private let clientInstance: String
    private let activeRemote: UInt32
    private let sessionNumber: UInt32

    init(device: AirPlayDevice, password: String?, options: AirPlaySinkOptions) {
        self.device = device
        self.password = password
        self.options = options
        clientInstance = Net.randomBytes(8).map { String(format: "%02X", $0) }.joined()
        activeRemote = UInt32.random(in: 1...UInt32.max)
        sessionNumber = UInt32.random(in: 1...UInt32.max)
    }

    var isAlive: Bool {
        guard let stream, !tornDown else { return false }
        return !stream.peerHasClosed()
    }

    var lastRTT: Double { client?.lastRTT ?? 0 }

    func abort() {
        abortLock.lock()
        aborted = true
        let s = stream
        abortLock.unlock()
        s?.abort()
    }

    private func checkAborted() throws {
        abortLock.lock(); defer { abortLock.unlock() }
        if aborted { throw AirPlayError.cancelled }
    }

    var isAborted: Bool {
        abortLock.lock(); defer { abortLock.unlock() }
        return aborted
    }

    func connect(stream tcp: TCPByteStream, localControlPort: UInt16, localTimingPort: UInt16,
                 firstSequence: UInt16, firstRTPTime: UInt32) throws -> NegotiatedStream {
        do { try checkAborted() } catch { tcp.abort(); throw error }
        abortLock.lock()
        stream = tcp
        let wasAborted = aborted
        abortLock.unlock()
        if wasAborted { tcp.abort(); throw AirPlayError.cancelled }

        let rtsp = RTSPClient(stream: tcp, timeout: options.requestTimeout)
        if let password { rtsp.credentials = .init(password: password) }
        rtsp.setCommonHeader("User-Agent", "SyncCast/1.0")
        rtsp.setCommonHeader("Client-Instance", clientInstance)
        rtsp.setCommonHeader("DACP-ID", clientInstance)
        rtsp.setCommonHeader("Active-Remote", String(activeRemote))
        client = rtsp

        guard let local = tcp.localAddress, let remote = tcp.remoteAddress else {
            throw AirPlayError.socketError("no socket addresses")
        }
        let localIP = local.ipString, remoteIP = remote.ipString
        let ipVersion = local.isIPv6 ? "IP6" : "IP4"
        sessionURL = local.isIPv6 ? "rtsp://[\(localIP)]/\(sessionNumber)" : "rtsp://\(localIP)/\(sessionNumber)"
        var notes: [String] = []

        // OPTIONS — also where password-protected receivers first answer 401.
        var r = try rtsp.request("OPTIONS", uri: "*")
        try expectOK(r, "OPTIONS")
        if let server = r.header("Server") { notes.append("server \(server)") }
        try checkAborted()

        // Encryption choice: unencrypted when allowed (et contains 0), else the RSA scheme.
        let et = device.encryptionTypes
        let encrypt: Bool
        switch options.encryption {
        case .none: encrypt = false
        case .rsa: encrypt = true
        case .automatic:
            // Receivers advertising `rast=afs` request a retransmission of every non-silent
            // unencrypted packet (3–4 times each, pyatv's L16 stream included) but behave normally
            // with the RSA/AES scheme, so they get encryption whenever they offer it.
            let prefersEncryption = device.kind == .afsReceiver && et.contains(1)
            encrypt = (!(et.isEmpty || et.contains(0)) || prefersEncryption) && et.contains(1)
        }
        if !encrypt && !(et.isEmpty || et.contains(0)) {
            throw AirPlayError.unsupportedDevice("\(device.name) does not accept unencrypted audio (et=\(et))")
        }

        let encoder: AudioPacketEncoder
        switch options.codec {
        case .alac: encoder = AppleALACEncoder() ?? UncompressedALACEncoder()
        case .alacUncompressed: encoder = UncompressedALACEncoder()
        case .pcm: encoder = L16Encoder()
        }

        // ANNOUNCE
        var sdp = """
        v=0\r
        o=iTunes \(sessionNumber) 0 IN \(ipVersion) \(localIP)\r
        s=iTunes\r
        c=IN \(ipVersion) \(remoteIP)\r
        t=0 0\r
        m=audio 0 RTP/AVP 96\r
        a=rtpmap:96 \(encoder.rtpmap)\r

        """
        if let fmtp = encoder.fmtp { sdp += "a=fmtp:96 \(fmtp)\r\n" }
        var announceHeaders = [("Content-Type", "application/sdp")]
        var cipher: AudioPayloadCipher?
        var challenge: [UInt8]?
        if encrypt {
            let key = Net.randomBytes(16), iv = Net.randomBytes(16)
            let wrapped = try RAOPCrypto.wrapAESKey(key)
            sdp += "a=rsaaeskey:\(wrapped.base64NoPadding)\r\n"
            sdp += "a=aesiv:\(iv.base64NoPadding)\r\n"
            cipher = try AESCBCPayloadCipher(key: key, iv: iv)
            // Only with encryption (some Apple TV firmware rejects a challenge otherwise).
            let ch = Net.randomBytes(16)
            challenge = ch
            announceHeaders.append(("Apple-Challenge", ch.base64NoPadding))
        }
        r = try rtsp.request("ANNOUNCE", uri: sessionURL, headers: announceHeaders, body: Array(sdp.utf8))
        try expectOK(r, "ANNOUNCE")
        if let ch = challenge {
            if let resp = r.header("Apple-Response") {
                let hw = Self.hardwareAddress(fromID: device.id)
                let ok = RAOPCrypto.verifyAppleResponse(resp, challenge: ch, receiverIP: remote.addressBytes,
                                                        receiverHardwareAddress: hw)
                notes.append(ok ? "Apple-Response verified" : "Apple-Response did not verify")
            } else {
                notes.append("no Apple-Response")
            }
        }
        try checkAborted()

        // SETUP
        r = try rtsp.request("SETUP", uri: sessionURL, headers: [
            ("Transport", "RTP/AVP/UDP;unicast;interleaved=0-1;mode=record;control_port=\(localControlPort);timing_port=\(localTimingPort)"),
        ])
        try expectOK(r, "SETUP")
        guard let transport = r.header("Transport") else { throw AirPlayError.protocolError("SETUP reply without Transport") }
        let params = Self.transportParameters(transport)
        guard let audioPort = params["server_port"].flatMap({ UInt16($0) }) else {
            throw AirPlayError.protocolError("SETUP reply without server_port: \(transport)")
        }
        notes.append("transport \(transport)")
        let controlPort = params["control_port"].flatMap { UInt16($0) } ?? audioPort + 1
        let timingPort = params["timing_port"].flatMap { UInt16($0) } ?? audioPort + 2
        if let session = r.header("Session") {
            let id = session.split(separator: ";").first.map(String.init) ?? session
            rtsp.setCommonHeader("Session", id.trimmingCharacters(in: .whitespaces))
        }
        try checkAborted()

        // RECORD
        r = try rtsp.request("RECORD", uri: sessionURL, headers: [
            ("Range", "npt=0-"),
            ("RTP-Info", "seq=\(firstSequence);rtptime=\(firstRTPTime)"),
        ])
        try expectOK(r, "RECORD")
        let audioLatency = r.header("Audio-Latency").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if let audioLatency { notes.append("Audio-Latency \(audioLatency)") }

        var receiverAddress = remote
        receiverAddress.port = audioPort
        return NegotiatedStream(receiverAddress: receiverAddress, audioPort: audioPort, controlPort: controlPort,
                                timingPort: timingPort, encoder: encoder, cipher: cipher,
                                firstSequence: firstSequence, firstRTPTime: firstRTPTime,
                                // The RTP SSRC is the SDP origin's session id (iTunes / pyatv do this;
                                // some receivers drop packets whose SSRC does not match).
                                ssrc: sessionNumber, audioLatencyFrames: audioLatency,
                                encrypted: encrypt, notes: notes)
    }

    func flush(nextSequence: UInt16, nextRTPTime: UInt32) throws {
        guard let client else { throw AirPlayError.connectionClosed("not connected") }
        let r = try client.request("FLUSH", uri: sessionURL, headers: [
            ("Range", "npt=0-"),
            ("RTP-Info", "seq=\(nextSequence);rtptime=\(nextRTPTime)"),
        ])
        try expectOK(r, "FLUSH")
    }

    func setVolume(_ airplayDB: Double) throws {
        guard let client else { throw AirPlayError.connectionClosed("not connected") }
        let body = String(format: "volume: %.6f\r\n", airplayDB)
        let r = try client.request("SET_PARAMETER", uri: sessionURL,
                                   headers: [("Content-Type", "text/parameters")], body: Array(body.utf8))
        try expectOK(r, "SET_PARAMETER")
    }

    func keepAlive() throws -> Double {
        guard let client else { throw AirPlayError.connectionClosed("not connected") }
        let r = try client.request("OPTIONS", uri: "*")
        try expectOK(r, "OPTIONS")
        return client.lastRTT
    }

    func teardown() {
        guard !tornDown else { return }
        tornDown = true
        if let client, let stream, !stream.peerHasClosed() {
            _ = try? client.request("TEARDOWN", uri: sessionURL, timeout: 1.0)
        }
        stream?.abort()
    }

    private func expectOK(_ r: RTSPResponse, _ method: String) throws {
        switch r.statusCode {
        case 200: return
        case 401: throw password == nil ? AirPlayError.passwordRequired : AirPlayError.authenticationFailed
        case 453: throw AirPlayError.receiverBusy
        default: throw AirPlayError.rejected(method: method, status: r.statusCode, reason: r.reason)
        }
    }

    /// "RTP/AVP/UDP;unicast;mode=record;server_port=6001;control_port=6002" → [key: value]
    static func transportParameters(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in s.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { out[String(kv[0]).lowercased()] = String(kv[1]) }
        }
        return out
    }

    static func hardwareAddress(fromID id: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var chars = Array(id)
        guard chars.count >= 12 else { return [0, 0, 0, 0, 0, 0] }
        chars = Array(chars.prefix(12))
        for i in stride(from: 0, to: 12, by: 2) {
            bytes.append(UInt8(String(chars[i...i + 1]), radix: 16) ?? 0)
        }
        return bytes
    }
}
