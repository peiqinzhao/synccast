import AudioToolbox
import CommonCrypto
import dnssd
import Foundation
import SyncCastCore

/// Offline checks of AirPlayKit internals (codec framing, quantizer, cipher, timing arithmetic,
/// classification). Run by `airplay-probe --selftest`; returns the number of failures.
public enum AirPlaySelfTest {
    public static func run(_ log: (String) -> Void = { print($0) }) -> Int {
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            if ok { log("  ok    \(what)") } else { failures += 1; log("  FAIL  \(what)") }
        }

        log("PCM quantizer")
        do {
            var q = PCMQuantizer()
            var src: [Float] = [0, 1.0 / 32768, -1.0 / 32768, 12345.0 / 32768, -32768.0 / 32768, 32767.0 / 32768,
                                1.0, 1.5, -1.0, -1.5, .nan, .infinity]
            var dst = [Int16](repeating: 0, count: src.count)
            q.quantize(&src, into: &dst, count: src.count)
            check(Array(dst[0..<6]) == [0, 1, -1, 12345, -32768, 32767], "16-bit grid values pass through exactly")
            check(dst[6] == 32767 && dst[7] == 32767, "positive overs clip to 32767 (no wrap)")
            check(dst[8] == -32768 && dst[9] == -32768, "negative overs clip to -32768")
            check(dst[10] == 0 && dst[11] == 0, "NaN/Inf become 0")

            // Off-grid constant 0.3 LSB: TPDF dither keeps the mean, error bounded by 1.5 LSB.
            let n = 200_000
            var off = [Float](repeating: 0.3 / 32768, count: n)
            var out = [Int16](repeating: 0, count: n)
            q.quantize(&off, into: &out, count: n)
            let mean = out.reduce(0.0) { $0 + Double($1) } / Double(n)
            check(abs(mean - 0.3) < 0.01, String(format: "TPDF dither is unbiased (mean %.4f LSB for 0.3)", mean))
            check(out.allSatisfy { abs(Double($0) - 0.3) <= 1.5 }, "dither error within ±1.5 LSB")
        }

        log("ALAC framing (decoded by AudioToolbox's ALAC decoder)")
        do {
            let packets = makeTestPackets()
            let raw = UncompressedALACEncoder()
            let (okRaw, sizeRaw) = roundTrip(encoder: raw, packets: packets)
            check(okRaw, "uncompressed ALAC frames decode bit-exactly (\(packets.count) packets, \(sizeRaw) bytes each)")
            if let apple = AppleALACEncoder() {
                let (okApple, avg) = roundTrip(encoder: apple, packets: packets)
                check(okApple, "AudioToolbox ALAC packets decode bit-exactly, no inter-packet delay (avg \(avg) bytes)")
                check(apple.magicCookie.count >= 24 && cookieMatchesFmtp(apple.magicCookie),
                      "encoder magic cookie matches the SDP fmtp \(RAOPFormat.alacFmtp)")
            } else {
                check(false, "AudioToolbox ALAC encoder available")
            }
        }

