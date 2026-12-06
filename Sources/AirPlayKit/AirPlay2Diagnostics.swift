import Foundation
import SyncCastCore

/// One-off AirPlay 2 checks against a real receiver (probe use).
public enum AirPlay2Diagnostics {
    public struct TransientReport: Sendable {
        public var lines: [String] = []
        /// true: transient pairing accepted; false: refused; nil: could not tell.
        public var accepted: Bool?
        public var infoStatusFlags: Int?
    }

    /// Connects, reads GET /info and attempts *transient* pair-setup (fixed setup code, no code
    /// shown anywhere). Never asks the receiver to display a code. Closes the connection.
    public static func probeTransientPairing(_ device: AirPlayDevice, timeout: Double = 5) -> TransientReport {
        var report = TransientReport()
        func say(_ s: String) { report.lines.append(s); Log.info("airplay", "transient probe: \(s)") }
        do {
            let candidates = Net.rankForStreaming(try SocketAddress.resolve(host: device.hostName, port: device.airPlay2ControlPort))
            say("candidates: " + candidates.map { "\($0.address) [\($0.interface ?? "?") \($0.path)]" }.joined(separator: ", "))
            var attempts: [ConnectAttempt] = []
            let (fd, address) = try Net.connectFirst(candidates.map(\.address), timeout: timeout, isCancelled: { false }, attempts: &attempts)
            say("connected to \(address): " + attempts.map(\.description).joined(separator: "; "))
            let tcp = TCPByteStream(connectedFD: fd)
            defer { tcp.abort() }
            let rtsp = RTSPClient(stream: tcp, timeout: timeout)
            let options = AirPlaySinkOptions()
            rtsp.setCommonHeader("User-Agent", options.airPlay2UserAgent)
            rtsp.setCommonHeader("X-Apple-Client-Name", options.senderName)
            let infoReply = try rtsp.request("GET", uri: "/info")
            say("GET /info → \(infoReply.statusCode) \(infoReply.reason), \(infoReply.body.count) bytes")
            if let info = AirPlay2ControlSession.parsePlist(infoReply.body) {
                report.infoStatusFlags = AirPlay2ControlSession.int(info["statusFlags"])
                let keys = ["statusFlags", "features", "model", "sourceVersion", "protocolVersion", "pk", "name", "deviceID",
                            "initialVolume", "keepAliveLowPower", "keepAliveSendStatsAsBody"]
                for k in keys {
                    if let v = info[k] { say("  info.\(k) = \(AirPlay2ControlSession.describe(v))") }
                }
                say("  info keys: " + info.keys.sorted().joined(separator: ", "))
            }
            var setup = HAPPairSetupClient(code: "3939", transient: true)
            let r1 = try rtsp.request("POST", uri: "/pair-setup", headers: [("X-Apple-HKP", "4"), ("Content-Type", "application/octet-stream")],
                                      body: setup.m1(), timeout: 10)
            say("POST /pair-setup M1 (transient flag 0x10, X-Apple-HKP 4) → RTSP \(r1.statusCode) \(r1.reason), \(r1.body.count) bytes"
                + (r1.body.isEmpty ? "" : " [\(r1.body.prefix(48).map { String(format: "%02x", $0) }.joined())…]"))
            guard r1.statusCode == 200 else {
                report.accepted = false
                return report
            }
            if let t = TLV8.decode(r1.body), let e = t.error {
                say("M2 carries TLV error: \(e)")
                report.accepted = false
                return report
            }
            let m3: [UInt8]
            do { m3 = try setup.m3(fromM2: r1.body) } catch {
                say("M2 not usable: \(error)")
                return report
            }
            let r3 = try rtsp.request("POST", uri: "/pair-setup", headers: [("X-Apple-HKP", "4"), ("Content-Type", "application/octet-stream")],
                                      body: m3, timeout: 15)
            say("POST /pair-setup M3 → RTSP \(r3.statusCode) \(r3.reason)")
            do {
                try setup.verifyM4(r3.body)
                say("M4 proof verified: transient pairing ACCEPTED")
                report.accepted = true
            } catch {
                say("M4: \(error)")
                report.accepted = false
            }
        } catch {
            say("error: \(error)")
        }
        return report
    }
}
