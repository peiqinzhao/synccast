import CoreAudio
import Foundation
import SyncCastCore

/// Everything driver-probe can check without the device installed.
enum SelfTest {
    private static var checks = 0, failures = 0

    private static func check(_ ok: Bool, _ what: @autoclosure () -> String) {
        checks += 1
        if !ok { failures += 1; print("  FAIL \(what())") }
    }

    static func run() -> Int32 {
        print("driver-probe selftest")
        headerAgreement()
        latencyEncoding()
        statusDecoding()
        volumeTaper()
        ioAnalysis()
        misc()
        print(failures == 0 ? "PASS: \(checks) checks" : "FAIL: \(failures) of \(checks) checks failed")
        return failures == 0 ? 0 : 1
    }

    /// The Swift mirror must match the driver's C header.
    static func headerAgreement() {
        let header = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Drivers/VirtualOutput/src/SyncCastVirtualOutput.h").standardized
        guard let text = try? String(contentsOf: header, encoding: .utf8) else {
            print("  (header not found at \(header.path); skipping the agreement check)"); return
        }
        var defs: [String: String] = [:]
        for line in text.split(separator: "\n") where line.hasPrefix("#define kSCV_") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 3 else { continue }
            var v = String(parts[2])
            if v.hasPrefix("(") { v = String(v.dropFirst().dropLast()) }
            defs[String(parts[1])] = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).replacingOccurrences(of: "f", with: "")
        }
        func str(_ k: String, _ v: String) { check(defs[k] == v, "\(k): header \(defs[k] ?? "missing") vs Swift \(v)") }
        func num(_ k: String, _ v: Double) { check(defs[k].flatMap { Double($0.replacingOccurrences(of: "u", with: "")) } == v, "\(k): header \(defs[k] ?? "missing") vs Swift \(v)") }
        func sel(_ k: String, _ v: UInt32) {
            let h = defs[k].flatMap { UInt32($0.replacingOccurrences(of: "0x", with: "").replacingOccurrences(of: "u", with: ""), radix: 16) }
            check(h == v, "\(k): header \(defs[k] ?? "missing") vs Swift \(String(v, radix: 16))")
        }
        typealias V = VirtualOutput
        typealias K = VirtualOutput.StatusKey
        str("kSCV_BundleID", V.bundleID); str("kSCV_DeviceUID", V.deviceUID); str("kSCV_ModelUID", V.modelUID)
        str("kSCV_DeviceName", V.deviceName); str("kSCV_Manufacturer", V.manufacturer)
        sel("kSCV_PropertyLatency", V.propertyLatency); sel("kSCV_PropertyStatus", V.propertyStatus)
        str("kSCV_KeyLatency", V.keyLatency); str("kSCV_KeyLease", V.keyLease)
        num("kSCV_MaxLatencySeconds", V.maxLatencySeconds); num("kSCV_DefaultLeaseSeconds", V.defaultLeaseSeconds)
        num("kSCV_MinLeaseSeconds", V.minLeaseSeconds); num("kSCV_MaxLeaseSeconds", V.maxLeaseSeconds)
        num("kSCV_MinChangeInterval", V.minChangeInterval); num("kSCV_VolumeMinDB", Double(V.volumeMinDB))
        num("kSCV_VolumeMaxDB", Double(V.volumeMaxDB)); num("kSCV_ZeroTimeStampPeriod", Double(V.zeroTimeStampPeriod))
        let statusKeys: [(String, String)] = [
            ("kSCV_StatusVersion", K.version), ("kSCV_StatusLatencySeconds", K.latencySeconds), ("kSCV_StatusLatencyFrames", K.latencyFrames),
            ("kSCV_StatusChangePending", K.changePending), ("kSCV_StatusLeaseRemaining", K.leaseRemaining), ("kSCV_StatusControllerPID", K.controllerPID),
            ("kSCV_StatusSampleRate", K.sampleRate), ("kSCV_StatusIORunning", K.ioRunning), ("kSCV_StatusClients", K.clients),
            ("kSCV_StatusIOCycles", K.ioCycles), ("kSCV_StatusIOFrames", K.ioFrames), ("kSCV_StatusSinceAudio", K.sinceAudio),
            ("kSCV_StatusLatencyChanges", K.latencyChanges), ("kSCV_StatusLeaseExpiries", K.leaseExpiries), ("kSCV_StatusVolume", K.volume),
            ("kSCV_StatusMute", K.mute),
        ]
        for (k, v) in statusKeys { str(k, v) }
        print("  interface: \(defs.count) header definitions compared with the Swift mirror")
    }

    static func latencyEncoding() {
        let plain = VirtualOutput.latencyValue(seconds: 0.36)
        check(CFGetTypeID(plain) == CFNumberGetTypeID(), "plain value is a CFNumber")
        var d = 0.0
        check(CFNumberGetValue((plain as! CFNumber), .float64Type, &d) && d == 0.36, "CFNumber holds 0.36")
        let leased = VirtualOutput.latencyValue(seconds: 2.06, lease: 3)
        check(CFGetTypeID(leased) == CFDictionaryGetTypeID(), "leased value is a CFDictionary")
        let dict = leased as? [String: Any]
        check((dict?["latency"] as? NSNumber)?.doubleValue == 2.06 && (dict?["lease"] as? NSNumber)?.doubleValue == 3, "dictionary keys")
        check(CFPropertyListIsValid(leased, .binaryFormat_v1_0), "valid property list (the HAL serialises it)")
        check(expectedFrames(seconds: 0.36, rate: 48000) == 17280 && expectedFrames(seconds: 0.25, rate: 44100) == 11025, "frames")
        check(expectedFrames(seconds: 20, rate: 48000) == 480000 && expectedFrames(seconds: -1, rate: 48000) == 0, "frames clamp like the driver")
        print("  latency value encoding: CFNumber / {latency, lease}, frames rounding and clamping")
    }

    static func statusDecoding() {
        let synthetic: NSDictionary = [
            "version": "1.0.0", "latencySeconds": 0.36, "latencyFrames": 17280, "changePending": false, "leaseRemaining": 4.2,
            "controllerPID": 4242, "sampleRate": 48000.0, "ioRunning": 2, "clients": 3, "ioCycles": 100, "ioFrames": 51200,
            "secondsSinceAudio": 0.5, "latencyChanges": 7, "leaseExpiries": 1, "volume": 0.5, "mute": true,
        ]
        guard let s = DriverStatus(synthetic) else { check(false, "status decodes"); return }
        check(s.version == "1.0.0" && s.latencyFrames == 17280 && s.controllerPID == 4242 && s.ioRunning == 2 && s.mute && s.leaseExpiries == 1
              && abs(s.leaseRemaining - 4.2) < 1e-12 && s.secondsSinceAudio == 0.5, "status fields")
        check(DriverStatus(NSNumber(value: 1)) == nil, "non-dictionary status rejected")
        check(s.lines.count == 8, "status renders")
        print("  status dictionary decoding")
    }

    static func volumeTaper() {
        check(abs(VirtualOutput.scalarToDB(0.5) + 12.0412) < 1e-3, "0.5 → -12.04 dB")
        check(abs(VirtualOutput.dbToScalar(-6) - 0.70795) < 1e-4, "-6 dB → 0.708")
        check(VirtualOutput.scalarToDB(0) == -96 && VirtualOutput.dbToScalar(-200) == 0 && VirtualOutput.dbToScalar(3) == 1, "taper ends")
        var worst: Float = 0
        for i in 1...1000 {
            let s = Float(i) / 1000
            if VirtualOutput.scalarToDB(s) > -96 { worst = max(worst, abs(VirtualOutput.dbToScalar(VirtualOutput.scalarToDB(s)) - s)) }
        }
        check(worst < 1e-5, "round trip error \(worst)")
        print("  volume taper (same as the driver): 0.5 = -12.04 dB, round-trip error \(worst)")
    }

    static func ioAnalysis() {
        let tps = 1 / HostClock.seconds(1_000_000) * 1_000_000   // host ticks per second
        func record(_ k: Int, sampleOffset: Double = 0, timeOffset: Double = 0) -> IORecord {
            let t = Double(k) * 512 / 48000 + timeOffset
            let host = UInt64((t + 100) * tps)
            return IORecord(entry: host + UInt64(0.0003 * tps), nowSample: Double(k * 512) + sampleOffset, nowHost: host,
                            outSample: Double(k * 512 + 1024) + sampleOffset, outHost: host + UInt64(1024 / 48000 * tps), frames: 512)
        }
        let perfect = (0..<1000).map { record($0) }
        if let r = IOReport.analyze(perfect, nominalRate: 48000) {
            check(r.discontinuities.isEmpty && abs(r.ppm) < 0.5 && r.framesPerBuffer == 512 && abs(r.meanIntervalMs - 10.6667) < 0.01, "perfect cadence: \(r.ppm) ppm")
            check(abs(r.meanLeadMs - 21.333) < 0.01 && abs(r.meanLatenessMs - 0.3) < 0.01, "lead and lateness")
        } else { check(false, "analysis of a perfect run") }
        // An IO restart: 30 ms gap and a jump in the time line.
        var restarted = (0..<500).map { record($0) }
        restarted += (500..<1000).map { record($0, sampleOffset: 1440, timeOffset: 0.030) }
        if let r = IOReport.analyze(restarted, nominalRate: 48000) {
            check(r.discontinuities.count == 1 && abs(r.discontinuities[0].jump - 1440) < 0.5, "restart detected: \(r.discontinuities.count)")
            check(abs(r.maxIntervalMs - 40.667) < 0.05, "gap measured: \(r.maxIntervalMs) ms")
            check(abs(r.ppm) < 0.5, "rate taken from one continuous stretch")
        } else { check(false, "analysis of a restarted run") }
        check(IOReport.analyze([], nominalRate: 48000) == nil, "empty run")
        print("  io-test analysis: cadence, rate, discontinuities on synthetic callbacks")
    }

    static func misc() {
        check(fourCC(OSStatus(bitPattern: 0x5343_4C74)) == "'SCLt' (1396919412)", "fourCC: \(fourCC(OSStatus(bitPattern: 0x5343_4C74)))")
        check(Args.double("--lease", in: ["0.3", "--lease", "2"]) == 2 && Args.flag("--once", in: ["--once"]) && Args.value("--x", in: ["--x"]) == nil, "argument parsing")
        // Read-only HAL query: an unknown UID is not found (no IO, no device opened).
        check(HAL.device(uid: "app.synccast.no-such-device.\(UUID().uuidString)") == nil, "unknown UID not found")
        let installed = HAL.device(uid: VirtualOutput.deviceUID) != nil
        let bundle = InstalledBundle.inspect()
        print("  this Mac: device \(installed ? "present" : "not installed")\(bundle.present ? ", bundle at \(VirtualOutput.installedPath)" : "")")
    }
}