        log("AES-CBC payload cipher")
        do {
            let key = Net.randomBytes(16), iv = Net.randomBytes(16)
            let cipher = try AESCBCPayloadCipher(key: key, iv: iv)
            var payload = (0..<1411).map { UInt8($0 & 0xff) }
            let original = payload
            let header = [UInt8](repeating: 0, count: 12)
            for _ in 0..<2 { // twice: the IV must reset per packet
                payload = original
                _ = payload.withUnsafeMutableBufferPointer { cipher.encrypt(payload: $0.baseAddress!, count: $0.count, header: header) }
            }
            let blocks = 1411 / 16 * 16
            var decrypted = [UInt8](repeating: 0, count: blocks)
            var moved = 0
            let st = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, 16, iv,
                             payload, blocks, &decrypted, blocks, &moved)
            check(st == kCCSuccess && decrypted == Array(original[0..<blocks]), "full blocks decrypt to the original")
            check(Array(payload[blocks...]) == Array(original[blocks...]), "trailing partial block left in the clear")
            let wrapped = try RAOPCrypto.wrapAESKey(key)
            check(wrapped.count == 256, "RSA-OAEP key wrap under the AirPort key yields 256 bytes")
        } catch {
            check(false, "cipher setup: \(error)")
        }

        log("Timing model")
        do {
            let profile = AirPlayTimingProfile.classicDefault
            var worst = 0.0, worstShairport = 0.0
            for i in 0..<1000 {
                let g = Int64(UInt32.random(in: 0...UInt32.max)) + Int64(i)
                let a = Double.random(in: 1000...2_000_000)
                let f = TimingModel.syncFields(anchorRTP: g, audibleAt: a, latencyFrames: 85_995, profile: profile)
                let back = TimingModel.receiverAudibleTime(rtp: UInt32(truncatingIfNeeded: g), sync: f, profile: profile)
                worst = max(worst, abs(back - a))
                // shairport-sync's arithmetic: latency = rt − rtlt + 11025 (field 7); anchor = rt − latency.
                let latency = f.rtpNow &- f.rtpLessLatency &+ 11_025
                let anchor = f.rtpNow &- latency
                let anchorOK = anchor == UInt32(truncatingIfNeeded: g) && latency == 85_995
                worstShairport = max(worstShairport, anchorOK ? abs(NTPClock.hostSeconds(ntp: f.ntp) - a) : 1)
            }
            check(worst < 1e-6, String(format: "sync fields invert exactly (worst %.1f ns)", worst * 1e9))
            check(worstShairport < 1e-6, "shairport-sync arithmetic renders anchor frame G at T = A(G)")
            let t = 123_456.789_012_345
            check(abs(NTPClock.hostSeconds(ntp: NTPClock.ntp(hostSeconds: t)) - t) < 1e-9, "NTP ↔ host seconds round trip < 1 ns")
            check(AirPlayVolume.airplayDB(fromSlider: 0) == -144 && AirPlayVolume.airplayDB(fromSlider: 1) == 0
                  && abs(AirPlayVolume.airplayDB(fromSlider: 0.5) + 15) < 1e-9, "volume map: 0 → mute, 0.5 → −15 dB, 1 → 0 dB")
        }

        log("Device classification")
        do {
            let afs = AirPlayDevice(id: "0A1B2C3D4E5F", name: "Studio Mac", hostName: "Studio-Mac.local.", port: 5000,
                                    txt: ["et": "0,1", "ek": "1", "ss": "16", "raaudioformats": "ALAC,L16", "tp": "UDP",
                                          "pw": "false", "rast": "afs", "txtvers": "1", "vn": "3", "md": "0,1,2",
                                          "ramach": "Mac14,3", "sr": "44100", "ch": "2", "cn": "0,1"])
            check(afs.supportsClassicRAOP && !afs.isAirPlay2 && afs.kind == .afsReceiver && !afs.requiresPassword,
                  "rast=afs receiver → classic RAOP (\(afs.classification))")
            let mba = AirPlayDevice(id: "0E1D2C3B4A59", name: "Laptop", hostName: "Laptop.local.", port: 7000,
                                    txt: ["cn": "0,1,2,3", "da": "true", "et": "0,3,5", "ft": "0x4A7FCFD5,0x38174FDE",
                                          "sf": "0x204", "md": "0,1,2", "am": "Mac14,2",
                                          "pk": "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff",
                                          "tp": "UDP", "vn": "65537", "vs": "1005.13.5", "vv": "0"])
            check(!mba.supportsClassicRAOP && mba.isAirPlay2 && mba.kind == .macReceiver,
                  "macOS AirPlay receiver → AirPlay 2 only (\(mba.classification))")
            check(mba.supportsAirPlay2Audio && mba.airPlay2Pairing == .onScreenCode
                  && (try? AirPlayProtocolSelector.dialect(for: mba, options: AirPlaySinkOptions())) == .airPlay2,
                  "macOS receiver (sf=0x204) → AirPlay 2 dialect, one-time code pairing")
            let atv = AirPlayDevice(id: "0F1E2D3C4B5A", name: "Living Room", hostName: "Living-Room.local.", port: 7000,
                                    txt: ["cn": "0,1,2,3", "et": "0,3,5", "sf": "0x644", "tp": "UDP", "vs": "845.6.1"],
                                    airplayTXT: ["acl": "0", "features": "0x5A7FDFD5,0xBC175FDE", "flags": "0x644", "model": "AppleTV5,3",
                                                 "protovers": "1.1", "srcvers": "845.6.1"], airplayPort: 7000)
            check(!atv.supportsClassicRAOP && atv.supportsAirPlay2Audio && atv.airPlay2Pairing == .onScreenCode && atv.kind == .appleTV
                  && atv.airPlay2ControlPort == 7000, "Apple TV HD (features via _airplay, sf=0x644) → AirPlay 2, code pairing (\(atv.classification))")
            var mbaTXT = mba.airplayTXT
            mbaTXT["act"] = "2"
            let owner = AirPlayDevice(id: mba.id, name: mba.name, hostName: mba.hostName, port: 7000, txt: mba.txt, airplayTXT: mbaTXT)
            check(owner.airPlay2Pairing == .ownerAccountOnly, "Mac receiver with act=2 (\"Current User\") → owner's-account-only (\(owner.classification))")
            let sat = AirPlayDevice(id: "0A0B0C0D0E01", name: "Sat", hostName: "s.local.", port: 5000,
                                    txt: ["et": "0,1", "cn": "0,1", "am": "SyncCastSatellite", "sf": "0x4"])
            check(sat.minimumRequiredDelay == 0.10 && mba.minimumRequiredDelay == 0.25 && atv.minimumRequiredDelay == 0.25,
                  "requiredDelay floors: Satellite 0.10 s, AirPlay 2 / other receivers 0.25 s")
            let floorSink = AirPlaySink(device: atv)
            floorSink.setRequiredDelay(0.05)
            let clamped = floorSink.requiredDelay
            floorSink.setRequiredDelay(0.8)
            check(clamped == 0.25 && floorSink.requiredDelay == 0.8 && floorSink.timingProfile.requiredDelay == 0.8,
                  "setRequiredDelay: 0.05 s acts as the 0.25 s floor, 0.8 s is taken as is")
            let classicPref = AirPlaySinkOptions()
            check((try? AirPlayProtocolSelector.dialect(for: AirPlayDevice.manual(host: "x", port: 5000), options: classicPref)) == .classic,
                  "classic receivers keep the classic dialect")
            let homePod = AirPlayDevice(id: "AABBCCDDEEFF", name: "Kitchen", hostName: "Kitchen.local.", port: 7000,
                                        txt: ["et": "0,4", "ft": "0x4A7FFFF7,0xE", "am": "AudioAccessory5,1",
                                              "pk": "00", "sf": "0x4", "cn": "0,1,2,3"])
            check(!homePod.supportsClassicRAOP && homePod.kind == .homePod, "HomePod → AirPlay 2 only")
            let sps = AirPlayDevice(id: "112233445566", name: "Shairport", hostName: "x.local.", port: 5000,
                                    txt: ["et": "0,1", "cn": "0,1", "am": "ShairportSync", "vs": "366.0", "pw": "true"])
            check(sps.supportsClassicRAOP && sps.kind == .shairportSync && sps.requiresPassword,
                  "shairport-sync with password → classic, password required")
            let ae = AirPlayDevice(id: "001122334455", name: "Express", hostName: "e.local.", port: 5000,
                                   txt: ["et": "1", "cn": "0,1", "am": "AirPort4,107", "ek": "1"])
            check(ae.supportsClassicRAOP && ae.kind == .airportExpress && ae.encryptionTypes == [1],
                  "AirPort Express (et=1) → classic with RSA/AES")
        }

        log("RTSP helpers")
        do {
            let t = RAOPControlSession.transportParameters("RTP/AVP/UDP;unicast;mode=record;server_port=6001;control_port=6002;timing_port=6003")
            check(t["server_port"] == "6001" && t["control_port"] == "6002" && t["timing_port"] == "6003", "Transport parsing")
            check(RTSPClient.authParam("nonce", in: "Digest realm=\"raop\", nonce=\"abc123\"") == "abc123", "digest nonce parsing")
            check(RAOPControlSession.hardwareAddress(fromID: "0A1B2C3D4E5F") == [0x0A, 0x1B, 0x2C, 0x3D, 0x4E, 0x5F], "hardware address from id")
        }
        log("Connect strategy (Net.connectFirst; loopback and this Mac's own address only)")
        do {
            let lan = ConnectTestSupport.ownIPv4()
            let closedPort = ConnectTestSupport.freePort()
            let (listenFD, listenPort) = ConnectTestSupport.listenLoopback()
            defer { if listenFD >= 0 { Darwin.close(listenFD) } }
            var log1: [ConnectAttempt] = []
            // 1) A black-holed candidate first (this Mac's LAN address, closed port: with the
            //    firewall in stealth mode the SYN is dropped) must cost only the stagger.
            if let lan {
                let cands = [ConnectTestSupport.address(lan, closedPort), SocketAddress.loopback(port: Int(listenPort))[0]]
                let t = HostClock.now()
                let r = try? Net.connectFirst(cands, timeout: 5, isCancelled: { false }, attempts: &log1)
                let dt = HostClock.now() - t
                if let r { Darwin.close(r.fd) }
                check(r?.address.port == listenPort && dt < 1.0,
                      String(format: "black-holed or refused first candidate does not hold up the next (%.0f ms): %@", dt * 1000, log1.map(\.description).joined(separator: "; ")))
            } else {
                log("        (no IPv4 address on en0: black-hole case skipped)")
            }
            // 2) Everything refused, nothing pending: fail at once.
            var log2: [ConnectAttempt] = []
            let t2 = HostClock.now()
            var err2 = ""
            do { let r = try Net.connectFirst(SocketAddress.loopback(port: Int(closedPort)), timeout: 5, isCancelled: { false }, attempts: &log2); Darwin.close(r.fd) } catch { err2 = "\(error)" }
            let dt2 = HostClock.now() - t2
            check(err2.contains("refused") && dt2 < 0.5, String(format: "all candidates refused → fails in %.0f ms (%@)", dt2 * 1000, err2))
            // 3) Receiver comes back while another candidate is still pending: picked up by the
            //    refused-candidate retry within ~0.5 s.
            if let lan {
                let port = ConnectTestSupport.freePort()
                let late = ConnectTestSupport.LateListener(port: port, after: 1.2)
                var log3: [ConnectAttempt] = []
                let t3 = HostClock.now()
                let r = try? Net.connectFirst([SocketAddress.loopback(port: Int(port))[0], ConnectTestSupport.address(lan, ConnectTestSupport.freePort())],
                                              timeout: 5, isCancelled: { false }, attempts: &log3)
                let dt3 = HostClock.now() - t3
                if let r { Darwin.close(r.fd) }
                late.stop()
                check(r != nil && dt3 > 1.15 && dt3 < 2.0,
                      String(format: "receiver listening again after 1.2 s is reached at %.2f s (refused candidate retried)", dt3))
            }
            // 4) Cancellation is honoured promptly.
            if let lan {
                var log4: [ConnectAttempt] = []
                let t4 = HostClock.now()
                var cancelled = false
                do { _ = try Net.connectFirst([ConnectTestSupport.address(lan, closedPort)], timeout: 5,
                                              isCancelled: { HostClock.now() - t4 > 0.3 }, attempts: &log4) } catch AirPlayError.cancelled { cancelled = true } catch {}
                check(cancelled && HostClock.now() - t4 < 0.6, "connect attempt cancelled within 0.6 s")
            }
        }

        log("Riding out local-network-privacy refusals (instant EHOSTUNREACH on every address)")
        do {
            let cands = SocketAddress.loopback(port: 9)
            func fake(failures: Int, code: Int32) -> Net.ConnectFunction {
                var calls = 0
                return { c, _, _, attempts in
                    calls += 1
                    if calls <= failures {
                        for a in c { attempts.append(ConnectAttempt(address: a, outcome: "failed (\(errnoString(code)))", duration: 0, errorCode: code)) }
                        throw AirPlayError.connectFailed("\(c[0]): \(errnoString(code))")
                    }
                    attempts.append(ConnectAttempt(address: c[0], outcome: "connected", duration: 0.001))
                    return (fd: -1, address: c[0])
                }
            }
            var attempts: [ConnectAttempt] = [], retries = 0
            var t = HostClock.now()
            let won = try? Net.connectFirstRidingOutPolicy(cands, timeout: 1, grace: 8, isCancelled: { false }, attempts: &attempts,
                                                            retries: &retries, connect: fake(failures: 3, code: EHOSTUNREACH))
            var dt = HostClock.now() - t
            check(won != nil && retries == 3 && dt > 1.7 && dt < 2.1,
                  String(format: "3 rounds of instant 'No route to host' then success → one attempt, connected after %.2f s (%d retries)", dt, retries))
            attempts = []; t = HostClock.now()
            var err = ""
            do { _ = try Net.connectFirstRidingOutPolicy(cands, timeout: 1, grace: 8, isCancelled: { false }, attempts: &attempts,
                                                         retries: &retries, connect: fake(failures: 99, code: ECONNREFUSED)) } catch { err = "\(error)" }
            dt = HostClock.now() - t
            check(err.contains("refused") && retries == 0 && dt < 0.05, String(format: "instant 'Connection refused' is not retried (%.0f ms)", dt * 1000))
            attempts = []; t = HostClock.now()
            do { _ = try Net.connectFirstRidingOutPolicy(cands, timeout: 1, grace: 1.0, isCancelled: { false }, attempts: &attempts,
                                                         retries: &retries, connect: fake(failures: 99, code: EHOSTUNREACH)) } catch { err = "\(error)" }
            dt = HostClock.now() - t
            check(err.contains("No route") && retries == 2 && dt > 0.7 && dt < 1.0,
                  String(format: "persistent 'No route to host' gives up within the grace (1 s): %.2f s, %d retries", dt, retries))
            attempts = []; t = HostClock.now()
            var cancelled = false
            do { _ = try Net.connectFirstRidingOutPolicy(cands, timeout: 1, grace: 8, isCancelled: { HostClock.now() - t > 0.3 },
                                                         attempts: &attempts, retries: &retries, connect: fake(failures: 99, code: EHOSTUNREACH))
            } catch AirPlayError.cancelled { cancelled = true } catch {}
            dt = HostClock.now() - t
            check(cancelled && dt < 0.45, String(format: "stop() during the wait cancels promptly (%.2f s)", dt))
            var real: [ConnectAttempt] = []
            _ = try? Net.connectFirst(SocketAddress.loopback(port: Int(ConnectTestSupport.freePort())), timeout: 2, isCancelled: { false }, attempts: &real)
            check(!real.isEmpty && real.allSatisfy { $0.errorCode == ECONNREFUSED } && !Net.failedInstantlyWithNoRoute(real),
                  "real sockets: refused loopback candidates record errno ECONNREFUSED and are not mistaken for a policy refusal")
        }

        log("Discovery follows advertisement changes (test services registered on lo0 only)")
        BrowserUpdateTest.run(check, log)

        log("AirPlay 2 crypto known-answer tests")
        AirPlay2KnownAnswers.run { ok, what in check(ok, what) }

        log("AirPlay 2 end to end against the in-process loopback receiver (self-consistency, same author)")
        AirPlay2LoopbackTest.run({ ok, what in check(ok, what) }, { log("        \($0)") })

        return failures
    }

    // MARK: helpers

    private static func makeTestPackets() -> [[Int16]] {
        let n = RAOPFormat.framesPerPacket * 2
        var packets: [[Int16]] = []
        var rng: UInt32 = 1
        func rnd() -> UInt32 { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng }
        packets.append([Int16](repeating: 0, count: n))                                                     // silence
        packets.append((0..<n).map { _ in Int16(bitPattern: UInt16(truncatingIfNeeded: rnd())) })            // white noise
        packets.append((0..<n).map { i in Int16(10_000 * sin(Double(i / 2) * 2 * .pi * 440 / 44_100)) })     // sine
        packets.append((0..<n).map { i in (i / 64) % 2 == 0 ? Int16.max : Int16.min })                       // full-scale square
        packets.append((0..<n).map { i in Int16(truncatingIfNeeded: i * 37) })                               // ramp
        for k in 0..<60 {                                                                                    // mixed
            packets.append((0..<n).map { i in
                Int16(clamping: Int(3000 * sin(Double(i / 2 + k * 352) * 0.05)) + Int(Int16(bitPattern: UInt16(truncatingIfNeeded: rnd())) >> 6))
            })
        }
        return packets
    }

    /// Encodes every packet, decodes with AudioToolbox's ALAC decoder configured from the SDP fmtp
    /// (as a receiver would), and compares bit-exactly.
    private static func roundTrip(encoder: AudioPacketEncoder, packets: [[Int16]]) -> (Bool, Int) {
        guard let decoder = ALACTestDecoder() else { return (false, 0) }
        var totalBytes = 0
        var out = [UInt8](repeating: 0, count: 4096)
        for p in packets {
            let n = p.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { encoder.encode(src.baseAddress!, frames: RAOPFormat.framesPerPacket, into: $0.baseAddress!, capacity: $0.count) }
            }
            guard n > 0, let pcm = decoder.decode(Array(out[0..<n])), pcm == p else { return (false, 0) }
            totalBytes += n
        }
        return (true, totalBytes / packets.count)
    }

    /// Compares the decoding parameters (frame length … maxRun, sample rate); maxFrameBytes and
    /// avgBitRate are informational and RAOP announces them as 0.
    private static func cookieMatchesFmtp(_ cookie: [UInt8]) -> Bool {
        let c = Array(cookie.suffix(24)), f = ALACTestDecoder.cookieFromFmtp()
        return c.count == 24 && c[0..<12] == f[0..<12] && c[20..<24] == f[20..<24]
    }
}

