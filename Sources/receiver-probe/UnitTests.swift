import Foundation
import ReceiverKit
import Security
import SyncCastCore

/// Offline checks of the building blocks (no sockets).
func runUnitTests(_ c: Checks) {
    print("\n[unit] RAOP playout rule (RAOPPlayout)")
    c.check(RAOPPlayout.latency(rtpNow: 100_000, rtpNowMinusLatency: 100_000 - 77_175, syncSequenceField: 7, airPlayVersion: 0) == 88_200,
            "iTunes: 77175 + 11025 = 88200 frames (2.000 s)")
    c.check(RAOPPlayout.latency(rtpNow: 66_150, rtpNowMinusLatency: 0, syncSequenceField: 7, airPlayVersion: 550) == 77_175,
            "pyatv: 66150 + 11025 = 77175 frames (1.750 s)")
    c.check(RAOPPlayout.latency(rtpNow: 10, rtpNowMinusLatency: 10 &- 77_175, syncSequenceField: 4, airPlayVersion: 360) == 77_175,
            "seq 4 with AirPlay/360: no fixed offset (shairport-sync rule)")
    c.check(RAOPPlayout.latency(rtpNow: 10, rtpNowMinusLatency: 10 &- 77_175, syncSequenceField: 4, airPlayVersion: 371) == 88_200,
            "seq 4 with AirPlay/371+: fixed offset")
    c.check(RAOPPlayout.latency(rtpNow: 5, rtpNowMinusLatency: 5 &- 88_200, syncSequenceField: 7, airPlayVersion: 0, maximumLatency: 88_200) == 88_200,
            "max-latency clamp applies after the offset")
    c.check(RAOPPlayout.airPlayVersion(userAgent: "AirPlay/550.10") == 550 && RAOPPlayout.airPlayVersion(userAgent: "iTunes/12.8") == 0,
            "User-Agent AirPlay version parsing")

    print("\n[unit] RSA (AirPort Express key)")
    if let pub = RAOPCrypto.publicKey {
        for addr in [[UInt8](arrayLiteral: 192, 168, 1, 20), [UInt8](repeating: 0xFE, count: 16)] {
            let challenge = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
            let hw: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55]
            let r = RAOPCrypto.appleResponse(challengeBase64: challenge.base64EncodedString().replacingOccurrences(of: "=", with: ""),
                                             localAddress: addr, hardwareAddress: hw)
            let sig = r.flatMap { RAOPCrypto.base64Decode($0) }
            let msg = RAOPCrypto.challengeMessage(challenge: challenge, localAddress: addr, hardwareAddress: hw)
            let ok = sig.map { SecKeyVerifySignature(pub, .rsaSignatureDigestPKCS1v15Raw, msg as CFData, $0 as CFData, nil) } ?? false
            c.check(ok && sig?.count == 256 && !(r ?? "=").contains("="), "Apple-Response verifies (\(addr.count)-byte address, unpadded base64)")
        }
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let wrapped = SecKeyCreateEncryptedData(pub, .rsaEncryptionOAEPSHA1, key as CFData, nil) as Data?
        let unwrapped = wrapped.flatMap { RAOPCrypto.decryptSessionKey(base64: $0.base64EncodedString().replacingOccurrences(of: "=", with: "")) }
        c.check(unwrapped == key, "rsaaeskey (RSA-OAEP/SHA-1) unwraps to the AES key")
    } else {
        c.check(false, "AirPort Express key loads")
    }

    print("\n[unit] SDP (ANNOUNCE)")
    let pyatvSDP = "v=0\r\no=iTunes 1 0 IN IP4 1.2.3.4\r\ns=iTunes\r\nc=IN IP4 1.2.3.5\r\nt=0 0\r\nm=audio 0 RTP/AVP 96\r\na=rtpmap:96 L16/44100/2\r\na=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r\n"
    c.check((try? AnnounceInfo.parse(sdp: pyatvSDP))?.codec == .pcm16BigEndian(channels: 2), "pyatv L16 + fmtp → big-endian PCM (shairport-sync precedence)")
    let alacSDP = "v=0\r\nm=audio 0 RTP/AVP 96\r\na=rtpmap:96 AppleLossless\r\na=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r\na=min-latency:11025\r\n"
    let parsed = try? AnnounceInfo.parse(sdp: alacSDP)
    c.check(parsed?.codec == .alac(ALACConfig()) && parsed?.minLatency == 11_025 && parsed?.encrypted == false, "AppleLossless fmtp → ALAC config, min-latency")
    c.check((try? AnnounceInfo.parse(sdp: "a=rtpmap:96 mpeg4-generic/44100/2\r\na=fpaeskey:AAAA\r\n")) == nil, "FairPlay / AAC streams are refused")

    print("\n[unit] ALAC decoding (AudioToolbox + escape frames)")
    let sig = TestSignal.make(seconds: 2)
    do {
        let enc = try ALACEncoder()
        let cfg = ALACConfig(fmtp: enc.config.fmtp)!
        let dec = try RAOPAudioDecoder(codec: .alac(cfg))
        var exact = true, packets = 0, bytes = 0
        let out = UnsafeMutablePointer<Int16>.allocate(capacity: 8192 * 2)
        defer { out.deallocate() }
        var k = 0
        while (k + 1) * 352 * 2 <= sig.samples.count {
            let pcm = Array(sig.samples[(k * 704)..<((k + 1) * 704)])
            let pkt = try enc.encode(pcm)
            bytes += pkt.count
            let n = pkt.withUnsafeBufferPointer { dec.decode($0.baseAddress!, count: pkt.count, into: out, maxFrames: 8192) }
            if n != 352 || (0..<704).contains(where: { out[$0] != pcm[$0] }) { exact = false }
            packets += 1; k += 1
        }
        c.check(exact && dec.compressedPackets == packets, "compressed ALAC round trip bit-exact (\(packets) packets, \(bytes / max(packets, 1)) B/packet vs 1408 raw; fmtp \(cfg.fmtp))")

        let fast = try RAOPAudioDecoder(codec: .alac(ALACConfig()))
        let slow = try RAOPAudioDecoder(codec: .alac(ALACConfig()))
        slow.alwaysUseConverter = true
        let out2 = UnsafeMutablePointer<Int16>.allocate(capacity: 8192 * 2)
        defer { out2.deallocate() }
        var fastOK = true, slowOK = true
        for k in 0..<40 {
            let pcm = Array(sig.samples[(k * 704)..<((k + 1) * 704)])
            let pkt = TestSender.uncompressedALAC(pcm)
            let a = pkt.withUnsafeBufferPointer { fast.decode($0.baseAddress!, count: pkt.count, into: out, maxFrames: 8192) }
            let b = pkt.withUnsafeBufferPointer { slow.decode($0.baseAddress!, count: pkt.count, into: out2, maxFrames: 8192) }
            if a != 352 || (0..<704).contains(where: { out[$0] != pcm[$0] }) { fastOK = false }
            if b != 352 || (0..<704).contains(where: { out2[$0] != pcm[$0] }) { slowOK = false }
        }
        c.check(fastOK && fast.uncompressedPackets == 40, "uncompressed (escape) ALAC frames: direct unpacker bit-exact")
        c.check(slowOK, "uncompressed ALAC frames: AudioToolbox decodes them identically (format cross-check)")
    } catch {
        c.check(false, "ALAC codec setup: \(error)")
    }

    for (label, base, qOut, qIn, spikes) in [("Wi-Fi-like: 1.5 ms base, exp queueing 2 ms out / 4 ms back, 5 % spikes 30–60 ms", 0.0015, 0.002, 0.004, 0.05),
                                              ("wired LAN: 0.2 ms base, exp queueing 0.1 ms each way", 0.0002, 0.0001, 0.0001, 0.0)] {
        print("\n[unit] clock estimator — sender clock +150 ppm; \(label)")
        let est = ClockEstimator()
        var rng: UInt64 = 0xABCDEF
        func u() -> Double { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return Double(rng >> 11) / Double(1 << 53) }
        func exp(_ mean: Double) -> Double { -mean * log(max(1e-12, 1 - u())) }
        let h0 = 5_000.0, theta0 = 1_000.123_456, drift = 150e-6
        func sender(_ h: Double) -> Double { h + theta0 + drift * (h - h0) }
        var h = h0
        var errAt2 = Double.nan, errAt30 = Double.nan, errLate: [Double] = []
        var driftLate = Double.nan
        var i = 0
        while h < h0 + 300 {
            let dOut = base + exp(qOut) + (u() < spikes ? 0.03 + 0.03 * u() : 0)
            let dIn = base + exp(qIn) + (u() < spikes ? 0.03 + 0.03 * u() : 0)
            let t1 = h, t2 = sender(h + dOut), t3 = t2 + 0.0002 * u(), t4 = h + dOut + (t3 - t2) / (1 + drift) + dIn
            est.add(ClockSample(t1: t1, t2: t2, t3: t3, t4: t4))
            if let m = est.model {
                let e = m.senderTime(atHost: t4) - sender(t4)
                if t4 - h0 >= 1.8, errAt2.isNaN { errAt2 = e }
                if t4 - h0 >= 30, errAt30.isNaN { errAt30 = e }
                if t4 - h0 >= 120 { errLate.append(e); driftLate = m.drift }
            }
            i += 1
            h += ClockEstimator.requestInterval(sent: i, elapsed: h - h0)
        }
        let wifi = spikes > 0
        // Before 10 s the drift is not estimated: an unknown 150 ppm costs up to ≈0.3 ms here.
        c.check(abs(errAt2) < (wifi ? 1e-3 : 350e-6), "offset error when the first frames play (≈2 s): \(us(errAt2))")
        c.check(abs(errAt30) < (wifi ? 300e-6 : 50e-6), "offset error after 30 s: \(us(errAt30))")
        c.check(errLate.maxAbs < (wifi ? 150e-6 : 20e-6), "offset error 120–300 s: max \(us(errLate.maxAbs)), rms \(us(errLate.rms))")
        c.check(abs(driftLate - drift) < (wifi ? 1e-6 : 0.2e-6), String(format: "drift estimate %.3f ppm (true 150)", driftLate * 1e6))
    }

    print("\n[unit] sync tracker")
    do {
        let tr = SyncTracker()
        var rng: UInt64 = 77
        func u() -> Double { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return Double(rng >> 11) / Double(1 << 53) }
        let rate = 44_100 * (1 + 50e-6)
        var jumps = 0
        for k in 0..<90 {
            let f = Int64(k) * 44_100
            let s = 100 + Double(f) / rate + (u() - 0.5) * 0.0004
            if tr.add(frame: f, senderTime: s) { jumps += 1 }
        }
        let ppm = (tr.rate / 44_100 - 1) * 1e6
        c.check(abs(ppm - 50) < 5 && jumps == 1, String(format: "sender rate %.2f ppm (true 50) with ±0.2 ms sync jitter; %d anchor", ppm, jumps))
        let predicted = tr.senderTime(atFrame: 90 * 44_100)
        c.check(abs(predicted - (100 + 90 * 44_100 / rate)) < 100e-6, "intercept error \(us(predicted - (100 + 90 * 44_100 / rate)))")
        let jumped = tr.add(frame: 91 * 44_100, senderTime: 100 + 91 * 44_100 / rate + 0.030)
        c.check(jumped, "30 ms sender re-anchor is followed immediately")
    }

    print("\n[unit] metadata / volume")
    var mlit = Data()
    for (t, v) in [("minm", "Title é"), ("asar", "Artist"), ("asal", "Album")] {
        let b = Array(v.utf8)
        mlit.append(contentsOf: Array(t.utf8)); mlit.append(contentsOf: be32bytes(UInt32(b.count))); mlit.append(contentsOf: b)
    }
    var dmap = Data(Array("mlit".utf8)); dmap.append(contentsOf: be32bytes(UInt32(mlit.count))); dmap.append(mlit)
    let items = DMAP.parse(dmap)
    c.check(DMAP.string(items, "minm") == "Title é" && DMAP.string(items, "asar") == "Artist" && DMAP.string(items, "asal") == "Album", "DMAP mlit → title/artist/album")
    let v = [-144, -30, -15, 0, 3].map { RAOPReceiver.volumeFraction(dB: Float($0)) }
    c.check(v == [0, 0, 0.5, 1, 1], "volume dB → 0…1: \(v)")
}