/// AudioToolbox ALAC decoder configured exactly like a receiver configures its decoder from the
/// SDP fmtp line.
final class ALACTestDecoder {
    private var converter: AudioConverterRef?
    fileprivate let packetPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 8192)
    fileprivate var packetLength = 0
    fileprivate var delivered = false
    fileprivate let descriptionPtr = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

    static func cookieFromFmtp() -> [UInt8] {
        let v = RAOPFormat.alacFmtp.split(separator: " ").compactMap { Int($0) }
        var c: [UInt8] = []
        func be32(_ x: Int) { c += [UInt8((x >> 24) & 0xff), UInt8((x >> 16) & 0xff), UInt8((x >> 8) & 0xff), UInt8(x & 0xff)] }
        be32(v[0]); c += [UInt8(v[1]), UInt8(v[2]), UInt8(v[3]), UInt8(v[4]), UInt8(v[5]), UInt8(v[6])]
        c += [UInt8((v[7] >> 8) & 0xff), UInt8(v[7] & 0xff)]
        be32(v[8]); be32(v[9]); be32(v[10])
        return c
    }

    init?() {
        var input = AudioStreamBasicDescription(
            mSampleRate: 44_100, mFormatID: kAudioFormatAppleLossless, mFormatFlags: kAppleLosslessFormatFlag_16BitSourceData,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(RAOPFormat.framesPerPacket), mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
        let cookie = Self.cookieFromFmtp()
        let st = cookie.withUnsafeBytes {
            AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32(cookie.count), $0.baseAddress!)
        }
        if st != noErr { return nil }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        packetPtr.deallocate()
        descriptionPtr.deallocate()
    }

    func decode(_ bytes: [UInt8]) -> [Int16]? {
        guard let converter, bytes.count <= 8192 else { return nil }
        bytes.withUnsafeBufferPointer { _ = memcpy(packetPtr, $0.baseAddress!, bytes.count) }
        packetLength = bytes.count
        delivered = false
        descriptionPtr.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                              mDataByteSize: UInt32(bytes.count))
        var pcm = [Int16](repeating: 0, count: RAOPFormat.framesPerPacket * 2)
        var frames = UInt32(RAOPFormat.framesPerPacket)
        let status: OSStatus = pcm.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            return AudioConverterFillComplexBuffer(converter, decoderInputProc, Unmanaged.passUnretained(self).toOpaque(), &frames, &list, nil)
        }
        AudioConverterReset(converter)
        guard status == noErr || status == 0x6E6F_6D72, frames == UInt32(RAOPFormat.framesPerPacket) else { return nil }
        return pcm
    }
}

private func decoderInputProc(_ converter: AudioConverterRef, _ ioPackets: UnsafeMutablePointer<UInt32>,
                              _ ioData: UnsafeMutablePointer<AudioBufferList>,
                              _ outDesc: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
                              _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    let d = Unmanaged<ALACTestDecoder>.fromOpaque(userData!).takeUnretainedValue()
    if d.delivered { ioPackets.pointee = 0; return 0x6E6F_6D72 }
    d.delivered = true
    ioPackets.pointee = 1
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = 2
    ioData.pointee.mBuffers.mDataByteSize = UInt32(d.packetLength)
    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(d.packetPtr)
    outDesc?.pointee = d.descriptionPtr
    return noErr
}

/// Loopback helpers for the connect-strategy checks (never another host).
enum ConnectTestSupport {
    static func ownIPv4() -> String? {
        var ifs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifs) == 0, let first = ifs else { return nil }
        defer { freeifaddrs(first) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let i = p {
            if String(cString: i.pointee.ifa_name) == "en0", let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: host)
                }
            }
            p = i.pointee.ifa_next
        }
        return nil
    }

    static func address(_ ip: String, _ port: UInt16) -> SocketAddress {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &a.sin_addr)
        var st = sockaddr_storage()
        withUnsafeMutableBytes(of: &st) { $0.storeBytes(of: a, as: sockaddr_in.self) }
        return SocketAddress(storage: st)
    }

    /// A TCP port nothing listens on (bound briefly on loopback, then released).
    static func freePort() -> UInt16 {
        let (fd, port) = listenLoopback()
        if fd >= 0 { Darwin.close(fd) }
        return port
    }

    /// TCP listener bound to 127.0.0.1 only (loopback: no firewall involvement).
    static func listenLoopback(port: UInt16 = 0) -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return (-1, 0) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard rc == 0, listen(fd, 4) == 0 else { Darwin.close(fd); return (-1, 0) }
        var ss = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return (fd, SocketAddress(storage: ss).port)
    }

    /// Starts listening on 127.0.0.1:`port` after `after` seconds (a receiver coming back).
    final class LateListener {
        private var fd: Int32 = -1
        private let lock = NSLock()
        private var stopped = false
        init(port: UInt16, after: Double) {
            DispatchQueue.global().asyncAfter(deadline: .now() + after) { [weak self] in
                guard let self else { return }
                self.lock.lock(); defer { self.lock.unlock() }
                if !self.stopped { self.fd = ConnectTestSupport.listenLoopback(port: port).0 }
            }
        }
        func stop() {
            lock.lock(); defer { lock.unlock() }
            stopped = true
            if fd >= 0 { Darwin.close(fd); fd = -1 }
        }
    }
}

/// Registers throw-away Bonjour services on the loopback interface (multicast on lo0 only, so
/// never on the network, yet through the real announce / cache path — local-only registrations
/// do not notify queries of updates), changes their TXT records under a running
/// `AirPlayBrowser`, and checks that the devices follow and no DNSService references are left.
enum BrowserUpdateTest {
    final class TestService {
        private var ref: DNSServiceRef?
        private let queue = DispatchQueue(label: "synccast.test.register")

        init?(name: String, type: String, port: UInt16, txt: [String: String]) {
            let rec = Self.encode(txt)
            var r: DNSServiceRef?
            let err = rec.withUnsafeBytes { raw in
                DNSServiceRegister(&r, 0, if_nametoindex("lo0"), name, type, nil, nil,
                                   port.bigEndian, UInt16(rec.count), raw.baseAddress, nil, nil)
            }
            guard err == kDNSServiceErr_NoError, let r else { return nil }
            ref = r
            DNSServiceSetDispatchQueue(r, queue)
        }

        func update(_ txt: [String: String]) -> Bool {
            guard let ref else { return false }
            let rec = Self.encode(txt)
            return queue.sync {
                rec.withUnsafeBytes { DNSServiceUpdateRecord(ref, nil, 0, UInt16(rec.count), $0.baseAddress, 0) } == kDNSServiceErr_NoError
            }
        }

        func remove() {
            queue.sync {
                if let ref { DNSServiceRefDeallocate(ref) }
                ref = nil
            }
        }

        static func encode(_ txt: [String: String]) -> [UInt8] {
            var out: [UInt8] = []
            for (k, v) in txt.sorted(by: { $0.key < $1.key }) {
                let entry = Array("\(k)=\(v)".utf8)
                out.append(UInt8(entry.count))
                out += entry
            }
            return out
        }
    }

    static func pump(until deadline: Double, _ done: () -> Bool) -> Bool {
        while HostClock.now() < deadline {
            if done() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return done()
    }

    static func run(_ check: (Bool, String) -> Void, _ log: (String) -> Void) {
        guard Thread.isMainThread else { check(false, "browser update test must run on the main thread"); return }
        let id = "0000C0FFEE01"
        let raopTXT = ["et": "0,3,5", "cn": "0,1,2,3", "sf": "0x204", "ft": "0x4A7FCFD5,0x38174FDE", "am": "Mac14,2"]
        var apTXT = ["deviceid": "00:00:C0:FF:EE:01", "features": "0x4A7FCFD5,0x38174FDE", "flags": "0x204", "act": "2",
                     "model": "Mac14,2", "acl": "0"]
        let browser = AirPlayBrowser()
        var changes = 0
        browser.onChange = { _ in changes += 1 }
        browser.start()
        _ = pump(until: HostClock.now() + 2) { false }      // let real receivers settle
        guard let raop = TestService(name: "\(id)@SyncCast Browser Test", type: "_raop._tcp", port: 7091, txt: raopTXT),
              let ap = TestService(name: "SyncCast Browser Test", type: "_airplay._tcp", port: 7091, txt: apTXT) else {
            check(false, "could not register test services")
            browser.stop()
            return
        }
        func device() -> AirPlayDevice? { browser.devices.first { $0.id == id } }
        let found = pump(until: HostClock.now() + 8) { device()?.airPlay2Pairing == .ownerAccountOnly }
        check(found, "test receiver discovered with act=2 → \(device()?.classification ?? "not found")")

        apTXT["act"] = nil
        var t0 = HostClock.now()
        let before = changes
        let updated = ap.update(apTXT) && pump(until: t0 + 3) { device()?.airPlay2Pairing == .onScreenCode }
        check(updated && changes > before, String(format: "_airplay TXT loses act=2 → device becomes code-pairable after %.0f ms, onChange fired (%@)",
                                                   (HostClock.now() - t0) * 1000, device()?.classification ?? "-"))

        var raop2 = raopTXT
        raop2["sf"] = "0x284"
        t0 = HostClock.now()
        let pw = raop.update(raop2) && pump(until: t0 + 3) { device()?.requiresPassword == true && device()?.statusFlags == 0x284 }
        check(pw, String(format: "_raop TXT sf 0x204 → 0x284 → requiresPassword after %.0f ms", (HostClock.now() - t0) * 1000))

        raop.remove()
        ap.remove()
        let gone = pump(until: HostClock.now() + 8) { device() == nil && browser.followedServices(matching: "SyncCast Browser Test") == 0 }
        check(gone, "services removed → device gone, its resolve / TXT / SRV queries released (\(browser.followedServices(matching: "SyncCast Browser Test")) left; \(browser.openServiceRefs) refs open for real receivers + browses)")
        browser.stop()
        check(browser.openServiceRefs == 0, "stop() releases every DNSService reference (\(browser.openServiceRefs) left)")
    }
}
